// tools/music/Tests/MusicTests/LibraryAddAndVerifyTests.swift
//
// Option B §1.3, the 61-track bug: the write-ahead record, the batched local
// check, the monotonic wait, and reconciling after a crash at each phase
// without adding anything twice. Fakes only: a scripted Companion, a fake
// library check, a clock that moves only when slept on, and a record in a
// temporary directory. No AppleScript, socket or real store.
import XCTest
@testable import music

final class LibraryAddAndVerifyTests: XCTestCase {

    // MARK: - Fakes

    /// Companion's add and lookup, over a library that fills in on a schedule.
    final class FakeCompanion: SpanDACLibraryAdding {
        private let lock = NSLock()
        var canAdd = true
        /// Catalogue id -> alias once the song is in the library.
        private(set) var library: [String: String] = [:]
        /// Catalogue id -> how many lookups after its add before it shows.
        var arrivalLag: [String: Int] = [:]
        var defaultLag = 0
        /// Ids an add never brings (Apple dropped them).
        var neverArrives: Set<String> = []
        private var pending: [String: Int] = [:]
        private(set) var adds: [[String]] = []
        private(set) var lookups: [[String]] = []
        /// Lookups that throw, by call number (1-based).
        var failingLookups: Set<Int> = []
        var addError: Error?
        /// Errors by add call (1-based), for mixed-success batches.
        var addErrors: [Int: Error] = [:]

        func own(_ id: String) { lock.lock(); library[id] = Self.aliasOf(id); lock.unlock() }

        func lookup(catalogueIDs: [String]) throws -> [String: String?] {
            lock.lock(); defer { lock.unlock() }
            lookups.append(catalogueIDs)
            if failingLookups.contains(lookups.count) {
                throw SpanDACLibraryOpError.failed("Companion didn't answer.")
            }
            for (id, left) in pending {
                if left <= 0 { library[id] = aliasFor(id); pending[id] = nil } else { pending[id] = left - 1 }
            }
            var out: [String: String?] = [:]
            for id in catalogueIDs { out[id] = .some(library[id]) }
            return out
        }

        func sendLibraryAdd(catalogueIDs: [String], consent: LibraryAddConsent) throws {
            lock.lock(); defer { lock.unlock() }
            adds.append(catalogueIDs)
            if let addError { throw addError }
            if let error = addErrors[adds.count] {
                if case SpanDACLibraryOpError.outcomeUnknown = error {
                    for id in catalogueIDs where library[id] == nil && !neverArrives.contains(id) {
                        pending[id] = arrivalLag[id] ?? defaultLag
                    }
                }
                throw error
            }
            for id in catalogueIDs where library[id] == nil && !neverArrives.contains(id) {
                pending[id] = arrivalLag[id] ?? defaultLag
            }
        }

        func sendEnsurePlaylist(name: String, catalogueIDs: [String],
                                consent: LibraryAddConsent) throws -> (created: Bool, id: String, alias: String?) {
            XCTFail("no playlist is ever made"); throw SpanDACLibraryOpError.failed("no")
        }

        /// A distinct, stable alias per id (decimal of a 64-bit persistent ID).
        private func aliasFor(_ id: String) -> String { Self.aliasOf(id) }
        static func aliasOf(_ id: String) -> String {
            String(UInt64(0xC0DE_0000) + UInt64(id)!)
        }
        static func hexOf(_ id: String) -> String { persistentIDHex(fromAlias: aliasOf(id))! }
    }

    /// The local check: every hex whose song is in `companion`'s library,
    /// one call per batch.
    final class FakeCheck {
        private let lock = NSLock()
        private(set) var batches: [[String]] = []
        var failing: Set<Int> = []
        let companion: FakeCompanion
        init(_ companion: FakeCompanion) { self.companion = companion }
        /// The time left each call was given (the deadline clamp, I4).
        private(set) var timeouts: [Double] = []
        /// Hexes the read cannot read (an `E` line).
        var unreadable: Set<String> = []
        func verify(_ hexes: [String], _ timeout: Double) throws -> [String: LibraryTrackCheck] {
            lock.lock(); defer { lock.unlock() }
            batches.append(hexes)
            timeouts.append(timeout)
            if failing.contains(batches.count) { throw PendingLibraryAddsError(message: libraryCheckUnreadable) }
            let known = Set(companion.library.values.compactMap(persistentIDHex(fromAlias:)))
            return Dictionary(uniqueKeysWithValues: hexes.map {
                ($0, unreadable.contains($0) ? .unreadable : known.contains($0) ? .present : .absent)
            })
        }
    }

