// tools/music/Tests/MusicTests/PendingLibraryAddsStoreTests.swift
//
// The write-ahead record's own guarantees (review B4, ruling R-1):
//   - check, record and mark-sending are one locked step, so two stores on
//     one file (two MusicTUI processes) never both send a song;
//   - a later batch needs its transaction; completion removes only what is
//     finished, never another add that has sent nothing yet;
//   - an fsync that fails is reported, never ignored;
//   - an unconfirmed submission stops blocking a re-add after 24 hours, and
//     only a fresh yes, for songs still confirmed absent, adds again.
// Fakes only: a temporary directory, an injected wall clock, a scripted
// Companion. Two `PendingLibraryAddsStore`s on one path stand in for two
// processes: each takes its own `flock` on its own descriptor, which
// conflicts exactly as it would across processes.
import XCTest
@testable import music

final class PendingLibraryAddsStoreTests: XCTestCase {

    private var dir: URL!
    private var path: String { dir.appendingPathComponent("pending-adds.json").path }

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("plas-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func entry(_ txn: String, _ ids: [String]) -> PendingLibraryAdd {
        PendingLibraryAdd(txn: txn, title: "GTA VI", storefront: nil, account: nil, destination: "library",
                          orderedIDs: ids, preexisting: [], authorized: ids, batches: [], songs: [:])
    }

    // MARK: - One locked step (B4)

    func testTwoStoresOnOneFileNeverBothSendASong() throws {
        let a = PendingLibraryAddsStore(path: path)
        let b = PendingLibraryAddsStore(path: path)

        XCTAssertEqual(try a.beginBatch(txn: "A", ids: ["1", "2", "3"], recording: entry("A", ["1", "2", "3"])),
                       ["1", "2", "3"])
        XCTAssertEqual(try b.beginBatch(txn: "B", ids: ["2", "3", "4"], recording: entry("B", ["2", "3", "4"])),
                       ["4"], "the other store re-sent songs the first had marked sending")
        XCTAssertEqual(try b.beginBatch(txn: "C", ids: ["1", "2"], recording: entry("C", ["1", "2"])), [],
                       "nothing left to send")
        XCTAssertEqual(try a.load().map(\.txn), ["A", "B"], "a transaction with nothing to send is not recorded")
        XCTAssertEqual(try a.load().map { $0.batches.map(\.outcome) }, [[.sending], [.sending]])
    }

    /// Many threads, two stores, the same songs: every song is handed out
    /// to exactly one sender.
    func testInterleavedBeginsAcrossTwoStoresHandOutEachSongOnce() throws {
        let stores = [PendingLibraryAddsStore(path: path), PendingLibraryAddsStore(path: path)]
        let songs = (1...12).map(String.init)
        let lock = NSLock()
        var handedOut: [String] = []
        var errors: [Error] = []
        DispatchQueue.concurrentPerform(iterations: 24) { i in
            let store = stores[i % 2]
            let ids = Array(songs.shuffled().prefix(6))
            do {
                let got = try store.beginBatch(txn: "T\(i)", ids: ids, recording: entry("T\(i)", ids))
                lock.lock(); handedOut += got; lock.unlock()
            } catch {
                lock.lock(); errors.append(error); lock.unlock()
            }
        }
        XCTAssertEqual(errors.count, 0, "\(errors)")
        XCTAssertEqual(handedOut.count, Set(handedOut).count, "a song was handed to two senders: \(handedOut)")
        let recorded = try stores[0].load().flatMap { $0.batches.flatMap(\.ids) }
        XCTAssertEqual(recorded.sorted(), handedOut.sorted(), "the record lost or invented a batch")
    }

