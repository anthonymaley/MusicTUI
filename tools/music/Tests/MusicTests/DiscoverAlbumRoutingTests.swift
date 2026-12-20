// tools/music/Tests/MusicTests/DiscoverAlbumRoutingTests.swift
//
// Which Discover play takes which path, after Option B (2026-12-20, B4). With
// SpanDAC data on the MusicTUI output, Enter on a song in a Discover album, `p`
// on an album rail row, the album's LAST row, and a `pl.` playlist all play by
// library identity on the app queue: the songs not in the library are added
// (with his yes) and verified, and NOTHING reaches the legacy album clean-up
// transaction or the playlist copy path (kept only for old journal entries;
// Phase 3 retires them). MusicTUI's own data refuses with N3's sentence; a
// SpanDAC output queues on its own player.
//
// Every test drives the real scene and a real `RoutingCoordinator` over
// temporary stores, and the production lifecycle factory over the album
// world's composed runtime (`WAlbumWorld`, DiscoverAlbumEndToEndTests.swift):
// the player, SpanDAC and every script are fakes, and the external-call
// tripwire is armed throughout. Built and tested with fakes only.
import XCTest
@testable import music

final class DiscoverAlbumRoutingTests: XCTestCase {

    private let idle = NowPlayingSnapshot(outcome: .stopped, history: [], surrounding: [])
    private let albumID = "1440000001"
    private let albumName = "Some Album"

    override func setUp() {
        super.setUp()
        ExternalCallTripwire.shared.arm()
    }

    override func tearDown() {
        let escaped = ExternalCallTripwire.shared.disarm()
        XCTAssertEqual(escaped.count, 0, "a call escaped the fakes: \(escaped)")
        super.tearDown()
    }

    // MARK: - Fixtures

    /// The five rows SpanDAC serves for any container here, with lengths.
    private var rows: [DiscoverItem] {
        (1...5).map {
            DiscoverItem(id: "90\($0)", name: "Song \($0)", subtitle: "Artist", url: nil, artworkURL: nil,
                         detail: .song, length: .milliseconds(200_000 + ($0 - 1) * 1_000))
        }
    }

    private static let tracksReply: String = {
        let items = (1...5).map {
            #"{"id":"90\#($0)","kind":"song","name":"Song \#($0)","subtitle":"Artist","duration_ms":\#(200_000 + ($0 - 1) * 1_000)}"#
        }
        return #"{"ok":true,"op":"slice.containerTracks","items":[\#(items.joined(separator: ","))]}"#
    }()

