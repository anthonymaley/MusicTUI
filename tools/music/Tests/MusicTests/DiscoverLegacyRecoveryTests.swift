import XCTest
@testable import music

/// Phase 3 step 1 (Option B): recovery finishes what an older version's journal
/// names, standing alone, and cannot make a copy.
final class DiscoverLegacyRecoveryScanTests: XCTestCase {

    /// Every file recovery reaches for its work.
    private static let files = ["DiscoverLegacyRecovery", "DiscoverCopyJournal", "DiscoverCopyWatcher", "DiscoverModeGuard",
                                "DiscoverAlbumProof", "DiscoverAlbumSongGuard", "DiscoverAlbumEnd",
                                "DiscoverAlbumReconcile"]

    private var sources: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
    }

    private func code(_ path: String) throws -> String {
        try String(contentsOf: sources.appendingPathComponent(path), encoding: .utf8)
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    func testNothingRecoveryReachesCanMakeACopy() throws {
        let creating = ["make new", "duplicate ", "ensurePlaylist", "sendEnsurePlaylist", "addCatalogPlaylist",
                        "sendAddCatalogPlaylist", "libraryWrites", "SpanDACLibraryAdding", "SpanDACCatalogPlaylistOps",
                        "LibraryAddConsent", "createPlaylist", "writeBeforeSet", "journal.insert", ".insert(entry",
                        "DiscoverCopyJournalStore", "DiscoverBeforeSetStore", "DiscoverCopySeams",
                        "DiscoverAlbumSeams", "DiscoverCopySequencer", "DiscoverCopyTransaction",
                        "DiscoverAlbumTransaction", "discoverPlaylistPrefix +"]
        for file in Self.files {
            var text = try code("TUI/\(file).swift")
            // The concrete store's own name holds the protocol's.
            text = text.replacingOccurrences(of: "FileDiscoverCopyJournalStore", with: "")
            for word in creating {
                XCTAssertFalse(text.contains(word), "\(file).swift reaches `\(word)`")
            }
        }
    }

    func testTheShellRunsRecoveryAndNoneOfTheCreatingHalf() throws {
        let shell = try code("TUI/Shell/Shell.swift")
        XCTAssertTrue(shell.contains("makeDiscoverLegacyRecovery("))
        for word in ["makeDiscoverPlayRuntime", "makeDiscoverCopyRuntime", "DiscoverCopySeams", "DiscoverAlbumSeams"] {
            XCTAssertFalse(shell.contains(word), "the shell reaches `\(word)`")
        }
    }
}

/// Recovery over a real journal file, as an older version left it.
final class DiscoverLegacyRecoveryTests: XCTestCase {
    private typealias F = DFHC2Fixture

