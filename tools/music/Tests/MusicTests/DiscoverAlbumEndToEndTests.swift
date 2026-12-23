// tools/music/Tests/MusicTests/DiscoverAlbumEndToEndTests.swift
//
// Finishing an ALBUM an earlier version played through a temporary container,
// end to end over fakes. `WAlbumWorld.play` leaves the journal, B's side file
// and the library exactly as that version recorded them while the album
// played; MusicTUI itself can no longer do it. From there everything is the
// production composition (`composeDiscoverLegacyRecovery`): the REAL journal
// (in a temporary directory), watcher, proof collector, song guard, cleaner,
// reconciler and deletion guard, over `FakeLibraryRelations` and a fake
// `ScriptRunner` that answers every script from one scripted fake library.
//
// The fake library MODELS each script's contract; it does not run AppleScript.
// No Music.app, no osascript, no socket, no audio, nothing under
// ~/.config/music: nothing here says it works against Music.app or Apple.
import XCTest
@testable import music

/// One row of the fake library.
struct WLibraryRow {
    var hex: String
    var title: String
    var artist: String
    var durationMS: Int
    var dateAdded: Int
    var cloud: String
    var loved = false
    var albumLoved = false
    /// The catalogue id this row is related to (what `slice.libraryRelations`
    /// counts), and from when the relation reads.
    var relatedTo: String?
    var relationVisibleAt: Date?
}

/// One user playlist of the fake library.
struct WLibraryList {
    var hex: String
    var name: String
    var smart: Bool
    var tracks: [String]
}

/// A relations reader that refreshes `FakeLibraryRelations` from the model
/// immediately before every read, then asks it (so its record holds).
final class WLiveRelations: SpanDACLibraryRelationsReading {
    private unowned let world: WAlbumWorld
    init(world: WAlbumWorld) { self.world = world }
    var offersAlbumCleanup: Bool { world.relations.offersAlbumCleanup }
    func relations(catalogueIDs: [String]) throws -> [String: [String?]] {
        world.relationsCallCount += 1
        world.beforeRelationsRead?(world.relationsCallCount)
        world.refreshRelations()
        return try world.relations.relations(catalogueIDs: catalogueIDs)
    }
}

/// A clock that only moves when a test advances it.
final class WClock {
    private var time = Date(timeIntervalSince1970: 1_800_000_000)
    func now() -> Date { time }
    func advance(_ seconds: TimeInterval) { time = time.addingTimeInterval(seconds) }
}

/// Music.app's player, as the watcher and the guards read it.
struct WPlayer {
    var state = "stopped"
    var playlist: String?
    var track: String?
}

/// Everything recovery of an album reaches, faked, and the production
/// composition over it. One album, one fake library, one player.
final class WAlbumWorld {
    static let relationsDelay: TimeInterval = 41

    let directory: URL
    let paths: DiscoverCopyPaths
    let journal: FileDiscoverCopyJournalStore
    let relations = FakeLibraryRelations()
    var player = WPlayer()
    let clock = WClock()
    let status = StatusStore()
    let rows: [DiscoverItem]

    // The fake library.
    var tracks: [WLibraryRow] = []
    var lists: [WLibraryList] = []
    /// Every playlist hex the container end script may name (containers, and
    /// any copy a test registers).
    var containerHexes: [String] = []
    private(set) var beforeIDs: Set<String> = []
    private var nextAlias = 70_000

    /// How the container's making maps one catalogue id: return an existing row's hex to
    /// reuse it (a fold), or nil for the default (reuse a row related to the
    /// id, else a new subscription row added in the write's second).
    var mapOnEnsure: ((_ catalogueID: String) -> String?)?
    /// Changes a NEW row the ensure made, before it is stored.
    var tweakNewRow: ((_ catalogueID: String, _ row: inout WLibraryRow) -> Void)?
    /// Hexes whose P-read answers nothing (a failed call).
    var proofReadFails: Set<String> = []
    /// The container's IDs read, but its first track's name does not.
    var firstTrackUnreadable = false
    /// Told the 1-based index of every relations read, before it is answered.
    var beforeRelationsRead: ((Int) -> Void)?
    var relationsCallCount = 0

    // His modes.
    var shuffle = false
    var songRepeat: RepeatMode = .off

    // What the composition sent.
    struct GuardScript: Equatable { let hex: String; let live: [String]; let delete: Bool }
    private(set) var guardScripts: [GuardScript] = []
    /// Every script, by kind, in order: "proof:<hex>", "guard:<hex>",
    /// "find", "observe", "end:delete:<hex>", "end:check:<hex>", "unknown".
    private(set) var scripts: [String] = []
    private(set) var toasts: [DiscoverToast] = []

    // The action queue: every item, and the scripts each one sent.
    private var queue: [() -> Void] = []
    private var currentItem: [String]?
    private(set) var items: [[String]] = []

    /// This launch's recovery; `relaunch()` makes a fresh one.
    private(set) var recovery: DiscoverLegacyRecovery!