    private static func rail(_ items: String) -> String {
        #"{"ok":true,"op":"slice.recommendations","rails":[{"title":"Made For You","items":[\#(items)]}]}"#
    }
    private static let albumRail = rail(#"{"id":"1440000001","kind":"album","name":"Some Album","subtitle":"Artist"}"#)
    private static let playlistRail = rail(#"{"id":"pl.u-abc","kind":"playlist","name":"Boom Bap","subtitle":"Apple Music Hip-Hop"}"#)

    private var albumRow: DiscoverItem {
        DiscoverItem(id: albumID, name: albumName, subtitle: "Artist", url: nil, artworkURL: nil,
                     detail: .album(trackCount: nil, year: nil, genre: nil))
    }

    private struct Fixture {
        let rig: SceneDataRig
        let scene: DiscoverScene
        let routing: RoutingCoordinator
        let actions: ActionRunner
        let world: WAlbumWorld
        let mac: FakeSpanDACMac
        let lib: FakeAppleLibrary
        let queue: DiscoverQueueRecorder
        var status: StatusStore { world.status }
        var lifecycle: DiscoverLifecycleCoordinator { world.lifecycle }
    }

    private func fixture(output: PlaybackMode = .musicApp, accepted: Bool = true, rail: String = albumRail,
                         api: RESTAPIBackend? = nil) -> Fixture {
        let rig = SceneDataRig(output: output, accepted: accepted)
        rig.replies["slice.recommendations"] = rail
        rig.replies["slice.containerTracks"] = Self.tracksReply
        let routing = rig.coordinator()
        let world = WAlbumWorld(rows: rows, spandacDataSelected: {
            if case .consistent(.spandacMac, _) = routing.selection { return true }
            return false
        })
        let actions = ActionRunner(status: world.status)
        let scene = DiscoverScene(feed: nil, status: world.status, actions: actions, api: api,
                                  lifecycle: world.lifecycle, routing: routing, opener: SceneRecordingOpener())
        scene.libraryAddConsent = pressesA
        // The OLD paths' SpanDAC: the single-song add and SpanDAC's container
        // play would reach this, never the album world.
        let lib = FakeAppleLibrary()
        for row in rows { lib.catalogue[row.id] = (row.name, "Artist", albumName) }
        let mac = FakeSpanDACMac(library: lib)
        scene.cataloguePlayer = SpanDACCataloguePlayer(seams: lib.seams)
        scene.libraryOps = mac.client
        let queue = wireOptionB(scene)
        return Fixture(rig: rig, scene: scene, routing: routing, actions: actions, world: world, mac: mac, lib: lib,
                       queue: queue)
    }

    private func loadRails(_ f: Fixture) {
        let deadline = Date().addingTimeInterval(5)
        while f.scene.rails.isEmpty && f.scene.loadFailure == nil && Date() < deadline {
            _ = f.scene.tick(snapshot: idle)
            usleep(2_000)
        }
        XCTAssertFalse(f.scene.rails.isEmpty, "the rails never loaded")
    }

    /// Enter on the first rail row, then wait for its track list.
    private func drillIn(_ f: Fixture) {
        loadRails(f)
        _ = f.scene.handle(.enter)
        let deadline = Date().addingTimeInterval(5)
        while f.scene.trackRows.isEmpty && Date() < deadline {
            _ = f.scene.tick(snapshot: idle)
            usleep(2_000)
        }
        XCTAssertEqual(f.scene.trackRows, rows, "the drill-in did not show the five rows")
    }

    /// Enter on row `selected` of the drilled-in track list, run to the end.
    private func enter(_ f: Fixture, row selected: Int) {
        _ = f.scene.handle(.home)
        for _ in 0..<selected { _ = f.scene.handle(.down) }
        _ = f.scene.handle(.enter)
        drain(f.actions)
    }

    private func drain(_ actions: ActionRunner) {
        let done = DispatchSemaphore(value: 0)
        actions.enqueueQuiet { done.signal() }
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success, "ActionRunner never drained")
    }

    /// Nothing reached SpanDAC's container play or a SpanDAC output.
    private func assertNoContainer(_ f: Fixture, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(f.mac.ops("slice.libraryEnsurePlaylist").count, 0, "SpanDAC's container play ran",
                       file: file, line: line)
        XCTAssertEqual(f.rig.sent("slice.queue").count, 0, file: file, line: line)
        XCTAssertEqual(f.rig.outputBuilt, [], file: file, line: line)
        XCTAssertEqual(f.lib.allSeeded, [], "a temporary playlist was built", file: file, line: line)
    }

    /// The legacy album path was not taken: no relations read through it, no
    /// ensure, no journal, no copy-play slot.
    private func assertAlbumPathUntouched(_ f: Fixture, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(f.world.relations.calls, [], file: file, line: line)
        XCTAssertEqual(f.world.library.calls, [], file: file, line: line)
        XCTAssertEqual(f.world.albumRequests, [], file: file, line: line)
        XCTAssertEqual(f.world.ops.calls, [], "the playlist copy path ran", file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.world.directory.path),
                       "the journal was written", file: file, line: line)
        XCTAssertFalse(f.lifecycle.copyPlaySlotIsHeld, file: file, line: line)
    }