    private var directory: URL!
    private var scripts: [String] = []
    private var answer: (String) -> String? = { _ in nil }
    private var toasts: [DiscoverToast] = []
    private var copiesAsked: [String] = []
    private var copiesFound: [CatalogPlaylistCopy] = []
    private var spandacSelected = true
    private var queued: [() -> Void] = []
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("music-recovery-\(UUID().uuidString)")
        scripts = []; toasts = []; copiesAsked = []; copiesFound = []; queued = []
        spandacSelected = true
        answer = { _ in nil }
    }

    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    private struct NoRelations: SpanDACLibraryRelationsReading {
        var offersAlbumCleanup: Bool { false }
        func relations(catalogueIDs: [String]) throws -> [String: [String?]] { throw SpanDACLibraryOpError.notOffered }
    }

    private func recovery() -> DiscoverLegacyRecovery {
        let store = FileDiscoverCopyJournalStore(paths: DiscoverCopyPaths(directory: directory))
        let run: ScriptRunner = { [unowned self] script in scripts.append(script); return answer(script) }
        return composeDiscoverLegacyRecovery(DiscoverRecoveryParts(
            journal: store, beforeSet: store,
            findCopies: { [unowned self] id in copiesAsked.append(id); return copiesFound },
            relations: { NoRelations() },
            readEntryIDs: { _ in nil },
            spandacDataSelected: { [unowned self] in spandacSelected },
            modes: DiscoverModeGuard.Seams(restore: { discoverModeRestore(run: run, $0) }),
            run: run, runProofRead: run, runGuard: run,
            now: { [unowned self] in clock }, log: { _ in },
            enqueue: { [unowned self] in queued.append($0) },
            post: { [unowned self] in toasts.append($0) }))
    }

    private func onDisk() throws -> [DiscoverCopyEntry] {
        try FileDiscoverCopyJournalStore(paths: DiscoverCopyPaths(directory: directory)).entries()
    }

    /// The bytes an earlier release wrote, not this build's encoder.
    private func writeOldJournal(_ entries: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Data("{\"entries\":[\(entries)],\"format\":1}".utf8)
            .write(to: directory.appendingPathComponent("journal.json"))
    }

    private func old(_ txn: String, _ state: String, hex: String?) -> String {
        let id = hex.map { "\"hex\":\"\($0)\"," } ?? ""
        return "{\"copies_read\":0,\"copy_seen\":false,\"created_at\":1791032110,\(id)\"playlist_id\":\"pl.\(txn)\","
            + "\"state\":\"\(state)\",\"title\":\"\(txn)\",\"told_at_launch\":false,\"txn\":\"\(txn)\","
            + "\"updated_at\":1791032125,\"watching\":false}"
    }

    func testAnOldJournalIsFinishedAndOnlyItsProvenCopyIsDeleted() throws {
        let ours = "00000000000000A1", his = "00000000000000B2", unsure = "00000000000000C3"
        try writeOldJournal([old("ours", "listening", hex: ours), old("his", "preexisting", hex: his),
                             old("unsure", "uncertain", hex: unsure), old("done", "closed", hex: "00000000000000D4")]
            .joined(separator: ","))
        answer = { script in
            if script == discoverCopyEndScript(hex: ours, delete: true) { return "deleted" }
            if script == discoverCopyEndScript(hex: his, delete: false) { return "kept" }
            return nil
        }
        recovery().run(atLaunch: true)

        XCTAssertEqual(scripts, [discoverCopyEndScript(hex: ours, delete: true),
                                 discoverCopyEndScript(hex: his, delete: false)],
                       "one deleting script, for the copy the journal proves; the uncertain one is never named")
        XCTAssertEqual(try onDisk().map(\.state), [.closed, .closed, .uncertain, .closed])
        XCTAssertEqual(copiesAsked, [])
        XCTAssertEqual(toasts.count, 1, "he is told once about the one it left")
        recovery().run(atLaunch: true)
        XCTAssertEqual(scripts.count, 2, "nothing is left to delete at the next launch")
        XCTAssertEqual(toasts.count, 1)
    }

    func testACopyStillPlayingIsWatchedThenEndedOnTheQueue() throws {
        let hex = "00000000000000A1"
        try writeOldJournal(old("ours", "owned", hex: hex))
        answer = { $0 == discoverCopyEndScript(hex: hex, delete: true) ? "spared" : nil }
        let recovery = recovery()
        recovery.run(atLaunch: true)
        XCTAssertEqual(try onDisk().map(\.state), [.listening])
        XCTAssertEqual(recovery.watcher.watchedHexes(), [hex])

        answer = { $0 == discoverCopyEndScript(hex: hex, delete: true) ? "deleted" : nil }
        recovery.handleEnd("ours")
        XCTAssertEqual(try onDisk().map(\.state), [.closed])
    }

    /// He restarts the leftover playlist after its end was queued and before
    /// it ran: spared, watched again, and his shuffle and repeat stay as they
    /// are until it really ends. Then it goes and both go back, once.
    func testHeRestartsItBeforeTheQueuedEndRunsAndHisModesWaitForTheRealEnd() throws {
        let hex = "00000000000000A1"
        try seedDiscoverJournal([F.entry("ours", .listening, hex: hex, watching: true, priorShuffle: true,
                                         priorRepeat: "all")], at: DiscoverCopyPaths(directory: directory))
        var playing = true
        var deleted = 0, modeSets = 0
        answer = { script in
            if script == discoverCopyObservationScript { return playing ? "playing|\(hex)|T1" : "stopped||" }
            if script == discoverCopyEndScript(hex: hex, delete: true) {
                if playing { return "spared" }
                deleted += 1
                return "deleted"
            }
            guard script.contains("shuffleNow") else { return nil }
            if playing { return "held|\(hex)" }
            modeSets += 1
            return "set|true,all"
        }
        let recovery = recovery()
        func endIsSeen() {
            playing = false
            recovery.tick()
            clock += DiscoverCopyTiming.endEvidenceGap
            recovery.tick()
        }
        recovery.run(atLaunch: true)
        XCTAssertEqual(recovery.watcher.watchedHexes(), [hex], "still playing at launch")

        endIsSeen()
        XCTAssertEqual(queued.count, 1, "the end is queued, not yet run")
        playing = true
        queued.removeFirst()()
        XCTAssertEqual([deleted, modeSets], [0, 0], "spared, and nothing set while it plays")
        XCTAssertEqual(try onDisk().first?.priorShuffle, true)
        XCTAssertNil(try onDisk().first?.restorePending, "an ordinary record stays ordinary")
        XCTAssertEqual(recovery.watcher.watchedHexes(), [hex], "watched again")

        endIsSeen()
        XCTAssertEqual(queued.count, 1)
        queued.removeFirst()()
        XCTAssertEqual([deleted, modeSets], [1, 1])
        XCTAssertEqual(try onDisk().map(\.state), [.closed])
        XCTAssertNil(try onDisk().first?.priorShuffle)
        XCTAssertNil(try onDisk().first?.priorRepeat)
    }

    /// An add whose answer an older version never saw: asked about read-only,
    /// and never re-sent.
    func testAnUnfinishedAddIsOnlyLookedUp() throws {
        try writeOldJournal(old("sent", "intent", hex: nil))
        spandacSelected = false
        recovery().run(atLaunch: true)
        XCTAssertEqual(copiesAsked, [], "SpanDAC is not asked unless it is the data source")
        XCTAssertEqual(try onDisk().map(\.state), [.intent])

        spandacSelected = true
        recovery().run(atLaunch: true)
        XCTAssertEqual(copiesAsked, ["pl.sent"])
        XCTAssertEqual(try onDisk().map(\.state), [.closed], "no copy: nothing to finish")
        XCTAssertEqual(scripts, [])
    }

    func testAnUnreadableOrNewerJournalIsLeftExactlyAsItWas() throws {
        for text in ["not json", "{\"entries\":[],\"format\":99}"] {
            try writeOldJournal("")
            let file = directory.appendingPathComponent("journal.json")
            try Data(text.utf8).write(to: file)
            recovery().run(atLaunch: true)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), text)
        }
        XCTAssertEqual(scripts, [])
        XCTAssertEqual(toasts, [])
    }
}