    func testALaterBatchNeedsItsTransactionAndSendsNothingWithout() throws {
        let store = PendingLibraryAddsStore(path: path)
        XCTAssertThrowsError(try store.beginBatch(txn: "gone", ids: ["1"])) {
            XCTAssertEqual(($0 as? PendingLibraryAddsError)?.message, pendingAddsTransactionGone)
        }
        XCTAssertEqual(try store.load(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    /// The add path: a transaction removed by another MusicTUI between two
    /// batches stops the add before the next send.
    func testAnAddWhoseTransactionVanishesSendsNoFurtherBatch() throws {
        let store = PendingLibraryAddsStore(path: path)
        let other = PendingLibraryAddsStore(path: path)
        let companion = LibraryAddAndVerifyTests.FakeCompanion()
        let all = (1...60).map { String(9000 + $0) }
        let check = LibraryAddAndVerifyTests.FakeCheck(companion)
        let seams = LibraryAddVerifySeams(
            arrival: LibraryArrivalSeams(lookup: { try companion.lookup(catalogueIDs: $0) },
                                         verify: { try check.verify($0, $1) }, clock: FakeArrivalClock().clock),
            newTxnID: { "mine" },
            checkpoint: { phase in
                if phase == .batchSent { try other.update { $0.removeAll { $0.txn == "mine" } } }
            })
        let plan = LibraryAddPlan(title: "GTA VI", orderedIDs: all, owned: [:], toAdd: all, waiting: [],
                                  cantCheck: [])
        let outcome = try libraryAddAndVerify(plan, consent: testAddConsent(all, title: "GTA VI"),
                                              library: companion, store: store, seams: seams)
        guard case .refused(let why) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(why.contains(pendingAddsTransactionGone), why)
        XCTAssertEqual(companion.adds.map(\.count), [50], "a batch went out with no record of it")
    }

    /// Completion removes this transaction, and any other whose submitted
    /// songs are all verified, but never one that has sent nothing yet.
    func testCompletionLeavesAnotherInFlightAddAlone() throws {
        let store = PendingLibraryAddsStore(path: path)
        _ = try store.beginBatch(txn: "A", ids: ["1"], recording: entry("A", ["1"]))
        _ = try store.beginBatch(txn: "B", ids: ["2"], recording: entry("B", ["2"]))
        try store.update { $0.append(self.entry("C", ["3"])) }   // recorded, nothing sent yet
        try store.recordSongs(["1": PendingLibraryAddSong(companionAlias: nil, verifiedHex: "00000000000000A1")])

        try store.complete(txn: "A")

        XCTAssertEqual(try store.load().map(\.txn), ["B", "C"])
    }

    // MARK: - fsync, honestly (B4)

    func testAFailedDirectorySyncIsReportedAndNothingIsSent() throws {
        let store = PendingLibraryAddsStore(path: path)
        var calls = 0
        store.sync = { fd in calls += 1; return calls == 1 ? fsync(fd) : -1 }   // the file syncs, its directory doesn't
        XCTAssertThrowsError(try store.beginBatch(txn: "A", ids: ["1"], recording: entry("A", ["1"]))) {
            XCTAssertEqual(($0 as? PendingLibraryAddsError)?.message, pendingAddsNotDurable)
        }

        let companion = LibraryAddAndVerifyTests.FakeCompanion()
        let fresh = PendingLibraryAddsStore(path: dir.appendingPathComponent("other.json").path)
        fresh.sync = { _ in -1 }
        let seams = LibraryAddVerifySeams(
            arrival: LibraryArrivalSeams(lookup: { try companion.lookup(catalogueIDs: $0) },
                                         verify: { _, _ in [:] }, clock: FakeArrivalClock().clock))
        let plan = LibraryAddPlan(title: "GTA VI", orderedIDs: ["9001"], owned: [:], toAdd: ["9001"], waiting: [],
                                  cantCheck: [])
        let outcome = try libraryAddAndVerify(plan, consent: testAddConsent(["9001"], title: "GTA VI"),
                                              library: companion, store: fresh, seams: seams)
        XCTAssertEqual(outcome, .refused(pendingAddsUnwritable))
        XCTAssertEqual(companion.adds, [], "sent while the record could not be made durable")
    }

    func testAFailedFileSyncLeavesTheOldRecordAndNoTemporaryFile() throws {
        let store = PendingLibraryAddsStore(path: path)
        _ = try store.beginBatch(txn: "A", ids: ["1"], recording: entry("A", ["1"]))
        store.sync = { _ in -1 }
        XCTAssertThrowsError(try store.beginBatch(txn: "B", ids: ["2"], recording: entry("B", ["2"])))
        store.sync = { fsync($0) }
        XCTAssertEqual(try store.load().map(\.txn), ["A"])
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".tmp") }
        XCTAssertEqual(leftovers, [])
    }

    func testTheLockFileSitsBesideTheRecord() throws {
        let store = PendingLibraryAddsStore(path: path)
        XCTAssertEqual(store.lockPath, path + ".lock")
        _ = try store.load()
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.lockPath))
    }

    // MARK: - Expiry after 24 hours (R-1)

    private final class WallClock {
        var date = Date(timeIntervalSince1970: 1_800_000_000)
        func advance(hours: Double) { date += hours * 3600 }
    }

    /// R-1, extended by Anthony's D2 (2026-12-20): every unverified submission
    /// stops blocking a re-add after 24 hours, a CONFIRMED `sent` one that
    /// never appeared included.
    func testEveryUnverifiedSubmissionStopsBlockingAfter24HoursSentIncluded() throws {
        let store = PendingLibraryAddsStore(path: path)
        let clock = WallClock()
        store.now = { clock.date }
        _ = try store.beginBatch(txn: "A", ids: ["1"], recording: entry("A", ["1"]))       // stuck sending
        _ = try store.beginBatch(txn: "B", ids: ["2"], recording: entry("B", ["2"]))
        try store.finishBatch(txn: "B", ids: ["2"], outcome: .unknown)                       // stuck unknown
        _ = try store.beginBatch(txn: "C", ids: ["3"], recording: entry("C", ["3"]))
        try store.finishBatch(txn: "C", ids: ["3"], outcome: .sent)                          // sent, never appeared

        clock.advance(hours: 23.9)
        XCTAssertEqual(try store.unverifiedSubmittedIDs(), ["1", "2", "3"])

        clock.advance(hours: 0.2)
        XCTAssertEqual(try store.unverifiedSubmittedIDs(), [],
                       "a song Companion said it sent but that never appeared blocked a re-add past a day")
        XCTAssertEqual(try store.load().first?.createdAt, Date(timeIntervalSince1970: 1_800_000_000))

        // The next write drops all three: they block nothing.
        try store.update { _ in }
        XCTAssertEqual(try store.load(), [])
    }

    private let legacyRecord = #"{"adds":[{"authorized":["1"],"batches":[{"ids":["1"],"outcome":"sent"}],"destination":"library","orderedIDs":["1"],"preexisting":[],"songs":{},"title":"GTA VI","txn":"old"}],"version":1}"#

    private func writeLegacy(modified: Date) throws {
        try Data(legacyRecord.utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: path)
    }

    /// D2: an entry from before `createdAt` existed is stamped the moment the
    /// record is LOADED, with the file's modification time, and the stamp is
    /// written back, so a record that is only ever read cannot keep it
    /// blocking forever.
    func testAnEntryFromBeforeCreatedAtIsStampedOnLoadFromTheFilesTime() throws {
        let store = PendingLibraryAddsStore(path: path)
        let clock = WallClock()
        store.now = { clock.date }
        let written = clock.date - 2 * 3600
        try writeLegacy(modified: written)

        XCTAssertEqual(try store.unverifiedSubmittedIDs(), ["1"], "a two-hour-old entry stopped blocking")
        // Stamped and written back: another store reading the file sees the stamp.
        let raw = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertTrue(raw.contains("createdAt"), raw)
        XCTAssertEqual(try PendingLibraryAddsStore(path: path).load().first?.createdAt, written)

        clock.advance(hours: 22.1)
        XCTAssertEqual(try store.unverifiedSubmittedIDs(), [], "it did not expire a day after it was written")
    }

    /// A legacy record last written more than a day ago expires on its first
    /// read, and is gone at the next write.
    func testALegacyEntryWrittenOverADayAgoExpiresOnItsFirstRead() throws {
        let store = PendingLibraryAddsStore(path: path)
        let clock = WallClock()
        store.now = { clock.date }
        try writeLegacy(modified: clock.date - 30 * 3600)
        XCTAssertEqual(try store.unverifiedSubmittedIDs(), [])
        try store.update { _ in }
        XCTAssertEqual(try store.load(), [])
    }

    /// A migration that cannot be written is reported, not swallowed: the
    /// store fails closed.
    func testAMigrationThatCannotBeWrittenIsReported() throws {
        let store = PendingLibraryAddsStore(path: path)
        try writeLegacy(modified: Date())
        store.sync = { _ in -1 }
        XCTAssertThrowsError(try store.unverifiedSubmittedIDs())
        store.sync = { fsync($0) }
        XCTAssertNotNil(try store.load().first?.createdAt)
    }

    // MARK: - D2: a journal transition that fails is said, never swallowed

    private func addSeams(_ companion: LibraryAddAndVerifyTests.FakeCompanion, failWritesAfter phase: PendingLibraryAddPhase,
                          store: PendingLibraryAddsStore) -> LibraryAddVerifySeams {
        let check = LibraryAddAndVerifyTests.FakeCheck(companion)
        return LibraryAddVerifySeams(
            arrival: LibraryArrivalSeams(lookup: { try companion.lookup(catalogueIDs: $0) },
                                         verify: { try check.verify($0, $1) }, clock: FakeArrivalClock().clock),
            checkpoint: { reached in if reached == phase { store.sync = { _ in -1 } } })
    }

    /// The batch's outcome cannot be recorded: the add stops there and says
    /// so; nothing more is sent, nothing plays, and the record still holds
    /// the batch as on its way (the safe side).
    func testAnOutcomeTheRecordCannotTakeStopsTheAddAndIsSaid() throws {
        let store = PendingLibraryAddsStore(path: path)
        let companion = LibraryAddAndVerifyTests.FakeCompanion()
        let all = (1...60).map { String(9000 + $0) }
        let plan = LibraryAddPlan(title: "GTA VI", orderedIDs: all, owned: [:], toAdd: all, waiting: [], cantCheck: [])
        let outcome = try libraryAddAndVerify(plan, consent: testAddConsent(all, title: "GTA VI"), library: companion,
                                              store: store, seams: addSeams(companion, failWritesAfter: .batchSending,
                                                                            store: store))
        XCTAssertEqual(outcome, .refused(libraryAddRecordFailedLine("GTA VI", sent: 50, of: 60,
                                                                    why: pendingAddsUnwritable)))
        XCTAssertEqual(companion.adds.map(\.count), [50], "a second batch went out")
        store.sync = { fsync($0) }
        XCTAssertEqual(try store.load().first?.batches.map(\.outcome), [.sending])
    }

    /// A refused batch the record cannot drop: the refusal says the songs
    /// stay marked as on their way.
    func testABatchTheRecordCannotDropIsSaidWithTheRefusal() throws {
        let store = PendingLibraryAddsStore(path: path)
        let companion = LibraryAddAndVerifyTests.FakeCompanion()
        companion.addError = SpanDACLibraryOpError.failed("Companion said no.")
        let plan = LibraryAddPlan(title: "GTA VI", orderedIDs: ["9001"], owned: [:], toAdd: ["9001"], waiting: [],
                                  cantCheck: [])
        let outcome = try libraryAddAndVerify(plan, consent: testAddConsent(["9001"], title: "GTA VI"),
                                              library: companion, store: store,
                                              seams: addSeams(companion, failWritesAfter: .batchSending, store: store))
        guard case .refused(let why) = outcome else { return XCTFail("\(outcome)") }
        // Dropping the only batch removes the file, so the failing sync is the
        // directory's: "couldn't make sure ... was saved".
        XCTAssertTrue(why.hasSuffix(libraryAddRecordNotClearedNote(pendingAddsNotDurable)), why)
    }

    /// Every song verified but the record cannot be told: the songs still
    /// play, and the outcome carries why.
    func testAFinishTheRecordCannotTakeStillPlaysAndIsSaid() throws {
        let store = PendingLibraryAddsStore(path: path)
        let companion = LibraryAddAndVerifyTests.FakeCompanion()
        let plan = LibraryAddPlan(title: "GTA VI", orderedIDs: ["9001"], owned: [:], toAdd: ["9001"], waiting: [],
                                  cantCheck: [])
        let outcome = try libraryAddAndVerify(plan, consent: testAddConsent(["9001"], title: "GTA VI"),
                                              library: companion, store: store,
                                              seams: addSeams(companion, failWritesAfter: .verifying, store: store))
        guard case .completeRecordKept(let hexes, let why) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(Set(hexes.keys), ["9001"])
        XCTAssertEqual(why, pendingAddsNotDurable, "the finished record's removal could not be made durable")
    }

    /// After expiry: the automatic path stays read-only (no consent, nothing
    /// added); a fresh yes adds again, and only songs Companion's relations
    /// read still confirms absent.
    func testAfterExpiryOnlyAFreshYesRetriesAndOnlySongsStillAbsent() throws {
        let store = PendingLibraryAddsStore(path: path)
        let clock = WallClock()
        store.now = { clock.date }
        let all = ["9001", "9002", "9003"]
        _ = try store.beginBatch(txn: "crashed", ids: all, recording: entry("crashed", all))   // then a crash
        let companion = LibraryAddAndVerifyTests.FakeCompanion()
        companion.own("9002")   // that one landed after all
        let check = LibraryAddAndVerifyTests.FakeCheck(companion)
        func statuses() -> [String: LibraryMembershipStatus] {
            Dictionary(uniqueKeysWithValues: all.map { id in
                (id, companion.library[id].map { LibraryMembershipStatus.owned(alias: $0) } ?? .absent) })
        }
        func seams() -> LibraryAddVerifySeams {
            LibraryAddVerifySeams(arrival: LibraryArrivalSeams(
                lookup: { try companion.lookup(catalogueIDs: $0) }, verify: { try check.verify($0, $1) },
                clock: FakeArrivalClock().clock))
        }

        // Within the day: read-only, waited on, nothing to add.
        clock.advance(hours: 2)
        guard case .reconcile(let early) = decideDiscoverMusicAppPlay(
            title: "GTA VI", ids: all, statuses: statuses(), pending: try store.unverifiedSubmittedIDs(),
            surface: .discoverRail, kind: .album, output: .musicAppAirPlay) else { return XCTFail("not a reconcile") }
        XCTAssertEqual(early.toAdd, [])

        // A day later: the stuck songs need a NEW yes; the one that landed is his.
        clock.advance(hours: 23)
        let decision = decideDiscoverMusicAppPlay(
            title: "GTA VI", ids: all, statuses: statuses(), pending: try store.unverifiedSubmittedIDs(),
            surface: .discoverRail, kind: .album, output: .musicAppAirPlay)
        guard case .needsConsent(let plan, let request) = decision else { return XCTFail("\(decision)") }
        XCTAssertEqual(plan.toAdd, ["9001", "9003"], "an owned song was offered for re-adding")
        XCTAssertEqual(request.addCount, 2)

        // Without the yes nothing is added.
        let refused = try libraryAddAndVerify(plan, consent: nil, library: companion, store: store, seams: seams())
        guard case .refused = refused else { return XCTFail("\(refused)") }
        XCTAssertEqual(companion.adds, [])

        // With a fresh yes, exactly those two.
        let yes = LibraryAddConsent.fromConsentPrompt(request, fence: nil)
        let outcome = try libraryAddAndVerify(plan, consent: yes, library: companion, store: store, seams: seams())
        guard case .complete = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(companion.adds, [["9001", "9003"]])
    }
}