    /// Exactly `slice` was added (one batch), verified, and queued by identity
    /// in its order, under the container's name.
    private func assertQueuedByIdentity(_ f: Fixture, slice: [DiscoverItem], label: String,
                                        file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(f.mac.ops("slice.libraryAdd").map { $0["ids"] as? [String] ?? [] }, [slice.map(\.id)],
                       "one add of exactly the slice", file: file, line: line)
        let pids = slice.compactMap { f.lib.owned[$0.id] }
        XCTAssertEqual(pids.count, slice.count, file: file, line: line)
        XCTAssertEqual(f.queue.hexes, [pids], "queued by identity, in order", file: file, line: line)
        XCTAssertEqual(f.queue.labels, [label], file: file, line: line)
        XCTAssertEqual(f.queue.plays.first?.songs.map(\.title), slice.map(\.name), file: file, line: line)
        XCTAssertEqual(f.status.current()?.text, "Playing \(label)", file: file, line: line)
    }

    // MARK: - Design test 3, after Option B

    /// The album's LAST row is a one-row slice: it plays that song by identity
    /// as the album's, never through the legacy album transaction.
    func testTheLastRowOfAnAlbumPlaysByIdentityNeverTheLegacyAlbumPath() {
        let f = fixture()
        drillIn(f)

        enter(f, row: 4)

        assertQueuedByIdentity(f, slice: [rows[4]], label: albumName)
        assertAlbumPathUntouched(f)
        assertNoContainer(f)
        XCTAssertEqual(f.lib.launches, 0)
        XCTAssertEqual(ExternalCallTripwire.shared.recorded.count, 0)
    }

    /// Enter on the first and a middle row: that row to the album's end.
    func testEnterOnAnAlbumSongAddsAndQueuesFromThatRow() {
        for selected in [0, 2] {
            let f = fixture()
            drillIn(f)

            enter(f, row: selected)

            assertQueuedByIdentity(f, slice: Array(rows[selected...]), label: albumName)
            assertAlbumPathUntouched(f)
            assertNoContainer(f)
        }
    }

    /// R1 sweep: Enter on an album song with no one to say yes: nothing is
    /// added, nothing plays, and the line says what would have been added.
    /// D3 (Anthony, 2026-12-20, replacing review I5's decision): Enter on a
    /// row (play from here) AND `p` on the whole album both turn Music's
    /// shuffle off before the play, once, so the album is never scrambled by
    /// Music's shuffle. Both queue in container order.
    func testPlayFromHereAndPlayAllBothTurnShuffleOff() {
        for fromHere in [true, false] {
            let f = fixture()
            let scripts = ScriptLog()
            var seams = f.lib.seams
            let inner = seams.run
            seams.run = { scripts.add($0); return inner($0) }
            f.scene.cataloguePlayer = SpanDACCataloguePlayer(seams: seams)
            var offBeforePlay: Bool?
            if let queued = f.scene.queuePlayer {
                f.scene.queuePlayer = { label, songs in
                    offBeforePlay = scripts.all.contains(discoverShuffleOffScript)
                    return queued(label, songs)
                }
            }
            if fromHere {
                drillIn(f)
                enter(f, row: 1)
            } else {
                loadRails(f)
                f.scene.playAllFromRail(f.scene.rails[0].items[0])
                drain(f.actions)
            }
            let slice = fromHere ? Array(rows[1...]) : rows
            XCTAssertEqual(f.queue.hexes, [slice.compactMap { f.lib.owned[$0.id] }], "in container order")
            XCTAssertEqual(scripts.all.filter { $0 == discoverShuffleOffScript }.count, 1,
                           fromHere ? "play from here kept Music's shuffle" : "play all kept Music's shuffle")
            XCTAssertEqual(offBeforePlay, true, "shuffle went off after the play started, or never")
        }
    }

