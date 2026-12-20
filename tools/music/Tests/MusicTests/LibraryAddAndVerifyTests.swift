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
        func verify(_ hexes: [String]) throws -> [String: String] {
            lock.lock(); defer { lock.unlock() }
            batches.append(hexes)
            if failing.contains(batches.count) { throw PendingLibraryAddsError(message: libraryCheckUnreadable) }
            let known = Set(companion.library.values.compactMap(persistentIDHex(fromAlias:)))
            return Dictionary(uniqueKeysWithValues: hexes.filter(known.contains).map { ($0, "Song") })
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
                                         verify: { try check.verify($0) }, clock: clock.clock, progress: progress),
            policy: policy,
            checkpoint: { phase in if phase == crashAfter { throw SimulatedCrash(phase: phase) } })
    }

    private func consent(_ ids: [String]) -> LibraryAddConsent { testAddConsent(ids, title: "GTA VI") }

    // MARK: - The batched local check

    func testTheBatchedCheckIsOneScriptForEveryAliasAndReadsLibraryTracksOnly() {
        let script = libraryAliasBatchVerificationScript(["00000000000000A1", "00000000000000A2"])
        XCTAssertEqual(script, """
        set fs to (ASCII character 31)
        set out to ""
        repeat with idRef in {"00000000000000A1", "00000000000000A2"}
            set pidText to contents of idRef
            try
                set hits to (every track of library playlist 1 whose persistent ID is pidText)
                if (count of hits) is 1 then
                    set out to out & pidText & fs & (name of item 1 of hits) & linefeed
                end if
            end try
        end repeat
        return out
        """)
        XCTAssertFalse(script.contains("whose name"), "never a name search")
        XCTAssertFalse(script.contains("user playlist"), "the library playlist only")
    }

    func testTheBatchedCheckParsesHexAndNameAndDropsAnythingElse() {
        let fs = "\u{1F}"
        let raw = "00000000000000A1\(fs)Song | One\n" + "garbage\n" + "XYZ\(fs)Bad\n" + "00000000000000a2\(fs)Two\n"
        XCTAssertEqual(parseLibraryAliasBatchVerification(raw),
                       ["00000000000000A1": "Song | One", "00000000000000A2": "Two"])
    }

    func testAFailedCheckScriptIsAnErrorNotNotFound() {
        XCTAssertThrowsError(try verifyLibraryAliasesBatch(["00000000000000A1"], run: { _ in nil }))
        XCTAssertEqual(try verifyLibraryAliasesBatch([], run: { _ in XCTFail("ran"); return nil }), [:])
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
        XCTAssertEqual(companion.adds, [all])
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
                       ["9001", "9002", "9003"].map { hexes[$0]! }, "the repeated song plays once, at its first place")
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
    /// was written as sending is never sent again; only a crash before that
    /// (nothing sent) lets a NEW consent add.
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
            case .recorded:
                // Nothing was sent: the songs are still to add, with a new yes.
                XCTAssertEqual(sentBeforeCrash, 0, "\(phase)")
                guard case .needsConsent(let p, _) = decision else { return XCTFail("\(phase): \(decision)") }
                let outcome = try libraryAddAndVerify(p, consent: consent(p.toAdd), library: companion, store: store,
                                                      seams: seams(companion, check, clock: FakeArrivalClock()))
                guard case .complete = outcome else { return XCTFail("\(phase): \(outcome)") }
                XCTAssertEqual(companion.adds, [all], "\(phase)")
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
