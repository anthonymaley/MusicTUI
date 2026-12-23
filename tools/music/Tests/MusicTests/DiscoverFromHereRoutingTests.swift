// tools/music/Tests/MusicTests/DiscoverFromHereRoutingTests.swift
//
// Which Discover play takes which path, and that the slow part runs in two
// phases outside the routing boundary (score step C6, ruling D4; Option B,
// 2026-12-20, B4).
//
// A `pl.` playlist, an album and
// a rail song with SpanDAC data on the MusicTUI output are added (with his
// yes), verified, and queued by identity on the app queue. The add and the
// wait run after the boundary, and the play goes back into it under the
// reservation. MusicTUI's own data and a SpanDAC output keep the path they
// ship with. Every test drives the real scene and a real `RoutingCoordinator`
// over temporary stores; the player, the SpanDAC ops and the scripts are
// fakes, and the external-call tripwire is armed throughout.
import XCTest
@testable import music

final class DiscoverFromHereRoutingTests: XCTestCase {

    private let idle = NowPlayingSnapshot(outcome: .stopped, history: [], surrounding: [])
    private let playlistID = "pl.u-abc"
    private let title = "Boom Bap"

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
    private static let playlistRail = rail(#"{"id":"pl.u-abc","kind":"playlist","name":"Boom Bap","subtitle":"Apple Music Hip-Hop"}"#)
    private static let albumRail = rail(#"{"id":"1440000001","kind":"album","name":"Some Album","subtitle":"Artist"}"#)
    private static let songRail = rail(#"{"id":"777","kind":"song","name":"Rail Song","subtitle":"Rail Artist"}"#)

    private var playlistRow: DiscoverItem {
        DiscoverItem(id: playlistID, name: title, subtitle: nil, url: nil, artworkURL: nil,
                     detail: .playlist(description: nil))
    }

    private struct Fixture {
        let rig: SceneDataRig
        let scene: DiscoverScene
        let routing: RoutingCoordinator
        let status: StatusStore
        let actions: ActionRunner
        let lib: FakeAppleLibrary
        let mac: FakeSpanDACMac
        let queue: DiscoverQueueRecorder
    }

    private func fixture(output: PlaybackMode = .musicApp, accepted: Bool = true, rail: String = playlistRail,
                         api: RESTAPIBackend? = nil) -> Fixture {
        let rig = SceneDataRig(output: output, accepted: accepted)
        rig.replies["slice.recommendations"] = rail
        rig.replies["slice.containerTracks"] = Self.tracksReply
        let routing = rig.coordinator()
        let status = StatusStore()
        let actions = ActionRunner(status: status)
        let scene = DiscoverScene(feed: nil, status: status, actions: actions, api: api,
                                  routing: routing, opener: SceneRecordingOpener())
        scene.libraryAddConsent = pressesA
        let lib = FakeAppleLibrary()
        for row in rows { lib.catalogue[row.id] = (row.name, "Artist", title) }
        lib.catalogue["777"] = ("Rail Song", "Rail Artist", "Some Album")
        let mac = FakeSpanDACMac(library: lib)
        scene.cataloguePlayer = SpanDACCataloguePlayer(seams: lib.seams)
        scene.libraryOps = mac.client
        let queue = wireOptionB(scene)
        return Fixture(rig: rig, scene: scene, routing: routing, status: status, actions: actions, lib: lib, mac: mac, queue: queue)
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

    /// Runs `body` on another thread; false when it had not returned in 2 s.
    private func elsewhere(_ body: @escaping () -> Void) -> Bool {
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread { body(); done.signal() }
        return done.wait(timeout: .now() + 2) == .success
    }

    // MARK: - Item 6, after Option B: which play takes which path

    /// The songs of `expected` were added in one batch and queued by identity,
    /// in order, under `label`; no container was made.
    private func assertQueuedByIdentity(_ f: Fixture, _ expected: [String], label: String,
                                        file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(f.mac.ops("slice.libraryAdd").map { $0["ids"] as? [String] ?? [] }, [expected],
                       file: file, line: line)
        XCTAssertEqual(f.queue.hexes, [expected.compactMap { f.lib.owned[$0] }], file: file, line: line)
        XCTAssertEqual(f.queue.labels, [label], file: file, line: line)
        XCTAssertEqual(f.status.current()?.text, "Playing \(label)", file: file, line: line)
        XCTAssertEqual(f.mac.ops("slice.libraryEnsurePlaylist").count, 0, file: file, line: line)
        XCTAssertEqual(f.lib.allSeeded, [], "a temporary playlist was built", file: file, line: line)
        XCTAssertEqual(f.rig.sent("slice.queue").count, 0, file: file, line: line)
        XCTAssertEqual(f.rig.outputBuilt, [], file: file, line: line)
    }

    /// SpanDAC data, the MusicTUI output, a playlist: from the first, a middle
    /// and the LAST row, the slice from that row is added and queued by
    /// identity.
    func testEnterOnAPlaylistRowQueuesTheSliceByIdentity() {
        for selected in [0, 2, 4] {
            let f = fixture()
            drillIn(f)

            enter(f, row: selected)

            assertQueuedByIdentity(f, rows[selected...].map(\.id), label: title)
            XCTAssertEqual(ExternalCallTripwire.shared.recorded.count, 0, "row \(selected)")
        }
    }

    /// R1 sweep: Enter on a playlist row with no consent: no copy, no add,
    /// nothing plays, and the line says what would be added.
    func testR1WithoutConsentAPlaylistRowMakesNoCopy() {
        let f = fixture()
        f.scene.libraryAddConsent = nil
        drillIn(f)

        enter(f, row: 2)

        XCTAssertEqual(f.mac.ops("slice.libraryAdd").count, 0, "added without consent")
        XCTAssertEqual(f.queue.plays.count, 0)
        XCTAssertTrue(f.status.current()?.text.contains("isn't in your library") == true,
                      f.status.current()?.text ?? "no line")
    }

    /// `p` on a playlist rail row: every row, from the top.
    func testPOnAPlaylistRailRowQueuesEveryRow() {
        let f = fixture()
        loadRails(f)

        f.scene.playAllFromRail(playlistRow)
        drain(f.actions)

        assertQueuedByIdentity(f, rows.map(\.id), label: title)
    }

    /// An album: from the first row, a middle one and the last.
    func testAnAlbumPlaysByIdentity() {
        for selected in [0, 2, 4] {
            let f = fixture(rail: Self.albumRail)
            drillIn(f)

            enter(f, row: selected)

            assertQueuedByIdentity(f, rows[selected...].map(\.id), label: "Some Album")
        }
    }

    /// The last row of a container is a one-row slice; only a container kind
    /// keeps it off the single-song path. A playlist with no catalogue id and a
    /// lone song have none.
    func testOnlyAnAlbumAndACataloguePlaylistHaveAContainerKind() {
        func playlist(_ id: String) -> DiscoverItem {
            DiscoverItem(id: id, name: "N", subtitle: nil, url: nil, artworkURL: nil, detail: .playlist(description: nil))
        }
        XCTAssertEqual(DiscoverScene.playKind(of: playlist("pl.u-abc")), .playlist)
        XCTAssertNil(DiscoverScene.playKind(of: playlist("p.library")))
        XCTAssertNil(DiscoverScene.playKind(of: rows[0]))
        let album = DiscoverItem(id: "1", name: "N", subtitle: nil, url: nil, artworkURL: nil, detail: .album(trackCount: nil, year: nil, genre: nil))
        XCTAssertEqual(DiscoverScene.playKind(of: album), .album)
    }

    /// A SpanDAC output is not a refused path: an album's slice is queued on
    /// the output as before, and no library op is sent.
    func testAnAlbumOnASpanDACOutputStillQueuesOnTheOutput() {
        let f = fixture(output: .networkSource(SceneDataRig.ipad), rail: Self.albumRail)
        drillIn(f)

        enter(f, row: 2)

        XCTAssertEqual(f.rig.sent("slice.queue").map(\.tag), ["output:\(SceneDataRig.ipad)"])
        XCTAssertEqual(f.rig.sent("slice.queue").first?.body["ids"] as? [String], ["903", "904", "905"])
        XCTAssertNotEqual(f.status.current()?.text, DiscoverScene.albumPlayRefused("Some Album"))
        XCTAssertEqual(f.mac.allOps, [])
    }

    /// A song shown directly on a rail: added, then that one song queued by
    /// identity (no bounded container).
    func testEnterOnARailSongQueuesThatSongByIdentity() {
        let f = fixture(rail: Self.songRail)
        loadRails(f)

        _ = f.scene.handle(.enter)
        drain(f.actions)

        assertQueuedByIdentity(f, ["777"], label: "Rail Song")
        XCTAssertEqual(f.lib.launches, 0, "a cleanup watcher was started")
    }

    /// MusicTUI's own data: refuses (N3) before the copy request or any
    /// web-service container is touched.
    func testAPlaylistUnderMusicTUIsOwnDataRefusesBeforeAnyPlaylistIsMade() {
        let f = fixture(accepted: false,
                        api: RESTAPIBackend(developerToken: "d", userToken: "u", storefront: "us"))

        f.scene.playCatalogSlice(catalogIDs: ["902", "903", "904", "905"], containerTitle: title,
                                 trackName: "Song 2", container: .playlist)
        drain(f.actions)

        XCTAssertEqual(f.status.current()?.text, DiscoverScene.webDataPlayRefused(title))
        XCTAssertEqual(f.rig.sent.count, 0, "no SpanDAC was asked anything")
    }

    /// A SpanDAC output: the slice is queued on the OUTPUT, also from the
    /// last row (a one-row slice that now carries the container's origin).
    func testAPlaylistOnASpanDACOutputQueuesOnTheOutput() {
        for (selected, expected) in [(1, ["902", "903", "904", "905"]), (4, ["905"])] {
            let f = fixture(output: .networkSource(SceneDataRig.ipad))
            drillIn(f)

            enter(f, row: selected)

            XCTAssertEqual(f.rig.sent("slice.queue").map(\.tag), ["output:\(SceneDataRig.ipad)"])
            XCTAssertEqual(f.rig.sent("slice.queue").first?.body["ids"] as? [String], expected)
        }
    }

    // MARK: - Two phases (Option B's add and wait)

    /// (iv) The add is reached only after `perform` has returned: the boundary
    /// is free on this very thread, and the write-ahead record already names
    /// the batch as sending.
    func testTheAddRunsOutsideTheBoundaryAfterTheRecord() throws {
        let f = fixture()
        drillIn(f)
        var boundaryFree: Bool?
        var recordAtAdd: [PendingLibraryAdd]?
        f.mac.onAdd = { _ in
            // Inside a `perform` branch this same-thread call throws the re-entry error.
            boundaryFree = (try? f.routing.choose(.discoverFeed, musicApp: { 0 }, source: { _ in 1 })) != nil
            recordAtAdd = try? f.scene.pendingAdds?.load()
        }

        enter(f, row: 1)

        XCTAssertEqual(boundaryFree, true, "the add ran inside the routing boundary")
        let record = try XCTUnwrap(recordAtAdd?.first)
        XCTAssertEqual(record.batches, [PendingLibraryAddBatch(ids: ["902", "903", "904", "905"], outcome: .sending)])
        XCTAssertEqual(record.authorized, ["902", "903", "904", "905"])
        XCTAssertEqual(f.queue.plays.count, 1)
        XCTAssertEqual(try f.scene.pendingAdds?.load(), [], "a finished add leaves no record")
    }

    /// (i) A competing `choose`, and a transport `perform`, both return while
    /// the add is still in flight: the long wait does not hold the boundary.
    func testACompetingChooseAndATransportActionAreNotBlockedDuringTheAdd() {
        let f = fixture()
        drillIn(f)
        var chose: Bool?
        var transported: Bool?
        var ran = 0
        f.mac.onAdd = { [self] _ in
            chose = elsewhere {
                _ = try? f.routing.choose(.discoverFeed, musicApp: { 0 }, source: { _ in 1 })
            }
            transported = elsewhere {
                try? f.routing.perform(.playPause, musicApp: { ran += 1 }, source: { _ in }, unaffected: {})
            }
        }

        enter(f, row: 1)

        XCTAssertEqual(chose, true, "a `choose` waited on the add")
        XCTAssertEqual(transported, true, "a transport action waited on the add")
        XCTAssertEqual(ran, 1)
        XCTAssertEqual(f.queue.plays.count, 1, "a transport action does not supersede the play")
    }

    /// Nothing of ours played; the songs he agreed to add stay added.
    private func assertNothingPlayedSongsStay(_ f: Fixture, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(f.queue.plays.count, 0, "a play reached the queue", file: file, line: line)
        XCTAssertNotNil(f.lib.owned["903"], "the add did not land", file: file, line: line)
        XCTAssertEqual(f.lib.allSeeded, [], file: file, line: line)
    }

    /// (ii) An output switch commits while the add is in flight: nothing
    /// plays, and he is told why.
    func testAnOutputSwitchBetweenThePhasesPlaysNothing() {
        let f = fixture()
        drillIn(f)
        var switched: Bool?
        f.mac.onAdd = { [self] _ in
            switched = elsewhere {
                _ = try? f.routing.switchMode(to: .source, readiness: { .ready },
                                              pauseOutgoing: { _ in true }, dropQueue: { _ in })
            }
        }

        enter(f, row: 2)

        XCTAssertEqual(switched, true)
        XCTAssertEqual(f.routing.mode, .source, "the switch did not commit")
        assertNothingPlayedSongsStay(f)
        XCTAssertEqual(f.status.current()?.text, sourceChangedNothingPlayed)
        XCTAssertEqual(f.status.current()?.staysUntilStateChange, true)
    }

    /// (ii) The same when he stops using SpanDAC's data instead.
    func testStoppingSpanDACDataBetweenThePhasesPlaysNothing() {
        let f = fixture()
        drillIn(f)
        var stopped: Bool?
        f.mac.onAdd = { [self] _ in
            stopped = elsewhere {
                _ = try? f.routing.stopUsingSpanDACData(pauseOutgoing: { _ in true }, dropQueue: { _ in })
            }
        }

        enter(f, row: 2)

        XCTAssertEqual(stopped, true)
        XCTAssertEqual(f.routing.selection, .consistent(data: .open, output: .musicApp))
        assertNothingPlayedSongsStay(f)
        XCTAssertEqual(f.status.current()?.text, sourceChangedNothingPlayed)
    }

    /// (iii) A station play reaches the player while the add is in flight:
    /// the later play wins. Nothing of ours plays, and no error is posted.
    func testALaterPlayBetweenThePhasesSupersedesSilently() {
        let f = fixture()
        drillIn(f)
        var played: Bool?
        var stationRan = 0
        f.mac.onAdd = { [self] _ in
            played = elsewhere {
                try? f.routing.perform(.radioStationPlay, expecting: nil, origin: .spandacCatalogue,
                                       musicApp: { _ in stationRan += 1 }, source: { _ in }, unaffected: {})
            }
        }

        enter(f, row: 2)

        XCTAssertEqual(played, true)
        XCTAssertEqual(stationRan, 1)
        assertNothingPlayedSongsStay(f)
        XCTAssertNotEqual(f.status.current()?.isError, true, "a superseded play says nothing")
        XCTAssertNotEqual(f.status.current()?.text, sourceChangedNothingPlayed)
    }

    /// (v) A stale `expecting` still refuses before anything is read or added.
    func testAStaleStampRefusesWithNothingReadOrAdded() {
        let f = fixture()
        drillIn(f)
        // The data source moves after the rows were read; no tick sees it.
        _ = try? f.routing.stopUsingSpanDACData(pauseOutgoing: { _ in true }, dropQueue: { _ in })
        XCTAssertEqual(try? f.routing.acceptSpanDACData(readiness: { .ready }), .switched(to: .spandacMac))

        _ = f.scene.handle(.enter)
        drain(f.actions)

        XCTAssertEqual(f.status.current()?.text, sourceChangedNothingPlayed)
        XCTAssertEqual(f.mac.allOps, [])
    }

    // MARK: - The shell's two hooks

    func testEnqueueQuietRunsOnTheSameSerialQueueAndPostsNothing() {
        let status = StatusStore()
        let actions = ActionRunner(status: status)
        status.post("lasting", error: true, untilStateChange: true)
        var order: [String] = []
        let gate = DispatchSemaphore(value: 0)
        actions.run("Volume") { gate.wait(); order.append("first") }
        actions.enqueueQuiet { order.append("quiet") }
        gate.signal()
        actions.waitUntilIdle()

        XCTAssertEqual(order, ["first", "quiet"])
        XCTAssertEqual(status.current()?.text, "lasting", "a quiet action is not a state change")
    }

    /// The poller's hook runs first on every tick, whichever output is
    /// selected: here a blocked output, where the tick asks no player.
    func testThePollerCallsItsTickHookWhateverTheOutput() {
        let rig = SceneDataRig(output: .source, accepted: false)
        let routing = rig.coordinator()
        let poller = PlaybackPoller(store: NowPlayingStore(), backend: AppleScriptBackend(),
                                    appQueue: AppQueueStore(), queueStore: QueueStore(path: rig.dir + "/queue.json"),
                                    routing: routing)
        var ticks = 0
        poller.onTick = { ticks += 1 }

        poller.tick()
        poller.tick()

        XCTAssertEqual(ticks, 2)
        XCTAssertEqual(ExternalCallTripwire.shared.recorded.count, 0)
    }
}