    func testR1WithoutConsentAnAlbumSongAddsNothing() {
        let f = fixture()
        f.scene.libraryAddConsent = nil
        drillIn(f)

        enter(f, row: 0)

        XCTAssertEqual(f.mac.ops("slice.libraryAdd").count, 0, "added without consent")
        XCTAssertEqual(f.queue.plays.count, 0)
        assertAlbumPathUntouched(f)
        assertNoContainer(f)
        XCTAssertTrue(f.status.current()?.text.contains("isn't in your library") == true,
                      f.status.current()?.text ?? "no line")
    }

    /// `p` on an album rail row: every row, from the top.
    func testPOnAnAlbumRailRowQueuesTheWholeAlbum() {
        let f = fixture()
        loadRails(f)

        f.scene.playAllFromRail(f.scene.rails[0].items[0])
        drain(f.actions)

        XCTAssertEqual(f.rig.sent("slice.containerTracks").count, 1, "the tracks were read")
        assertQueuedByIdentity(f, slice: rows, label: albumName)
        assertAlbumPathUntouched(f)
        assertNoContainer(f)
    }

    /// MusicTUI's own data: N3's sentence, before any album op or playlist.
    func testAnAlbumOnWebDataRefusesWithTheWebDataSentence() {
        let f = fixture(accepted: false, api: RESTAPIBackend(developerToken: "d", userToken: "u", storefront: "us"))

        f.scene.playCatalogSlice(catalogIDs: ["903", "904", "905"], containerTitle: albumName, trackName: "Song 3",
                                 copy: discoverAlbumRequest(container: albumRow, rows: rows, selected: 2),
                                 albumTitle: DiscoverScene.catalogueAlbumTitle(albumRow))
        drain(f.actions)

        XCTAssertEqual(f.status.current()?.text, DiscoverScene.webDataPlayRefused(albumName))
        assertAlbumPathUntouched(f)
        XCTAssertEqual(f.rig.sent.count, 0, "no SpanDAC was asked anything")
    }

    /// A SpanDAC output: the album's slice reaches `playCatalogue` on the
    /// output, unchanged, and nothing of the album path runs.
    func testAnAlbumOnASpanDACOutputStillQueuesOnTheOutput() {
        let f = fixture(output: .networkSource(SceneDataRig.ipad))
        drillIn(f)

        enter(f, row: 2)

        XCTAssertEqual(f.rig.sent("slice.queue").map(\.tag), ["output:\(SceneDataRig.ipad)"])
        XCTAssertEqual(f.rig.sent("slice.queue").first?.body["ids"] as? [String], ["903", "904", "905"])
        assertAlbumPathUntouched(f)
        XCTAssertEqual(f.mac.allOps, [])
    }

    /// A `pl.` playlist no longer takes the copy path (Apple's library copy of
    /// the playlist): its songs are added and queued like an album's.
    func testACataloguePlaylistNoLongerTakesTheCopyPath() {
        let f = fixture(rail: Self.playlistRail)
        drillIn(f)

        enter(f, row: 1)

        assertQueuedByIdentity(f, slice: Array(rows[1...]), label: "Boom Bap")
        assertAlbumPathUntouched(f)
        assertNoContainer(f)
        XCTAssertFalse(f.world.entries().contains { _ in true }, "a journal entry was written")
    }

    /// A Companion without the library ops: the update sentence, nothing
    /// added, no legacy path, no container.
    func testACompanionWithoutTheLibraryOpsRefusesAndFallsBackToNothing() {
        let f = fixture()
        f.mac.offersOps = false
        drillIn(f)

        enter(f, row: 1)

        XCTAssertEqual(f.status.current()?.text, updateSpanDACToPlayOnMusicTUI)
        XCTAssertEqual(f.mac.ops("slice.libraryAdd").count, 0)
        XCTAssertEqual(f.queue.plays.count, 0)
        assertAlbumPathUntouched(f)
        assertNoContainer(f)
    }
}

/// The scripts a test's runner was handed, in order.
final class ScriptLog {
    private let lock = NSLock()
    private var scripts: [String] = []
    func add(_ s: String) { lock.lock(); scripts.append(s); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return scripts }
}