    init(rows: [DiscoverItem]) {
        self.rows = rows
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("music-w-album-\(UUID().uuidString)")
        precondition(!directory.path.contains("/.config/music"), "a test journal must be temporary")
        paths = DiscoverCopyPaths(directory: directory)
        journal = FileDiscoverCopyJournalStore(paths: paths)

        // His library before any play: two songs of his, on no album here.
        tracks = [
            WLibraryRow(hex: "00000000000ABC01", title: "His Song", artist: "Someone", durationMS: 200_000,
                        dateAdded: 1_300_000_000, cloud: "subscription"),
            WLibraryRow(hex: "00000000000ABC02", title: "His Other Song", artist: "Someone", durationMS: 210_000,
                        dateAdded: 1_300_000_100, cloud: "matched"),
        ]
        recovery = compose()
    }

    private func compose() -> DiscoverLegacyRecovery {
        let liveRelations = WLiveRelations(world: self)
        let poster = discoverToastPoster(status: status)
        let run: ScriptRunner = { [unowned self] in self.run($0) }
        return composeDiscoverLegacyRecovery(DiscoverRecoveryParts(
            journal: journal,
            beforeSet: journal,
            findCopies: { _ in XCTFail("an album asked for copies of a playlist"); return [] },
            relations: { liveRelations },
            readEntryIDs: { parseDiscoverEntryIDs(run(discoverEntryIDsScript(hex: $0))) },
            spandacDataSelected: { true },
            modes: DiscoverModeGuard.Seams(restore: { [unowned self] request in
                dfhModeRestoreContract(request, modes: (shuffle, songRepeat), player: playerRead) { s, r in
                    if let s { shuffle = s }
                    if let r { songRepeat = r }
                    return (shuffle, songRepeat)
                }
            }),
            run: run, runProofRead: run, runGuard: run,
            now: { [clock] in clock.now() },
            log: { _ in },
            enqueue: { [unowned self] in queue.append($0) },
            post: { [unowned self] toast in toasts.append(toast); poster(toast) }))
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    // MARK: The model

    func hexFor(alias: Int) -> String { persistentIDHex(fromAlias: "\(alias)")! }

    private func mintAlias() -> Int {
        nextAlias += 1
        return nextAlias
    }

    /// Adds a row of his before any play (it is then in B).
    @discardableResult
    func addHisRow(title: String, artist: String = "Album Artist", durationMS: Int, dateAdded: Int,
                   cloud: String, relatedTo: String? = nil) -> String {
        let hex = hexFor(alias: mintAlias())
        tracks.append(WLibraryRow(hex: hex, title: title, artist: artist, durationMS: durationMS,
                                  dateAdded: dateAdded, cloud: cloud, relatedTo: relatedTo,
                                  relationVisibleAt: relatedTo == nil ? nil : clock.now()))
        return hex
    }

    func row(_ hex: String) -> WLibraryRow? { tracks.first { $0.hex == hex } }

    /// FakeLibraryRelations answers the model as it is now: every row related
    /// to an id, once its relation reads.
    func refreshRelations() {
        let now = clock.now()
        var map: [String: [String?]] = [:]
        for item in rows { map[item.id] = [] }
        for track in tracks {
            guard let id = track.relatedTo, let at = track.relationVisibleAt, at <= now else { continue }
            let alias = String(UInt64(track.hex, radix: 16)!)
            map[id, default: []].append(alias)
        }
        relations.results = [.success(map)]
    }

    /// The container the earlier version had made, and a row per catalogue id.
    private func makeContainer(named name: String, ids: [String]) -> (hex: String, tracks: [String]) {
        let now = clock.now()
        var hexes: [String] = []
        for id in ids {
            if let mapped = mapOnEnsure?(id) {
                hexes.append(mapped)
                continue
            }
            if let related = tracks.first(where: { $0.relatedTo == id }) {
                hexes.append(related.hex)
                continue
            }
            guard let item = rows.first(where: { $0.id == id }) else { continue }
            var ms = 0
            if case .milliseconds(let value) = item.length { ms = value }
            var new = WLibraryRow(hex: hexFor(alias: mintAlias()), title: item.name, artist: item.subtitle ?? "",
                                  durationMS: ms, dateAdded: Int(floor(now.timeIntervalSince1970)),
                                  cloud: "subscription", relatedTo: id,
                                  relationVisibleAt: now.addingTimeInterval(Self.relationsDelay))
            tweakNewRow?(id, &new)
            tracks.append(new)
            hexes.append(new.hex)
        }
        let containerHex = hexFor(alias: mintAlias())
        lists.append(WLibraryList(hex: containerHex, name: name, smart: false, tracks: hexes))
        containerHexes.append(containerHex)
        return (containerHex, hexes)
    }

    var playerRead: DiscoverCopyPlayerRead {
        DiscoverCopyPlayerRead(state: player.state, playlistID: player.playlist, trackID: player.track)
    }

    private static let hexPattern = try! NSRegularExpression(pattern: #"persistent ID is "([0-9A-F]{16})""#)
    private static let livePattern = try! NSRegularExpression(pattern: #"plIDText is "([0-9A-F]{16})""#)
    private static let namePattern = try! NSRegularExpression(pattern: #"if plNameText is "((?:[^"\\]|\\.)*)" then"#)

    private static func matches(_ pattern: NSRegularExpression, _ text: String) -> [String] {
        pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    private func note(_ kind: String) {
        scripts.append(kind)
        currentItem?.append(kind)
    }

    /// The fake `ScriptRunner`, answering each script's contract from the model.
    private func run(_ script: String) -> String? {
        if script == discoverCopyObservationScript {
            note("observe")
            let read = playerRead
            return "\(read.state)|\(read.playlistID ?? "")|\(read.trackID ?? "")"
        }
        for hex in containerHexes {
            if script == discoverEntryIDsScript(hex: hex) {
                note("entries:" + hex)
                guard !firstTrackUnreadable, let list = lists.first(where: { $0.hex == hex }),
                      let first = list.tracks.first.flatMap(row) else { return nil }
                return [list.tracks.joined(separator: "\u{1F}"), first.title, first.artist, "\(first.durationMS)"]
                    .joined(separator: "\u{1E}")
            }
            for delete in [true, false] where script == discoverCopyEndScript(hex: hex, delete: delete) {
                note((delete ? "end:delete:" : "end:check:") + hex)
                guard let index = lists.firstIndex(where: { $0.hex == hex }) else { return "gone" }
                if player.state != "stopped", player.playlist == hex { return "spared" }
                guard delete else { return "kept" }
                lists.remove(at: index)
                return "deleted"
            }
        }
        if script.contains("foundText") {
            note("find")
            guard let wanted = Self.matches(Self.namePattern, script).first else { return nil }
            let found = lists.filter { escapeAppleScriptString($0.name) == wanted }.map(\.hex)
            return (["ok"] + found).joined(separator: "\n")
        }
        if script.contains("fieldSep") {
            guard let hex = Self.matches(Self.hexPattern, script).first else { return nil }
            note("proof:" + hex)
            if proofReadFails.contains(hex) { return nil }
            let sep = "\u{1F}"
            let hits = tracks.filter { $0.hex == hex }
            guard hits.count == 1, let found = hits.first else { return "count\(sep)\(hits.count)" }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .current
            formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
            let added = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(found.dateAdded)))
            return ["ok", found.title, found.artist, "\(found.durationMS)", added, found.cloud].joined(separator: sep)
        }
        if script.contains("liveHolds") {
            guard let hex = Self.matches(Self.hexPattern, script).first else { return nil }
            let live = Self.matches(Self.livePattern, script)
            let delete = script.contains("delete songRef")
            note("guard:" + hex)
            guardScripts.append(GuardScript(hex: hex, live: live, delete: delete))
            let hits = tracks.filter { $0.hex == hex }
            if hits.isEmpty { return "gone" }
            if hits.count != 1 { return "unreadable" }
            var liveHolds = false
            for list in lists where !list.smart && list.tracks.contains(hex) {
                if live.contains(list.hex) { liveHolds = true } else { return "kept|playlist|" + list.name }
            }
            if liveHolds { return "spared" }
            let found = hits[0]
            if found.loved { return "kept|loved" }
            if found.albumLoved { return "kept|album" }
            if player.state != "stopped" {
                let current = playerRead.trackID
                if current == nil || current == hex { return "spared" }
            }
            guard delete else { return "checked" }
            tracks.removeAll { $0.hex == hex }
            for index in lists.indices { lists[index].tracks.removeAll { $0 == hex } }
            return "deleted"
        }
        note("unknown")
        return nil
    }

    // MARK: Driving it

    /// Runs the action queue to empty, recording each item's scripts.
    func runQueue() {
        while !queue.isEmpty {
            let item = queue.removeFirst()
            currentItem = []
            item()
            items.append(currentItem ?? [])
            currentItem = nil
        }
    }

    /// The poller: one tick a second, then the queue.
    func advance(_ seconds: Int) {
        for _ in 0..<seconds {
            clock.advance(1)
            recovery.tick()
            runQueue()
        }
    }

    /// How far the earlier version got: playing; its write of the track IDs
    /// failed, so it removed the container and played nothing; or it was closed
    /// before the answer to the send came back.
    enum Reached { case playing, idsNotRecorded, sentOnly }

    /// What the earlier version recorded, step by step, playing the album from
    /// row `selected`: the relations read (R1), his library (B), R2, the send,
    /// the container and its track IDs. It then watched the container and
    /// started the proof, which these same parts still do. His shuffle and
    /// repeat were recorded and switched off before it played.
    func play(from selected: Int = 0, reached: Reached = .playing) throws {
        let idsRecorded = reached == .playing
        if beforeIDs.isEmpty { beforeIDs = Set(tracks.map(\.hex)) }
        let slice = Array(rows[selected...])
        let ids = slice.map(\.id)
        let reader = WLiveRelations(world: self)
        func counts() throws -> [Int] {
            let read = try reader.relations(catalogueIDs: ids)
            return ids.map { read[$0]?.count ?? 0 }
        }
        let txn = UUID().uuidString
        let r1 = try counts()
        let beforeFile = try seedDiscoverBeforeSet(txn: txn, ids: tracks.map(\.hex), at: paths)
        let r2 = try counts()
        let sentAt = clock.now().timeIntervalSince1970
        let name = discoverPlaylistPrefix + txn + discoverPlaylistNameSeparator + albumTestAlbum
        let container = makeContainer(named: name, ids: ids)
        let songs = slice.enumerated().map { index, row -> DiscoverAlbumSong in
            var ms: Int?
            if case .milliseconds(let value) = row.length { ms = value }
            return DiscoverAlbumSong(
                position: index + 1, catalogueID: row.id, title: row.name, artist: row.subtitle ?? "", durationMS: ms,
                relationsBefore: [r1[index], r2[index]], entryHex: idsRecorded ? container.tracks[index] : nil,
                alias: nil, cloudStatus: nil, state: r1[index] + r2[index] > 0 ? .preexisting : .pending,
                p4FirstSeenAt: nil, uncertainReason: nil, keptReason: nil, keptPlaylist: nil, deletedAt: nil)
        }
        var entry = DiscoverCopyEntry(
            txn: txn, playlistID: albumTestAlbumID, title: albumTestAlbum,
            state: idsRecorded ? .listening : reached == .sentOnly ? .intent : .owned,
            hex: reached == .sentOnly ? nil : container.hex, copiesRead: 0, watching: idsRecorded, copySeen: false, toldAtLaunch: false,
            priorShuffle: idsRecorded ? true : nil, priorRepeat: idsRecorded ? RepeatMode.all.rawValue : nil,
            createdAt: Int(sentAt), updatedAt: Int(sentAt),
            kind: .albumContainer, containerName: name, beforeFile: beforeFile, songs: songs)
        entry.writeSentAt = sentAt
        if idsRecorded {
            entry.entryIDs = container.tracks
        } else if reached == .idsNotRecorded {
            entry.listeningEnded = true
        }
        try seedDiscoverJournal([entry], at: paths)
        if reached == .sentOnly { return }
        if idsRecorded {
            player = WPlayer(state: "playing", playlist: container.hex, track: container.tracks.first)
            recovery.watcher.adopt(txn: txn, hex: container.hex)
        } else {
            _ = recovery.core.deleter.end(txn: txn)
        }
        recovery.collector.adopt(txn: txn)
        runQueue()
    }

    /// He stops: the watcher sees `stopped` long enough, and the end runs.
    func stop() {
        player = WPlayer()
        advance(5)
    }

    /// MusicTUI is opened again: a fresh recovery over what is on the disk.
    func relaunch() {
        queue = []
        recovery = compose()
        recovery.run(atLaunch: true)
        runQueue()
    }

    func entries() -> [DiscoverCopyEntry] { (try? journal.entries()) ?? [] }
    func entry(_ index: Int = 0) -> DiscoverCopyEntry? { entries().indices.contains(index) ? entries()[index] : nil }
    func songStates(_ index: Int = 0) -> [DiscoverAlbumSongState] { entry(index)?.songs?.map(\.state) ?? [] }
    func entryHexes(_ index: Int = 0) -> [String] { entry(index)?.entryIDs ?? [] }

    /// The before file's path for entry `index`, if recorded.
    func beforeFilePath(_ index: Int = 0) -> String? {
        entry(index)?.beforeFile.map { directory.appendingPathComponent($0).path }
    }

    /// The text of every toast, in order.
    var toastTexts: [String] {
        toasts.map { toast in
            switch toast {
            case .refused(let text), .progress(let text): return text
            }
        }
    }
}

/// Four album songs, 200 s to 203 s long.
func wAlbumRows(_ count: Int = 4) -> [DiscoverItem] {
    albumTestRows((0..<count).map { .milliseconds(200_000 + $0 * 1_000) })
}

final class DiscoverAlbumEndToEndTests: XCTestCase {

    override func setUp() {
        super.setUp()
        ExternalCallTripwire.shared.arm()
    }

    override func tearDown() {
        let escaped = ExternalCallTripwire.shared.disarm()
        XCTAssertEqual(escaped.count, 0, "a call escaped the fakes: \(escaped)")
        super.tearDown()
    }

    /// Playing from row 0, with the relations read and the proof finished.
    private func playAndProve(_ world: WAlbumWorld) throws {
        try world.play()
        world.advance(60)
    }

    private func assertHisModesAreBack(_ world: WAlbumWorld, line: UInt = #line) {
        XCTAssertEqual(world.shuffle, true, line: line)
        XCTAssertEqual(world.songRepeat, .all, line: line)
        XCTAssertNil(world.entry()?.priorShuffle, "the record is cleared", line: line)
        XCTAssertNil(world.entry()?.priorRepeat, line: line)
    }

    // MARK: (a) ordinary

    /// Four new rows; the relations appear at fake 41 s; every song is
    /// `owned`. The end deletes the container, then the songs in album order,
    /// one action-queue item each, and the library is back to its before-set.
    func testOrdinaryPlayProvesEverySongThenTheEndRemovesTheContainerThenEachSong() throws {
        let world = WAlbumWorld(rows: wAlbumRows())

        try world.play()

        let newRows = world.entryHexes()
        XCTAssertEqual(newRows.count, 4)
        XCTAssertTrue(world.beforeIDs.isDisjoint(with: newRows), "four NEW rows")
        XCTAssertEqual(world.songStates(), [.pending, .pending, .pending, .pending])
        let beforeFile = try XCTUnwrap(world.beforeFilePath())
        XCTAssertTrue(FileManager.default.fileExists(atPath: beforeFile), "B is on disk beside the journal")

        world.advance(40)
        XCTAssertEqual(world.songStates(), [.pending, .pending, .pending, .pending], "no relation before 41 s")
        world.advance(20)
        XCTAssertEqual(world.songStates(), [.owned, .owned, .owned, .owned])
        XCTAssertEqual(world.guardScripts, [], "nothing is deleted while he listens")
        XCTAssertEqual(world.shuffle, false, "his modes stay off while it plays")
        XCTAssertEqual(world.entry()?.priorShuffle, true)

        let itemsBefore = world.items.count
        world.stop()

        let endItems = Array(world.items[itemsBefore...]).filter { !$0.isEmpty }
        let container = try XCTUnwrap(world.containerHexes.first)
        XCTAssertEqual(endItems.first, ["end:delete:\(container)"], "the container goes first, alone")
        XCTAssertEqual(Array(endItems.dropFirst()), newRows.map { ["guard:\($0)"] },
                       "then each song, in album order, one item each")
        XCTAssertEqual(world.guardScripts.map(\.delete), [true, true, true, true])
        XCTAssertEqual(Set(world.tracks.map(\.hex)), world.beforeIDs, "the library is back to its before-set")
        XCTAssertEqual(world.lists.map(\.hex), [], "the container is gone")
        XCTAssertEqual(world.songStates(), [.deleted, .deleted, .deleted, .deleted])
        XCTAssertEqual(world.entry()?.state, .closed)
        XCTAssertEqual(world.toastTexts.last, discoverAlbumAllRemovedText(album: albumTestAlbum))
        XCTAssertFalse(FileManager.default.fileExists(atPath: beforeFile), "B's side file goes on close")
        assertHisModesAreBack(world)
    }

    // MARK: (b) design test 5

    /// The earlier version recorded song 2 as `preexisting` (he added it
    /// between its two relation reads; that decision is the seed's here, not
    /// recovery's). Recovery never sends a song-guard script that names it.
    func testASongWithARelationAtR2IsPreexistingAndNoGuardScriptNamesIt() throws {
        let world = WAlbumWorld(rows: wAlbumRows())
        var his: String?
        world.beforeRelationsRead = { [unowned world] call in
            guard call == 2, his == nil else { return }
            his = world.addHisRow(title: "Track 2", artist: "Album Artist", durationMS: 201_000,
                                  dateAdded: 1_700_000_000, cloud: "subscription",
                                  relatedTo: albumTestCatalogueID(2))
        }

        try playAndProve(world)
        world.stop()

        let hisHex = try XCTUnwrap(his)
        XCTAssertEqual(world.entry()?.songs?[1].relationsBefore, [0, 1])
        XCTAssertEqual(world.entryHexes()[1], hisHex, "the ensure reused his row")
        XCTAssertEqual(world.songStates(), [.deleted, .preexisting, .deleted, .deleted])
        XCTAssertFalse(world.guardScripts.contains { $0.hex == hisHex }, "a guard script named his song")
        XCTAssertNotNil(world.row(hisHex), "his song is still in his library")
        XCTAssertEqual(world.entry()?.state, .closed)
    }

    // MARK: (c) design test 8

    /// Its write of the track IDs had failed: the container is deleted,
    /// every song is `uncertain` (P3's first half cannot hold) and he is told,
    /// at the end and once more at the next launch; then the entry closes.
    func testAFailedRecorderWriteLeavesEverySongUncertainAndTold() throws {
        let world = WAlbumWorld(rows: wAlbumRows())

        try world.play(reached: .idsNotRecorded)

        XCTAssertEqual(world.lists.map(\.hex), [], "the container was deleted")
        XCTAssertEqual(world.entry()?.containerGone, true)
        let added = Set(world.tracks.map(\.hex)).subtracting(world.beforeIDs)
        XCTAssertEqual(added.count, 4)

        world.advance(60)

        XCTAssertEqual(world.songStates(), [.uncertain, .uncertain, .uncertain, .uncertain])
        XCTAssertEqual(world.entry()?.endTold, true)
        let left = discoverAlbumLeftText(titles: ["Track 1", "Track 2", "Track 3", "Track 4"], album: albumTestAlbum)
        XCTAssertEqual(world.toastTexts.last, left, "told at the end")
        XCTAssertEqual(world.guardScripts, [], "no song reached the guard")
        XCTAssertEqual(Set(world.tracks.map(\.hex)).subtracting(world.beforeIDs), added, "every song was left")
        XCTAssertNotEqual(world.entry()?.state, .closed, "open until the launch repeat")

        world.relaunch()

        XCTAssertEqual(world.toastTexts.last, left, "told once more at the next launch")
        XCTAssertEqual(world.entry()?.songs?.map(\.toldAtLaunch), [true, true, true, true])
        XCTAssertEqual(world.entry()?.state, .closed)
        let toldCount = world.toastTexts.filter { $0 == left }.count
        world.relaunch()
        XCTAssertEqual(world.toastTexts.filter { $0 == left }.count, toldCount, "never a third time")
    }

    // MARK: (d) design test 21

    /// Decision 5, pinned so the accepted residual stays visible: he adds song
    /// 2 himself while it plays, and Apple folds his add into OUR row (same
    /// e_i, still one relation). Nothing tells the two apart, so it is deleted.
    func testHisAddFoldedIntoOurRowIsDeleted() throws {
        let world = WAlbumWorld(rows: wAlbumRows())
        try playAndProve(world)
        let ours = world.entryHexes()[1]
        // The fold: no new row, the same relation; the model is unchanged.
        let rowsBefore = world.tracks.count
        world.refreshRelations()
        XCTAssertEqual(world.tracks.filter { $0.relatedTo == albumTestCatalogueID(2) }.map(\.hex), [ours])
        XCTAssertEqual(world.tracks.count, rowsBefore)

        world.stop()

        XCTAssertEqual(world.songStates()[1], .deleted)
        XCTAssertTrue(world.guardScripts.contains { $0.hex == ours && $0.delete })
        XCTAssertNil(world.row(ours), "his folded add went with our row (decision 5)")
    }

    // MARK: (e) design test 22

    private enum Arm3: String, CaseIterable {
        case relationBefore, reusedInBFreshDate, reusedMatchedWithRelation, titleMismatch,
             addedOneSecondEarly, addedThreeSecondsLate, addedTwoSecondsLate, measured, duplicateRow,
             unreadableRead
    }

    /// Every row of section 5's table, each one alone, with song 3 his: his
    /// original's ID appears in no song-guard script ever sent, and his row is
    /// still in his library after the end.
    func testArmThreeRowsNeverNameHisOriginalInAGuardScript() throws {
        for arm in Arm3.allCases {
            let world = WAlbumWorld(rows: wAlbumRows())
            let c3 = albumTestCatalogueID(3)
            var expected3: DiscoverAlbumSongState
            let his: String
            switch arm {
            case .relationBefore:
                his = world.addHisRow(title: "Track 3", durationMS: 202_000, dateAdded: 1_382_000_000,
                                      cloud: "subscription", relatedTo: c3)
                expected3 = .preexisting
            case .reusedInBFreshDate:
                his = world.addHisRow(title: "Something Else", durationMS: 202_000, dateAdded: 1_382_000_000,
                                      cloud: "subscription")
                world.mapOnEnsure = { [unowned world] id in
                    guard id == c3 else { return nil }
                    if let index = world.tracks.firstIndex(where: { $0.hex == his }) {
                        world.tracks[index].dateAdded = Int(world.clock.now().timeIntervalSince1970)
                    }
                    return his
                }
                expected3 = .preexisting
            case .reusedMatchedWithRelation:
                his = world.addHisRow(title: "Track 3", durationMS: 202_000, dateAdded: 1_382_000_000,
                                      cloud: "matched")
                world.mapOnEnsure = { [unowned world] id in
                    guard id == c3 else { return nil }
                    if let index = world.tracks.firstIndex(where: { $0.hex == his }) {
                        world.tracks[index].relatedTo = c3
                        world.tracks[index].relationVisibleAt = world.clock.now().addingTimeInterval(41)
                    }
                    return his
                }
                expected3 = .preexisting
            case .titleMismatch, .addedOneSecondEarly, .addedThreeSecondsLate, .addedTwoSecondsLate,
                 .unreadableRead, .duplicateRow:
                his = world.addHisRow(title: "Track 3", durationMS: 202_000, dateAdded: 1_382_000_000,
                                      cloud: "matched")
                expected3 = .uncertain
                world.tweakNewRow = { [unowned world] id, row in
                    guard id == c3 else { return }
                    switch arm {
                    case .titleMismatch: row.title = "track 3"
                    case .addedOneSecondEarly: row.dateAdded -= 1
                    case .addedThreeSecondsLate: row.dateAdded += 3
                    case .addedTwoSecondsLate: row.dateAdded += 2
                    case .unreadableRead: world.proofReadFails.insert(row.hex)
                    case .duplicateRow:
                        if let index = world.tracks.firstIndex(where: { $0.hex == his }) {
                            world.tracks[index].relatedTo = c3
                            world.tracks[index].relationVisibleAt = row.relationVisibleAt
                        }
                    default: break
                    }
                }
                if arm == .addedTwoSecondsLate { expected3 = .deleted }
            case .measured:
                his = world.addHisRow(title: "Track 3", durationMS: 202_100, dateAdded: 1_382_468_207,
                                      cloud: "matched")
                world.mapOnEnsure = { id in id == c3 ? his : nil }
                expected3 = .preexisting
            }

            try playAndProve(world)
            world.stop()
            world.advance(Int(DiscoverAlbumTiming.retryInterval) + 2)

            XCTAssertFalse(world.guardScripts.contains { $0.hex == his },
                           "\(arm): a guard script named his original")
            XCTAssertNotNil(world.row(his), "\(arm): his original left his library")
            XCTAssertEqual(world.songStates(), [.deleted, .deleted, expected3, .deleted], "\(arm)")
            if expected3 == .uncertain {
                let third = world.entryHexes()[2]
                XCTAssertNotNil(world.row(third), "\(arm): an unproven row was deleted")
                XCTAssertTrue(world.toastTexts.last?.contains("Track 3") == true, "\(arm): he is told")
            }
        }
    }

    // MARK: (f) L2-shaped

    /// Before he stops, he loves song 2 and puts song 3 in a scratch playlist:
    /// both are kept and named, the other two removed.
    func testALovedSongAndASongInHisPlaylistAreKeptAndTold() throws {
        let world = WAlbumWorld(rows: wAlbumRows())
        try playAndProve(world)
        let hexes = world.entryHexes()
        if let index = world.tracks.firstIndex(where: { $0.hex == hexes[1] }) { world.tracks[index].loved = true }
        world.lists.append(WLibraryList(hex: "00000000000F00D5", name: "Scratch", smart: false, tracks: [hexes[2]]))

        world.stop()

        XCTAssertEqual(world.songStates(), [.deleted, .kept, .kept, .deleted])
        XCTAssertEqual(world.entry()?.songs?[1].keptReason, "loved")
        XCTAssertEqual(world.entry()?.songs?[2].keptReason, "playlist")
        XCTAssertEqual(world.entry()?.songs?[2].keptPlaylist, "Scratch")
        XCTAssertNotNil(world.row(hexes[1]))
        XCTAssertNotNil(world.row(hexes[2]))
        XCTAssertNil(world.row(hexes[0]))
        XCTAssertNil(world.row(hexes[3]))
        let kept = world.entry()?.songs?.filter { $0.state == .kept } ?? []
        XCTAssertEqual(world.toastTexts.last, discoverAlbumKeptText(kept: kept, album: albumTestAlbum, removed: 2))
        XCTAssertEqual(world.toastTexts.last,
                       "Kept 'Track 2' (loved) and 'Track 3' (in 'Scratch') from 'Test Album'; removed the other 2.")
        XCTAssertEqual(world.entry()?.state, .closed)
    }

    // MARK: (g) CH15

    /// A second play of the same album, from song 3, while the first's songs
    /// await the guard: the second container reuses rows 3 and 4 (his now, so
    /// `preexisting` there). When the first play ends, songs 1 and 2 go; 3 and
    /// 4 are `spared` while the second container lives, and go once it is gone.
    func testASecondPlayOfTheSameAlbumSparesTheSharedSongsUntilItsContainerIsGone() throws {
        let world = WAlbumWorld(rows: wAlbumRows())
        try playAndProve(world)
        let first = world.entryHexes()
        XCTAssertEqual(world.songStates(), [.owned, .owned, .owned, .owned])

        try world.play(from: 2)

        XCTAssertEqual(world.entries().count, 2)
        XCTAssertEqual(world.entryHexes(1), [first[2], first[3]], "the second container reuses rows 3 and 4")
        XCTAssertEqual(world.songStates(1), [.preexisting, .preexisting])
        let second = try XCTUnwrap(world.entry(1)?.hex)

        // The first container is no longer current: the watcher ends it.
        world.advance(5)

        XCTAssertEqual(world.entry()?.containerGone, true)
        XCTAssertEqual(world.songStates(), [.deleted, .deleted, .owned, .owned])
        let shared = world.guardScripts.filter { $0.hex == first[2] || $0.hex == first[3] }
        XCTAssertEqual(shared.map(\.hex), [first[2], first[3]])
        XCTAssertTrue(shared.allSatisfy { $0.live == [second] }, "the live container is named in the scan")
        XCTAssertNotNil(world.row(first[2]))
        XCTAssertNotNil(world.row(first[3]))

        // Still playing the second container: spared again at the retry.
        world.advance(Int(DiscoverAlbumTiming.retryInterval) + 1)
        XCTAssertEqual(world.songStates(), [.deleted, .deleted, .owned, .owned])
        XCTAssertNotNil(world.row(first[2]))

        // He stops: the second container goes, then the shared songs.
        world.stop()
        XCTAssertEqual(world.entry(1)?.state, .closed)
        world.advance(Int(DiscoverAlbumTiming.retryInterval) + 1)

        XCTAssertEqual(world.songStates(), [.deleted, .deleted, .deleted, .deleted])
        XCTAssertEqual(world.guardScripts.last(where: { $0.hex == first[3] })?.live, [])
        XCTAssertEqual(Set(world.tracks.map(\.hex)), world.beforeIDs)
        XCTAssertEqual(world.entry()?.state, .closed)
        XCTAssertEqual(world.toastTexts.last, discoverAlbumAllRemovedText(album: albumTestAlbum))
    }

    // MARK: (h) the next launch finishes what the earlier version left

    /// It was closed while the album played, with every song proved; he
    /// stopped the music since. This launch removes the container, then each
    /// song, and nothing of his.
    func testAnAlbumLeftBehindIsFinishedAtTheNextLaunch() throws {
        let world = WAlbumWorld(rows: wAlbumRows())
        try playAndProve(world)
        let ours = world.entryHexes()
        world.player = WPlayer()

        world.relaunch()
        world.advance(5)

        XCTAssertEqual(world.lists.map(\.hex), [], "the container is gone")
        XCTAssertEqual(world.guardScripts.map(\.hex), ours, "each song once, in album order")
        XCTAssertEqual(Set(world.tracks.map(\.hex)), world.beforeIDs, "only his own songs are left")
        XCTAssertEqual(world.entry()?.state, .closed)
        assertHisModesAreBack(world)
        let scripts = world.scripts.count
        world.relaunch()
        XCTAssertEqual(world.scripts.count, scripts, "a finished album is never looked at again")
    }

    /// Closed before the proof: too late to prove, every song stays and he is told.
    func testAnAlbumLeftUnprovedKeepsItsSongsAndTellsHim() throws {
        let world = WAlbumWorld(rows: wAlbumRows())
        try world.play()
        let ours = world.entryHexes()
        world.player = WPlayer()
        world.clock.advance(DiscoverAlbumTiming.proofWindow + 1)

        world.relaunch()

        XCTAssertEqual(world.lists.map(\.hex), [], "the proven container still goes")
        XCTAssertEqual(world.songStates(), [.uncertain, .uncertain, .uncertain, .uncertain])
        XCTAssertEqual(world.guardScripts, [], "no unproved song reaches the guard")
        for hex in ours { XCTAssertNotNil(world.row(hex)) }
        // The launch line and the end line fall in the same launch here, with
        // the same words; the status line shows one text.
        let left = discoverAlbumLeftText(titles: ["Track 1", "Track 2", "Track 3", "Track 4"], album: albumTestAlbum)
        XCTAssertEqual(world.toastTexts, [left, left])
        XCTAssertEqual(world.status.current()?.text, left)
        XCTAssertEqual(world.entry()?.state, .closed)
        world.relaunch()
        XCTAssertEqual(world.toastTexts.count, 2, "never told again")
    }

    // MARK: (i) it was closed before the answer to its send came back

    /// The container is found by its name, its track IDs are read, and every
    /// song is proved and removed.
    func testAnUnansweredSendIsFoundByNameProvedAndFinished() throws {
        let world = WAlbumWorld(rows: wAlbumRows())
        try world.play(reached: .sentOnly)
        let ours = try XCTUnwrap(world.lists.first?.tracks)

        world.relaunch()
        XCTAssertEqual(world.entryHexes(), ours)
        world.advance(60)

        XCTAssertEqual(world.lists.map(\.hex), [], "the container is gone")
        XCTAssertEqual(world.songStates(), [.deleted, .deleted, .deleted, .deleted])
        XCTAssertEqual(Set(world.tracks.map(\.hex)), world.beforeIDs)
        XCTAssertEqual(world.entry()?.state, .closed)
    }

    /// The same, but the container's first track cannot be read: its IDs are
    /// not evidence, so no song is proved and every one stays.
    func testAHalfReadableContainerProvesNothingAndEverySongStays() throws {
        let world = WAlbumWorld(rows: wAlbumRows())
        try world.play(reached: .sentOnly)
        let ours = try XCTUnwrap(world.lists.first?.tracks)
        world.firstTrackUnreadable = true

        world.relaunch()
        XCTAssertNil(world.entry()?.entryIDs)
        world.advance(60)

        XCTAssertEqual(world.guardScripts, [], "no song reached the guard")
        XCTAssertEqual(world.songStates(), [.uncertain, .uncertain, .uncertain, .uncertain])
        for hex in ours { XCTAssertNotNil(world.row(hex)) }
    }

    // MARK: The composition's own seams

    /// The production recovery builds with a temporary path and writes nothing
    /// when there is nothing to finish; its watcher, collector and cleaner run no script and
    /// enqueue nothing while they have nothing to do.
    func testTheProductionRecoveryIsInertWithNothingToFinish() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("music-w-album-\(UUID().uuidString)")
        let stores = NSTemporaryDirectory() + "music-w-routing-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: stores, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: stores) }
        let routing = RoutingCoordinator(store: PlaybackModeStore(path: stores + "/mode.json"), surface: .tui,
                                         dataStore: DataProviderStore(path: stores + "/data.json"),
                                         makeSourceFor: { _ in SourceAppClient(path: "/nonexistent", transport: { _, _ in "" }) },
                                         makeDataClient: { SourceAppClient(path: "/nonexistent", transport: { _, _ in "" }) },
                                         starter: NeverStartsMacSpanDAC())
        var enqueued = 0
        let recovery = makeDiscoverLegacyRecovery(backend: AppleScriptBackend(), routing: routing,
                                                  paths: DiscoverCopyPaths(directory: directory),
                                              status: StatusStore(), enqueue: { _ in enqueued += 1 })

        recovery.run(atLaunch: true)
        recovery.tick()
        XCTAssertFalse(discoverSpandacDataSelected(routing), "MusicTUI's own data")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertEqual(enqueued, 0)
        XCTAssertEqual(ExternalCallTripwire.shared.recorded.count, 0)
    }

    /// One watcher ends both kinds: a copy entry's end goes through the copy
    /// path's end (closed, no song phase), an album entry's through the album
    /// end (container gone, then its songs).
    func testTheOneWatcherDispatchesTheEndByEntryKind() throws {
        let world = WAlbumWorld(rows: wAlbumRows())
        try playAndProve(world)
        let albumTxn = try XCTUnwrap(world.entry()?.txn)

        // A copy entry beside it, whose copy is not in the library.
        let copyTxn = "C0C0C0C0-0000-4000-8000-00000000C0C0"
        try seedDiscoverJournal([DiscoverCopyEntry(
            txn: copyTxn, playlistID: "pl.x", title: "A Playlist", state: .listening,
            hex: "0000000000C0FFEE", copiesRead: 1, watching: true, copySeen: true, toldAtLaunch: false,
            priorShuffle: nil, priorRepeat: nil, createdAt: 5, updatedAt: 5)], at: world.paths)
        world.containerHexes.append("0000000000C0FFEE")
        world.player = WPlayer()

        world.recovery.handleEnd(copyTxn)
        world.runQueue()
        XCTAssertEqual(world.entries().first { $0.txn == copyTxn }?.state, .closed, "the copy end closes a copy")
        XCTAssertEqual(world.guardScripts, [])

        world.recovery.handleEnd(albumTxn)
        world.runQueue()
        let album = try XCTUnwrap(world.entries().first { $0.txn == albumTxn })
        XCTAssertEqual(album.containerGone, true)
        XCTAssertEqual(album.listeningEnded, true)
        XCTAssertEqual(album.songs?.map(\.state), [.deleted, .deleted, .deleted, .deleted])
        XCTAssertEqual(album.state, .closed)
    }
}