    private var dir: URL!
    private var store: PendingLibraryAddsStore!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("lav-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        store = PendingLibraryAddsStore(path: dir.appendingPathComponent("pending-adds.json").path)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func ids(_ n: Int) -> [String] { (1...n).map { String(9000 + $0) } }

    private func plan(_ ids: [String], toAdd: [String]? = nil, owned: [String] = [],
                      companion: FakeCompanion, waiting: [String] = []) -> LibraryAddPlan {
        LibraryAddPlan(title: "GTA VI", orderedIDs: ids,
                       owned: Dictionary(uniqueKeysWithValues: owned.map { ($0, FakeCompanion.aliasOf($0)) }),
                       toAdd: toAdd ?? orderedDistinct(ids).filter { !owned.contains($0) && !waiting.contains($0) },
                       waiting: waiting, cantCheck: [])
    }

    private func seams(_ companion: FakeCompanion, _ check: FakeCheck, clock: FakeArrivalClock,
                       progress: @escaping (String) -> Void = { _ in },
                       policy: LibraryArrivalPolicy = LibraryArrivalPolicy(),
                       crashAfter: PendingLibraryAddPhase? = nil) -> LibraryAddVerifySeams {
        LibraryAddVerifySeams(
            arrival: LibraryArrivalSeams(lookup: { try companion.lookup(catalogueIDs: $0) },
                                         verify: { try check.verify($0, $1) }, clock: clock.clock, progress: progress),
            policy: policy,
            checkpoint: { phase in if phase == crashAfter { throw SimulatedCrash(phase: phase) } })
    }

    private func consent(_ ids: [String]) -> LibraryAddConsent { testAddConsent(ids, title: "GTA VI") }

    // MARK: - The batched local check

    func testTheBatchedCheckIsOneScriptForEveryAliasAndReadsLibraryTracksOnly() {
        let script = libraryAliasBatchVerificationScript(["00000000000000A1", "00000000000000A2"], timeout: 37)
        XCTAssertEqual(script, """
        set fs to (ASCII character 31)
        set out to ""
        with timeout of 37 seconds
            repeat with idRef in {"00000000000000A1", "00000000000000A2"}
                set pidText to contents of idRef
                try
                    set hits to (every track of library playlist 1 whose persistent ID is pidText)
                    set hitCount to (count of hits)
                    if hitCount is 1 then
                        set out to out & pidText & fs & "1" & linefeed
                    else if hitCount is 0 then
                        set out to out & pidText & fs & "0" & linefeed
                    else
                        set out to out & pidText & fs & "M" & linefeed
                    end if
                on error errText number errNum
                    if errNum is -1712 then error errText number errNum
                    set out to out & pidText & fs & "E" & linefeed
                end try
            end repeat
        end timeout
        return out
        """)
        XCTAssertFalse(script.contains("whose name"), "never a name search")
        XCTAssertFalse(script.contains("name of"), "never reads a name: presence only (I4)")
        XCTAssertFalse(script.contains("user playlist"), "the library playlist only")
        XCTAssertTrue(libraryAliasBatchVerificationScript(["00000000000000A1"], timeout: 0)
                        .contains("with timeout of 1 seconds"), "never a zero timeout")
    }

    /// Review I4: every track answers present, absent, ambiguous or
    /// unreadable; a line that is not exactly one of those is dropped.
    func testTheBatchedCheckParsesPresenceAndDropsAnythingElse() {
        let fs = "\u{1F}"
        let raw = "00000000000000A1\(fs)1\n" + "garbage\n" + "XYZ\(fs)1\n" + "00000000000000a2\(fs)0\n"
            + "00000000000000A3\(fs)M\n" + "00000000000000A4\(fs)E\n" + "00000000000000A5\(fs)Song\n"
            + "00000000000000A6\(fs)1\(fs)extra\n"
        XCTAssertEqual(parseLibraryAliasBatchVerification(raw),
                       ["00000000000000A1": .present, "00000000000000A2": .absent,
                        "00000000000000A3": .ambiguous, "00000000000000A4": .unreadable])
    }

    func testAFailedCheckScriptIsAnErrorNotNotFound() {
        XCTAssertThrowsError(try verifyLibraryAliasesBatch(["00000000000000A1"], run: { _ in nil }))
        XCTAssertEqual(try verifyLibraryAliasesBatch([], run: { _ in XCTFail("ran"); return nil }), [:])
    }

    /// A hex the reply left out is unreadable, never absent (I4); the
    /// timeout given reaches the script, rounded DOWN so it never exceeds the
    /// budget (review round 2, I2).
    func testAHexTheReplyLeftOutIsUnreadableAndTheTimeoutReachesTheScript() throws {
        var seen = ""
        let checks = try verifyLibraryAliasesBatch(["00000000000000A1", "00000000000000A2"], timeout: 4.9,
                                                   run: { seen = $0; return "00000000000000A1\u{1F}0\n" })
        XCTAssertEqual(checks, ["00000000000000A1": .absent, "00000000000000A2": .unreadable])
        XCTAssertTrue(seen.contains("with timeout of 4 seconds"), seen)
    }

    // MARK: - Review round 2, I2: the deadline is enforced around every read

    private func arrival(clock: FakeArrivalClock,
                         lookup: @escaping ([String]) throws -> [String: String?],
                         verify: @escaping ([String], Double) throws -> [String: LibraryTrackCheck])
        -> LibraryArrivalSeams {
        LibraryArrivalSeams(lookup: lookup, verify: verify, clock: clock.clock)
    }

    // MARK: - Review round 3, I2/I4

    /// The poll that verifies the last song fails to write the record: the
    /// wait still ends (the songs are there), but says the record was kept
    /// instead of reporting a clean `.complete`.
    func testARecordFailureOnTheLastPollIsSaidNotSwallowed() throws {
        struct DiskFull: LocalizedError { var errorDescription: String? { "disk full" } }
        let clock = FakeArrivalClock()
        let hex = FakeCompanion.hexOf("9001")
        let result = try waitForLibraryArrival(
            ids: ["9001"], hints: ["9001": hex],
            seams: arrival(clock: clock, lookup: { _ in [:] }, verify: { hexes, _ in [hexes[0]: .present] }),
            record: { _ in throw DiskFull() })
        XCTAssertEqual(result, .completeRecordKept(["9001": hex], why: "disk full"))
    }

    /// A poll that starts with the budget already spent reads nothing and
    /// never reports `.complete`, even when a check would have found every
    /// song (review round 3, I2: expiry before any `.complete`).
    func testAPollThatStartsExpiredNeverReportsComplete() throws {
        let clock = FakeArrivalClock()
        var verifies = 0
        let hex = FakeCompanion.hexOf("9001")
        let result = try waitForLibraryArrival(
            ids: ["9001"], hints: ["9001": hex],
            seams: arrival(clock: clock, lookup: { _ in [:] },
                           verify: { hexes, _ in
                               verifies += 1
                               // The first check finds nothing and runs to the deadline.
                               if verifies == 1 { clock.advance(60); return [hexes[0]: .absent] }
                               return [hexes[0]: .present]
                           }))
        guard case .partial(let found, let waiting) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(found, [:])
        XCTAssertEqual(waiting, ["9001"])
        XCTAssertEqual(verifies, 1, "a check started after the deadline")
    }

    /// The verification gets the whole seconds left, never more.
    func testTheVerificationIsGivenOnlyTheWholeSecondsLeft() throws {
        let clock = FakeArrivalClock()
        var timeouts: [Double] = []
        let hex = FakeCompanion.hexOf("9001")
        let result = try waitForLibraryArrival(
            ids: ["9001"], hints: ["9001": hex],
            seams: arrival(clock: clock, lookup: { _ in XCTFail("no lookup needed"); return [:] },
                           verify: { hexes, left in timeouts.append(left); return [hexes[0]: .present] }))
        XCTAssertEqual(result, .complete(["9001": hex]))
        XCTAssertEqual(timeouts, [10], "a 10.5 s budget gives a 10 s check, not 10.5 or 11")
    }

    /// A lookup that runs past the deadline: no verification starts after it,
    /// and the wait ends partial at once, with no further look.
    func testAReadThatRunsPastTheDeadlineStartsNoOtherRead() throws {
        let clock = FakeArrivalClock()
        var lookups = 0
        var verifies = 0
        let result = try waitForLibraryArrival(
            ids: ["9001", "9002"], hints: ["9002": FakeCompanion.hexOf("9002")],
            seams: arrival(clock: clock,
                           lookup: { ids in lookups += 1; clock.advance(30)
                               return Dictionary(uniqueKeysWithValues: ids.map { ($0, FakeCompanion.aliasOf($0)) }) },
                           verify: { _, _ in verifies += 1; return [:] }))
        XCTAssertEqual(result, LibraryArrivalResult.partial(found: [:], waiting: ["9001", "9002"]))
        XCTAssertEqual(lookups, 1)
        XCTAssertEqual(verifies, 0, "a check started after the deadline")
        XCTAssertTrue(clock.sleeps.isEmpty, "it waited past the deadline")
    }

    /// Several verification batches: once the deadline passes, the next batch
    /// is not started, and a batch is never started with under a second left.
    func testNoVerificationBatchStartsWithoutAWholeSecondLeft() throws {
        let clock = FakeArrivalClock()
        let all = ["9001", "9002", "9003"]
        var hints: [String: String] = [:]
        for id in all { hints[id] = FakeCompanion.hexOf(id) }
        var policy = LibraryArrivalPolicy()
        policy.verifyBatch = 1
        var started: [[String]] = []
        // 11.5 s budget: the first check takes 10.8 s, leaving 0.7 s.
        let result = try waitForLibraryArrival(
            ids: all, hints: hints,
            seams: arrival(clock: clock, lookup: { _ in XCTFail("no lookup needed"); return [:] },
                           verify: { hexes, _ in started.append(hexes); clock.advance(10.8)
                               return [hexes[0]: .present] }),
            policy: policy)
        XCTAssertEqual(started.count, 1, "a check started with under a second left")
        guard case .partial(let found, let waiting) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(waiting.count, 2)
    }

    /// The look that would start at the deadline reads nothing: after the last
    /// sleep runs the budget out, the wait ends partial without another read.
    func testNoLookStartsOnceTheBudgetIsSpent() throws {
        let clock = FakeArrivalClock()
        var lookups = 0
        let result = try waitForLibraryArrival(
            ids: ["9001"], hints: [:],
            seams: arrival(clock: clock, lookup: { ids in lookups += 1; return [ids[0]: String?.none] },
                           verify: { _, _ in XCTFail("nothing to check"); return [:] }))
        XCTAssertEqual(result, LibraryArrivalResult.partial(found: [:], waiting: ["9001"]))
        XCTAssertGreaterThanOrEqual(clock.now, 10.5)
        XCTAssertEqual(lookups, 11, "one look per second from 0 to 10; none at 10.5, the deadline")
    }

    // MARK: - The wait

    func testTheDeadlineIsABasePlusEachSongCapped() {
        let p = LibraryArrivalPolicy()
        XCTAssertEqual(p.deadline(songs: 1), 10.5)
        XCTAssertEqual(p.deadline(songs: 61), 40.5)
        XCTAssertEqual(p.deadline(songs: 1000), 120)
    }

    func testDelayedArrivalWaitsOnTheMonotonicClockThenCompletes() throws {
        let companion = FakeCompanion()
        companion.defaultLag = 3
        let check = FakeCheck(companion)
        let clock = FakeArrivalClock()
        var lines: [String] = []
        let all = ids(4)

        let outcome = try libraryAddAndVerify(plan(all, companion: companion), consent: consent(all),
                                              library: companion, store: store,
                                              seams: seams(companion, check, clock: clock, progress: { lines.append($0) }))

        guard case .complete(let hexes) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(hexes.count, 4)
        XCTAssertEqual(companion.adds, [all], "one add, never repeated")
        XCTAssertEqual(lines.first, "Waiting for 4 of 4 songs to appear in your library")
        XCTAssertGreaterThan(clock.sleeps.count, 0, "it waited on the injected clock")
        XCTAssertEqual(try store.load(), [], "a finished add leaves no record")
    }

    func testTheSixtyOneSongAlbumCompletesInBatchesWithProgress() throws {
        let companion = FakeCompanion()
        let all = ids(61)
        // 47 arrive at once; the other 14 a few polls later.
        for id in all.suffix(14) { companion.arrivalLag[id] = 4 }
        let check = FakeCheck(companion)
        let clock = FakeArrivalClock()
        var lines: [String] = []
        var policy = LibraryArrivalPolicy()
        policy.lookupBatch = 25

        let outcome = try libraryAddAndVerify(plan(all, companion: companion), consent: consent(all),
                                              library: companion, store: store,
                                              seams: seams(companion, check, clock: clock,
                                                           progress: { lines.append($0) }, policy: policy))

        guard case .complete(let hexes) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(Set(hexes.keys), Set(all))
        XCTAssertEqual(companion.adds, [Array(all.prefix(50)), Array(all.suffix(11))], "adds go in batches of 50 (B5)")
        XCTAssertTrue(lines.contains("Waiting for 14 of 61 songs to appear in your library"), "\(lines)")
        XCTAssertTrue(companion.lookups.allSatisfy { $0.count <= 25 }, "lookups go in batches")
        XCTAssertEqual(companion.lookups.prefix(3).map(\.count), [25, 25, 11], "the first poll: three batches")
        // One check per poll (61 aliases fit one batch of 100), never one per song.
        XCTAssertLessThan(check.batches.count, 10)
        XCTAssertEqual(check.batches.first?.count, 47)
    }

    func testAnErroringLookupIsSaidAfterKConsecutiveFailures() throws {
        let companion = FakeCompanion()
        companion.neverArrives = Set(ids(2))
        companion.failingLookups = [1, 2, 3]
        let check = FakeCheck(companion)

        let outcome = try libraryAddAndVerify(plan(ids(2), companion: companion), consent: consent(ids(2)),
                                              library: companion, store: store,
                                              seams: seams(companion, check, clock: FakeArrivalClock()))

        XCTAssertEqual(outcome, .refused("Stopped waiting for 'GTA VI': Companion didn't answer."))
        XCTAssertEqual(companion.lookups.count, 3)
        XCTAssertEqual(try store.load().first?.batches.map(\.ids), [ids(2)], "the record keeps what was sent")
    }

    func testAnErrorBetweenSuccessesDoesNotStopTheWait() throws {
        let companion = FakeCompanion()
        companion.defaultLag = 2
        companion.failingLookups = [1, 3]
        let check = FakeCheck(companion)
        check.failing = [1]

        let outcome = try libraryAddAndVerify(plan(ids(2), companion: companion), consent: consent(ids(2)),
                                              library: companion, store: store,
                                              seams: seams(companion, check, clock: FakeArrivalClock()))

        guard case .complete = outcome else { return XCTFail("\(outcome)") }
    }

    func testPartialArrivalAtTheDeadlineSaysWhatIsThereAndWhatIsNot() throws {
        let companion = FakeCompanion()
        let all = ids(5)
        companion.neverArrives = Set(all.suffix(2))
        let check = FakeCheck(companion)

        let outcome = try libraryAddAndVerify(plan(all, companion: companion), consent: consent(all),
                                              library: companion, store: store,
                                              seams: seams(companion, check, clock: FakeArrivalClock()))

        guard case .partial(let found, let waiting) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(Set(found.keys), Set(all.prefix(3)))
        XCTAssertEqual(waiting, Array(all.suffix(2)))
        // The record still names the two, so no later request adds them again.
        XCTAssertEqual(try store.unverifiedSubmittedIDs(), Set(all.suffix(2)))
    }

    func testCheckAgainAfterAPartialIsReadOnlyAndCompletesWhenTheyArrive() throws {
        let companion = FakeCompanion()
        let all = ids(3)
        companion.neverArrives = [all[2]]
        let check = FakeCheck(companion)
        let first = try libraryAddAndVerify(plan(all, companion: companion), consent: consent(all),
                                            library: companion, store: store,
                                            seams: seams(companion, check, clock: FakeArrivalClock()))
        guard case .partial = first else { return XCTFail("\(first)") }

        companion.own(all[2])   // it turned up after all
        let again = LibraryAddPlan(title: "GTA VI", orderedIDs: all, owned: [:], toAdd: [], waiting: all, cantCheck: [])
        let second = try libraryAddAndVerify(again, consent: nil, library: companion, store: store,
                                             seams: seams(companion, check, clock: FakeArrivalClock()))

        guard case .complete = second else { return XCTFail("\(second)") }
        XCTAssertEqual(companion.adds.count, 1, "Check again added nothing")
        XCTAssertEqual(try store.load(), [])
    }

    func testDuplicateIDsAreKeptInTheRecordAndAddedOnce() throws {
        let companion = FakeCompanion()
        let ordered = ["9001", "9002", "9001", "9003"]
        let check = FakeCheck(companion)
        var seen: [PendingLibraryAdd] = []
        var s = seams(companion, check, clock: FakeArrivalClock())
        s.checkpoint = { [store] phase in if phase == .batchSent { seen = (try? store!.load()) ?? [] } }

        let outcome = try libraryAddAndVerify(plan(ordered, toAdd: ["9001", "9002", "9003"], companion: companion),
                                              consent: consent(ordered), library: companion, store: store, seams: s)

        guard case .complete(let hexes) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(seen.first?.orderedIDs, ordered, "the record keeps the container's order and duplicates")
        XCTAssertEqual(companion.adds, [["9001", "9002", "9003"]])
        XCTAssertEqual(hexes.count, 3)
        XCTAssertEqual(discoverQueueSongs(orderedIDs: ordered, hexByID: hexes, rows: []).map(\.hex),
                       ordered.map { hexes[$0]! }, "the repeated song plays at each of its places (I5)")
    }

    func testAConfirmedFailedAddLeavesNoRecordAndSaysSo() throws {
        let companion = FakeCompanion()
        companion.addError = SpanDACLibraryOpError.failed("Apple Music said no.")
        let check = FakeCheck(companion)

        let outcome = try libraryAddAndVerify(plan(ids(2), companion: companion), consent: consent(ids(2)),
                                              library: companion, store: store,
                                              seams: seams(companion, check, clock: FakeArrivalClock()))

        guard case .refused(let why) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(why.contains("Apple Music said no."), why)
        XCTAssertEqual(try store.load(), [], "nothing was added, so nothing is pending")
    }

    func testAnAddWhoseOutcomeIsUnknownIsWaitedOnNeverResent() throws {
        let companion = FakeCompanion()
        companion.addError = SpanDACLibraryOpError.outcomeUnknown("timed out")
        let check = FakeCheck(companion)

        let outcome = try libraryAddAndVerify(plan(ids(2), companion: companion), consent: consent(ids(2)),
                                              library: companion, store: store,
                                              seams: seams(companion, check, clock: FakeArrivalClock()))

        guard case .partial(_, let waiting) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(waiting, ids(2))
        XCTAssertEqual(companion.adds.count, 1)
        XCTAssertEqual(try store.load().first?.batches, [PendingLibraryAddBatch(ids: ids(2), outcome: .unknown)])
    }

    func testNoConsentAddsNothing() throws {
        let companion = FakeCompanion()
        let outcome = try libraryAddAndVerify(plan(ids(2), companion: companion), consent: nil,
                                              library: companion, store: store,
                                              seams: seams(companion, FakeCheck(companion), clock: FakeArrivalClock()))
        guard case .refused = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(companion.adds, [])
        XCTAssertEqual(try store.load(), [])
    }

    // MARK: - Crash at each phase, then reconcile

    /// A crash right after each durable write, then a later request for the
    /// same songs: it reconciles read-only from the record. An id whose batch
    /// was written as sending is never sent again. The transaction and its
    /// first batch are ONE write (review B4), so there is no durable state in
    /// which the transaction exists and its ids are not yet submitted.
    func testACrashAtEachPhaseThenReconcileNeverAddsTwice() throws {
        for phase in PendingLibraryAddPhase.allCases where phase != .complete {
            setUp()
            let companion = FakeCompanion()
            let all = ids(3)
            let check = FakeCheck(companion)

            XCTAssertThrowsError(try libraryAddAndVerify(plan(all, companion: companion), consent: consent(all),
                                                         library: companion, store: store,
                                                         seams: seams(companion, check, clock: FakeArrivalClock(),
                                                                      crashAfter: phase)), "\(phase)") {
                XCTAssertEqual($0 as? SimulatedCrash, SimulatedCrash(phase: phase))
            }
            let sentBeforeCrash = companion.adds.count

            // The next request: what the record says was sent is waited on.
            let pending = try store.unverifiedSubmittedIDs()
            let decision = decideDiscoverMusicAppPlay(
                title: "GTA VI", ids: all,
                statuses: Dictionary(uniqueKeysWithValues: all.map { id in
                    (id, companion.library[id].map { LibraryMembershipStatus.owned(alias: $0) } ?? .absent) }),
                pending: pending, surface: .discoverRail, kind: .album, output: .musicAppAirPlay)

            switch phase {
            case .batchSending, .batchSent, .verifying:
                // Sent, or may have been: never sent again.
                let p: LibraryAddPlan
                switch decision {
                case .reconcile(let plan): p = plan
                case .playOwned(let plan): p = plan
                default: return XCTFail("\(phase): \(decision)")
                }
                XCTAssertEqual(p.toAdd, [], "\(phase)")
                let outcome = try libraryAddAndVerify(p, consent: nil, library: companion, store: store,
                                                      seams: seams(companion, check, clock: FakeArrivalClock()))
                if phase == .batchSending {
                    // The crash came before the add left: nothing arrives, and
                    // he is asked, never re-added behind his back.
                    guard case .partial(_, let waiting) = outcome else { return XCTFail("\(phase): \(outcome)") }
                    XCTAssertEqual(waiting, all)
                    XCTAssertEqual(companion.adds, [], "\(phase)")
                } else {
                    guard case .complete = outcome else { return XCTFail("\(phase): \(outcome)") }
                    XCTAssertEqual(companion.adds, [all], "\(phase): added once")
                    XCTAssertEqual(try store.load(), [], "\(phase)")
                }
            case .complete:
                break
            }
            tearDown()
        }
    }

    func testTheRecordRejectsAReAddEvenWhenTheCallerAsks() throws {
        let companion = FakeCompanion()
        companion.neverArrives = ["9001"]
        let check = FakeCheck(companion)
        _ = try libraryAddAndVerify(plan(["9001"], companion: companion), consent: consent(["9001"]),
                                    library: companion, store: store,
                                    seams: seams(companion, check, clock: FakeArrivalClock()))
        XCTAssertEqual(companion.adds.count, 1)

        // A caller that (wrongly) asks to add it again is overruled by the record.
        _ = try libraryAddAndVerify(plan(["9001"], companion: companion), consent: consent(["9001"]),
                                    library: companion, store: store,
                                    seams: seams(companion, check, clock: FakeArrivalClock()))
        XCTAssertEqual(companion.adds.count, 1, "re-added a submitted id")
    }

    // MARK: - Batches of at most 50 under one consent (review B5)

    /// 101 songs: three adds of 50, 50 and 1, under the ONE consent he gave,
    /// each batch `sending` in the record before it leaves and `sent` after.
    func testA101SongAlbumIsAddedInBatchesOfFiftyUnderOneConsent() throws {
        let companion = FakeCompanion()
        let all = ids(101)
        let check = FakeCheck(companion)
        var outcomesAtSending: [[PendingLibraryAddBatch.Outcome]] = []
        var outcomesAtSent: [[PendingLibraryAddBatch.Outcome]] = []
        var s = seams(companion, check, clock: FakeArrivalClock())
        s.checkpoint = { [store] phase in
            let batches = ((try? store!.load()) ?? []).first?.batches.map(\.outcome) ?? []
            if phase == .batchSending { outcomesAtSending.append(batches) }
            if phase == .batchSent { outcomesAtSent.append(batches) }
        }
        let yes = consent(all)

        let outcome = try libraryAddAndVerify(plan(all, companion: companion), consent: yes,
                                              library: companion, store: store, seams: s)

        guard case .complete(let hexes) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(hexes.count, 101)
        XCTAssertEqual(companion.adds.map(\.count), [50, 50, 1], "never more than 50 ids a call")
        XCTAssertEqual(companion.adds.flatMap { $0 }, all, "each song once, in order")
        XCTAssertEqual(outcomesAtSending, [[.sending], [.sent, .sending], [.sent, .sent, .sending]])
        XCTAssertEqual(outcomesAtSent, [[.sent], [.sent, .sent], [.sent, .sent, .sent]])
        XCTAssertEqual(yes.unsentBatchIDs, [], "the one consent covered every batch")
        XCTAssertEqual(try store.load(), [], "a finished add leaves no record")
    }

    /// Mixed success: the first batch is sent, the second's outcome is
    /// unknown, the third is refused. Nothing more is sent, the refused batch
    /// leaves the record, and the other two stay on their way (never re-sent).
    func testAMixedSuccessAddStopsAtTheRefusalAndKeepsWhatWasSent() throws {
        let companion = FakeCompanion()
        let all = ids(150)
        companion.addErrors = [2: SpanDACLibraryOpError.outcomeUnknown("timed out"),
                               3: SpanDACLibraryOpError.failed("Apple Music said no.")]
        let check = FakeCheck(companion)

        let outcome = try libraryAddAndVerify(plan(all, companion: companion), consent: consent(all),
                                              library: companion, store: store,
                                              seams: seams(companion, check, clock: FakeArrivalClock()))

        guard case .refused(let why) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(why.contains("after 100 of 150 songs"), why)
        XCTAssertTrue(why.contains("Apple Music said no."), why)
        XCTAssertEqual(companion.adds.map(\.count), [50, 50, 50])
        XCTAssertEqual(try store.load().first?.batches,
                       [PendingLibraryAddBatch(ids: Array(all[0..<50]), outcome: .sent),
                        PendingLibraryAddBatch(ids: Array(all[50..<100]), outcome: .unknown)])
        XCTAssertEqual(try store.unverifiedSubmittedIDs(), Set(all.prefix(100)),
                       "the sent and the unknown batches stay submitted")

        // The next play reconciles the hundred read-only and asks only for the rest.
        let decision = decideDiscoverMusicAppPlay(
            title: "GTA VI", ids: all, statuses: Dictionary(uniqueKeysWithValues: all.map { ($0, .absent) }),
            pending: try store.unverifiedSubmittedIDs(), surface: .discoverRail, kind: .album,
            output: .musicAppAirPlay)
        guard case .needsConsent(let p, _) = decision else { return XCTFail("\(decision)") }
        XCTAssertEqual(p.toAdd, Array(all.suffix(50)))
        XCTAssertEqual(p.waiting, Array(all.prefix(100)))
    }

    /// An unknown outcome in the middle is not a failure: the rest are sent
    /// and the wait finds them all.
    func testAnUnknownBatchInTheMiddleDoesNotStopTheRest() throws {
        let companion = FakeCompanion()
        let all = ids(120)
        companion.addErrors = [2: SpanDACLibraryOpError.outcomeUnknown("timed out")]
        let outcome = try libraryAddAndVerify(plan(all, companion: companion), consent: consent(all),
                                              library: companion, store: store,
                                              seams: seams(companion, FakeCheck(companion), clock: FakeArrivalClock()))
        guard case .complete(let hexes) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(hexes.count, 120)
        XCTAssertEqual(companion.adds.map(\.count), [50, 50, 20])
        XCTAssertEqual(try store.load(), [])
    }

    /// Supersession between batches (review I1/B5): the consent's fence moves
    /// after the first batch, so no further batch is sent and nothing plays.
    func testAFenceThatMovesBetweenBatchesStopsTheRest() throws {
        let companion = FakeCompanion()
        let all = ids(101)
        let fence = LibraryAddFence(label: "routing", minted: [1], read: { [companion] in
            [companion.adds.isEmpty ? 1 : 2]
        })
        let yes = LibraryAddConsent.fromConsentPrompt(.addSongs(title: "GTA VI", ids: all), fence: fence)

        let outcome = try libraryAddAndVerify(plan(all, companion: companion), consent: yes,
                                              library: companion, store: store,
                                              seams: seams(companion, FakeCheck(companion), clock: FakeArrivalClock()))

        XCTAssertEqual(outcome, .stopped(sent: 50, of: 101))
        XCTAssertEqual(companion.adds.map(\.count), [50])
        XCTAssertEqual(try store.unverifiedSubmittedIDs(), Set(all.prefix(50)), "the sent batch stays on its way")
    }

    /// A play cancelled (a newer job, a switch) before its first add sends
    /// nothing at all.
    func testACancelledPlaySendsNothing() throws {
        let companion = FakeCompanion()
        var s = seams(companion, FakeCheck(companion), clock: FakeArrivalClock())
        s.arrival.shouldStop = { true }
        let outcome = try libraryAddAndVerify(plan(ids(3), companion: companion), consent: consent(ids(3)),
                                              library: companion, store: store, seams: s)
        XCTAssertEqual(outcome, .stopped(sent: 0, of: 3))
        XCTAssertEqual(companion.adds, [])
        XCTAssertEqual(try store.load(), [])
    }

    /// A wait that is cancelled stops after its next look and plays nothing;
    /// that look is read-only and recorded (review I1).
    func testACancelledWaitStopsAfterItsNextLookAndRecordsIt() throws {
        let companion = FakeCompanion()
        companion.defaultLag = 50
        let clock = FakeArrivalClock()
        var s = seams(companion, FakeCheck(companion), clock: clock)
        s.arrival.shouldStop = { clock.now >= 3 }
        let outcome = try libraryAddAndVerify(plan(ids(2), companion: companion), consent: consent(ids(2)),
                                              library: companion, store: store, seams: s)
        XCTAssertEqual(outcome, .stopped(sent: 2, of: 2))
        XCTAssertLessThan(clock.sleeps.count, 5, "it kept waiting after it was cancelled")
        XCTAssertEqual(companion.adds.count, 1)
    }

    /// Superseded after the add: the songs that arrived are still recorded
    /// and the finished transaction removed, though nothing plays.
    func testASupersededWaitStillReconcilesWhatArrived() throws {
        let companion = FakeCompanion()
        let check = FakeCheck(companion)
        var s = seams(companion, check, clock: FakeArrivalClock())
        s.arrival.shouldStop = { !companion.adds.isEmpty }   // superseded right after the add
        let outcome = try libraryAddAndVerify(plan(ids(2), companion: companion), consent: consent(ids(2)),
                                              library: companion, store: store, seams: s)
        guard case .complete = outcome else { return XCTFail("\(outcome)") }   // the caller checks before playing
        XCTAssertEqual(try store.load(), [], "the record kept a finished add")
    }

    // MARK: - The consent's own reason (review I3)

    func testASpentConsentSaysAlreadyUsedAndWritesNothing() throws {
        let companion = FakeCompanion()
        let yes = consent(ids(2))
        try yes.consume(for: .addSongs(ids(2)))
        let outcome = try libraryAddAndVerify(plan(ids(2), companion: companion), consent: yes,
                                              library: companion, store: store,
                                              seams: seams(companion, FakeCheck(companion), clock: FakeArrivalClock()))
        XCTAssertEqual(outcome, .refused(LibraryAddConsentError.alreadyUsed.localizedDescription))
        XCTAssertEqual(companion.adds, [])
        XCTAssertEqual(try store.load(), [])
    }

    func testASupersededConsentStopsQuietlyAndAConsentForOtherSongsSaysSo() throws {
        let companion = FakeCompanion()
        let stale = LibraryAddConsent.fromConsentPrompt(
            .addSongs(title: "GTA VI", ids: ids(2)), fence: LibraryAddFence(label: "routing", minted: [1], read: { [2] }))
        XCTAssertEqual(try libraryAddAndVerify(plan(ids(2), companion: companion), consent: stale,
                                               library: companion, store: store,
                                               seams: seams(companion, FakeCheck(companion), clock: FakeArrivalClock())),
                       .stopped(sent: 0, of: 2))
        let other = consent(["8001"])
        XCTAssertEqual(try libraryAddAndVerify(plan(ids(2), companion: companion), consent: other,
                                               library: companion, store: store,
                                               seams: seams(companion, FakeCheck(companion), clock: FakeArrivalClock())),
                       .refused(LibraryAddConsentError.wrongIDs.localizedDescription))
        XCTAssertEqual(companion.adds, [])
        XCTAssertEqual(try store.load(), [])
    }

    // MARK: - Nothing remembered is trusted (review I3)

    /// The record says a song was verified with a persistent ID that no
    /// library track carries any more: it is checked, found absent, and
    /// Companion is asked again; it never counts on the old word alone.
    func testARememberedIdentityIsCheckedAgainBeforeItCounts() throws {
        let companion = FakeCompanion()
        let id = "9001"
        let stale = "00000000DEADBEEF"
        try store.update { $0.append(PendingLibraryAdd(
            txn: "old", title: "GTA VI", storefront: nil, account: nil, destination: "library", orderedIDs: [id],
            preexisting: [], authorized: [id], batches: [PendingLibraryAddBatch(ids: [id], outcome: .sent)],
            songs: [id: PendingLibraryAddSong(companionAlias: nil, verifiedHex: stale)])) }
        let check = FakeCheck(companion)
        let reconcile = LibraryAddPlan(title: "GTA VI", orderedIDs: [id], owned: [:], toAdd: [], waiting: [id],
                                       cantCheck: [])

        let first = try libraryAddAndVerify(reconcile, consent: nil, library: companion, store: store,
                                            seams: seams(companion, check, clock: FakeArrivalClock()))
        guard case .partial(let found, let waiting) = first else { return XCTFail("\(first)") }
        XCTAssertEqual(found, [:], "a remembered identity counted without a check")
        XCTAssertEqual(waiting, [id])
        XCTAssertEqual(check.batches.first, [stale], "the remembered identity was checked first")
        XCTAssertTrue(companion.lookups.contains([id]), "Companion was not asked again")

        // Companion now has it under its real identity: that one verifies.
        companion.own(id)
        let second = try libraryAddAndVerify(reconcile, consent: nil, library: companion, store: store,
                                             seams: seams(companion, check, clock: FakeArrivalClock()))
        XCTAssertEqual(second, .complete([id: FakeCompanion.hexOf(id)]))
        XCTAssertEqual(companion.adds, [], "a reconcile added something")
    }

    // MARK: - Absent versus unreadable, and the clamp (review I4)

    func testATrackThatCannotBeReadIsAnErrorNeverAbsent() throws {
        let companion = FakeCompanion()
        companion.own("9001")
        let check = FakeCheck(companion)
        check.unreadable = [FakeCompanion.hexOf("9001")]
        let owned = LibraryAddPlan(title: "GTA VI", orderedIDs: ["9001"], owned: ["9001": FakeCompanion.aliasOf("9001")],
                                   toAdd: [], waiting: [], cantCheck: [])
        let outcome = try libraryAddAndVerify(owned, consent: nil, library: companion, store: store,
                                              seams: seams(companion, check, clock: FakeArrivalClock()))
        XCTAssertEqual(outcome, .refused("Stopped waiting for 'GTA VI': MusicTUI couldn't check 1 song in your library."))
        XCTAssertEqual(companion.lookups, [], "an unreadable track was taken for absent and looked up again")
    }

    func testEveryCheckIsBoundedByTheTimeLeftBeforeTheDeadline() throws {
        let companion = FakeCompanion()
        let all = ids(4)
        companion.arrivalLag[all[3]] = 5
        let check = FakeCheck(companion)
        let policy = LibraryArrivalPolicy()
        _ = try libraryAddAndVerify(plan(all, companion: companion), consent: consent(all),
                                    library: companion, store: store,
                                    seams: seams(companion, check, clock: FakeArrivalClock(), policy: policy))
        XCTAssertGreaterThan(check.timeouts.count, 1)
        XCTAssertLessThanOrEqual(check.timeouts.first ?? .infinity, policy.deadline(songs: 4))
        XCTAssertEqual(check.timeouts, check.timeouts.sorted(by: >), "the bound shrinks as the deadline nears")
        XCTAssertGreaterThanOrEqual(check.timeouts.last ?? 0, 1, "never below one second")
    }

    // MARK: - The decision with some songs that can't be checked (review I3)

    func testSongsOnTheirWayAreReconciledEvenWhenOthersCannotBeChecked() {
        let decision = decideDiscoverMusicAppPlay(
            title: "GTA VI", ids: ["1", "2", "3"],
            statuses: ["1": .owned(alias: FakeCompanion.aliasOf("1")), "2": .absent, "3": .cantCheck("unreadable")],
            pending: ["2"], surface: .discoverRail, kind: .album, output: .musicAppAirPlay)
        guard case .reconcile(let p) = decision else { return XCTFail("\(decision)") }
        XCTAssertEqual(p.toAdd, [])
        XCTAssertEqual(p.waiting, ["2"])
        XCTAssertEqual(p.cantCheck, ["3"], "left out, never added or played")
        XCTAssertEqual(discoverPlayingLine("GTA VI", playing: 2, of: 2, cantCheck: 1),
                       "Playing GTA VI. 1 can't be checked, left out")
    }

    // MARK: - The record

    func testTheRecordIsWrittenAtomicallyAndAnUnreadableOneFailsClosed() throws {
        try store.update { $0.append(PendingLibraryAdd(txn: "t", title: "T", storefront: "us", account: nil,
                                                       destination: "library", orderedIDs: ["1"], preexisting: [],
                                                       authorized: ["1"], batches: [], songs: [:])) }
        XCTAssertEqual(try store.load().map(\.txn), ["t"])
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".tmp") }
        XCTAssertEqual(leftovers, [], "a temporary file was left behind")

        try Data("not json".utf8).write(to: URL(fileURLWithPath: store.path))
        XCTAssertThrowsError(try store.load()) {
            XCTAssertEqual(($0 as? PendingLibraryAddsError)?.message, pendingAddsUnreadable)
        }
        let companion = FakeCompanion()
        let outcome = try libraryAddAndVerify(plan(["9"], companion: companion), consent: consent(["9"]),
                                              library: companion, store: store,
                                              seams: seams(companion, FakeCheck(companion), clock: FakeArrivalClock()))
        XCTAssertEqual(outcome, .refused(pendingAddsUnreadable))
        XCTAssertEqual(companion.adds, [], "added while the record could not be read")
    }

    func testTheRecordSitsBesideModeJSON() {
        let modes = PlaybackModeStore(path: dir.appendingPathComponent("mode.json").path)
        XCTAssertEqual(PendingLibraryAddsStore(beside: modes).path, dir.appendingPathComponent("pending-adds.json").path)
    }
}
