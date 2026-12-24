// tools/music/Tests/MusicTests/ListenIntegrationTests.swift
//
// Option B §2.2/§2.3, where the listening session meets the rest: the routing
// coordinator's gate, the CLI (--listen-on-mac, music output return, the
// transport redirected), the DAC rate executor writing nothing, the poller
// reading Companion's engine, the `o` key and the help. Every path is a temp
// directory; every Companion is the fake; Music.app is behind the tripwire.
import ArgumentParser
import XCTest
@testable import music

final class ListenIntegrationTests: XCTestCase {

    /// A CLI env on a temp store, with the listening record beside it and a
    /// controller over the fake Companion, ordered by the env's real
    /// coordinator (its boundary and its temp output lock).
    private func cli(_ io: CLIBridgeTestIO = CLIBridgeTestIO(), world: FakeListenWorld = FakeListenWorld(),
                     companion: FakeListenCompanion = FakeListenCompanion()) -> CLIBridgeEnv {
        var env = CLIBridgeEnv.test(mode: .musicApp, io: io)
        let store = ListenSessionStore(beside: env.modeStore)
        precondition(isUnderTemporaryDirectory(store.path))
        env.routing.listenStore = store
        env.listen = ListenSessionController(
            store: store, ordering: env.routing,
            engine: { ListenWireClient(path: "/nonexistent/fake-companion.sock", transport: companion.transport) },
            seams: world.seams(writer: "cli 1"), surface: .cli)
        return env
    }

    private let link = "https://music.apple.com/us/song/1823019438"

    // MARK: - The coordinator's gate

    func testWhileARecordHoldsTheCoordinatorRefusesEveryMusicTUIPlayAndTransport() throws {
        let env = cli()
        try env.listen!.start(ids: ["1"], title: "T")
        let refusal = "Listening on this Mac without adding. Run music output return to go back to Kitchen + Office first."
        // Every play and transport, the current-track verbs (Gemini I4) and
        // the AirPlay route (B5).
        for action in MusicTUIAction.allCases where action.heldByListenSession {
            XCTAssertThrowsError(try env.routing.perform(action, musicApp: { XCTFail("\(action) reached MusicTUI") },
                                                         source: { _ in XCTFail("\(action) reached a Companion output") },
                                                         unaffected: { XCTFail("\(action) ran") }), "\(action)") {
                XCTAssertEqual(($0 as? ActionError)?.message, refusal)
            }
            XCTAssertEqual(env.routing.refusal(for: action), refusal)
        }
        // A read is not refused.
        var read = false
        try env.routing.perform(.nowStatus, musicApp: { read = true }, source: { _ in }, unaffected: { read = true })
        XCTAssertTrue(read)
        XCTAssertTrue(MusicTUIAction.loveTrack.heldByListenSession && MusicTUIAction.airplayRoute.heldByListenSession)
        // No output switch while listening, the SAME mode included (B5: both
        // Mac rows are `.musicApp`, and `.alreadyInMode` used to come first).
        for target in [PlaybackMode.networkSource("x"), .musicApp] {
            XCTAssertThrowsError(try env.routing.switchMode(to: target, readiness: { .ready },
                                                            pauseOutgoing: { _ in XCTFail("paused"); return true },
                                                            dropQueue: { _ in XCTFail("dropped") })) {
                XCTAssertEqual(($0 as? ActionError)?.message, listenOutputTabRefusal)
            }
        }
        XCTAssertEqual(listenOutputTabRefusal, "Listening on this Mac \u{2014} press o to go back first.")
        // The CLI gate for verbs that do not dispatch (love, remove, add --to,
        // similar, speaker) says the same.
        XCTAssertEqual(cliListenRefusal(env.routing.listenStore!), refusal)
        // After Return, MusicTUI plays again.
        try env.listen!.returnToSavedOutput()
        var played = false
        try env.routing.perform(.playPause, musicApp: { played = true }, source: { _ in }, unaffected: {})
        XCTAssertTrue(played)
    }

    func testTheTUISurfaceSaysPressO() throws {
        let rig = ListenRig()
        let routing = RoutingCoordinator(store: rig.modes, surface: .tui,
                                         makeSource: { SourceAppClient(path: "/nonexistent/x.sock", transport: { _, _ in "" }) },
                                         outputLock: rig.lock)
        routing.listenStore = rig.store
        try rig.controller().start(ids: ["1"], title: "T")
        XCTAssertEqual(routing.listenRefusal(),
                       "Listening on this Mac without adding. Press o on Now or Output to go back to Kitchen + Office first.")
    }

    /// A CLI Music.app body that waited on the output lock re-checks the
    /// record under it: a session that started meanwhile wins.
    func testTheCLIOutputLockRechecksTheRecord() throws {
        let io = CLIBridgeTestIO()
        let env = cli(io)
        try env.listen!.start(ids: ["1"], title: "T")
        XCTAssertThrowsError(try withCLIOutputLock(expecting: .musicApp, env: env) { XCTFail("the body ran") })
        XCTAssertTrue(io.out.last?.contains("Run music output return") == true, "\(io.out)")
    }

    func testTheListenFenceIsTheCoordinatorsBoundaryAndLock() throws {
        let env = cli()
        // Re-entry from inside a coordinator branch is refused, never a deadlock.
        XCTAssertThrowsError(try env.routing.perform(.nowStatus, musicApp: {
            try env.listen!.start(ids: ["1"], title: "T")
        }, source: { _ in }, unaffected: {}))
        // Another process moved the output selection: the start refuses.
        let other = PlaybackModeStore(path: env.modeStore.lockPath.replacingOccurrences(of: "output.lock", with: "mode.json"))
        XCTAssertTrue(other.set(.source))
        XCTAssertEqual(other.mode(), .source, "DEBUG builds keep the retired Mac source as a test seam")
        XCTAssertThrowsError(try env.listen!.start(ids: ["1"], title: "T")) {
            XCTAssertTrue(($0 as? ActionError)?.message.hasPrefix("Output changed to") == true, "\($0)")
        }
        XCTAssertFalse(env.listen!.refresh().holds, "nothing was started")
    }

    // MARK: - CLI: --listen-on-mac

    func testListenOnMacStartsASessionFromASongLinkOrAResultNumber() throws {
        let io = CLIBridgeTestIO()
        let companion = FakeListenCompanion()
        let env = cli(io, companion: companion)
        let calls = try withTripwire {
            try runPlayListenOnMac(args: [link], playlist: nil, album: nil, song: nil, artist: nil, json: false,
                                   addToLibrary: false, env: env, readSongs: { XCTFail("read the cache"); return [] })
        }.calls
        XCTAssertEqual(calls, [], "nothing reached Music.app or the web")
        XCTAssertEqual(companion.requests.last?["ids"] as? [String], ["1823019438"])
        XCTAssertEqual(io.out.last, "Listening on this Mac without adding: Song 1823019438 · AAC 44.1 observed · "
                       + "Library unchanged. Run music output return to go back to Kitchen + Office.")

        // S1: a second --listen-on-mac while listening refuses; nothing sent.
        let rows = [SongResult(index: 3, title: "Ratio", artist: "A", album: "B", catalogId: "1438633142",
                               origin: .catalog, bridgeID: nil)]
        let sent = companion.requests.count
        XCTAssertThrowsError(try runPlayListenOnMac(args: ["3"], playlist: nil, album: nil, song: nil, artist: nil,
                                                    json: false, addToLibrary: false, env: env, readSongs: { rows }))
        XCTAssertEqual(io.out.last, listenOutputTabRefusal)
        XCTAssertEqual(companion.requests.count, sent)
        // After Return, a result number starts one.
        try env.listen!.returnToSavedOutput()
        try runPlayListenOnMac(args: ["3"], playlist: nil, album: nil, song: nil, artist: nil, json: true,
                               addToLibrary: false, env: env, readSongs: { rows })
        XCTAssertEqual(companion.requests.last?["ids"] as? [String], ["1438633142"])
        XCTAssertTrue(io.out.last?.contains("\"output\" : \"listen_mac\"") == true
                      || io.out.last?.contains("\"output\":\"listen_mac\"") == true, "\(io.out.last ?? "")")
        XCTAssertEqual(env.listen!.current.heldRecord?.title, "Ratio")
    }

    func testListenOnMacRefusesWhatItCannotListenTo() {
        let io = CLIBridgeTestIO()
        let env = cli(io)
        for (args, album, add, expected) in [
            ([link], nil as String?, true, listenOnMacAddsNothing),
            ([], "Kid A", false, listenOnMacUsage),
            (["kid", "a"], nil, false, listenOnMacUsage),
            (["9"], nil, false, "No result 9."),
        ] {
            XCTAssertThrowsError(try runPlayListenOnMac(args: args, playlist: nil, album: album, song: nil, artist: nil,
                                                        json: false, addToLibrary: add, env: env, readSongs: { [] })) {
                XCTAssertEqual($0 as? ExitCode, .failure)
            }
            XCTAssertTrue(io.out.last?.hasPrefix(expected) == true, "\(args): \(io.out.last ?? "")")
        }
        XCTAssertFalse(env.listen!.current.holds)

        // An older Companion.
        let older = FakeListenCompanion()
        older.capabilities = ["slice.status"]
        let io2 = CLIBridgeTestIO()
        XCTAssertThrowsError(try runPlayListenOnMac(args: [link], playlist: nil, album: nil, song: nil, artist: nil,
                                                    json: false, addToLibrary: false, env: cli(io2, companion: older)))
        XCTAssertEqual(io2.out.last, "Update MusicTUI Companion to listen on this Mac.")
    }

    func testTheFlagParsesAndItsHelpSaysWhatItDoes() throws {
        _ = try Play.parse(["1", "--listen-on-mac"])
        let help = Play.helpMessage().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(help.contains("--listen-on-mac"), help)
        XCTAssertTrue(help.contains("without adding"), help)
        XCTAssertFalse(help.contains("Reserved"), help)
        // music output [status|return]
        let root = try Music.parseAsRoot(["output", "return", "--json"])
        XCTAssertTrue(root is OutputReturn)
        XCTAssertTrue(try Music.parseAsRoot(["output"]) is OutputStatus)
    }

    // MARK: - CLI: music output return, status

    func testMusicOutputReturnGoesBackAndSaysSo() throws {
        let io = CLIBridgeTestIO()
        let world = FakeListenWorld()
        let env = cli(io, world: world)
        try runOutputStatus(json: false, env: env)
        XCTAssertEqual(io.out.last, notListeningOnMacLine)

        try env.listen!.start(ids: ["1"], title: "T")
        try runOutputStatus(json: false, env: env)
        XCTAssertTrue(io.out.contains("Run music output return to go back to Kitchen + Office."), "\(io.out)")

        try runOutputReturn(json: false, env: env)
        XCTAssertEqual(io.out.last, "Back to Kitchen + Office. MusicTUI is paused.")
        XCTAssertFalse(world.musicTUIPlaying, "MusicTUI stays paused (D-B4)")
        try runOutputReturn(json: true, env: env)
        XCTAssertTrue(io.out.last?.contains("\"returned\"") == true)
        try runOutputReturn(json: false, env: env)
        XCTAssertEqual(io.out.last, notListeningOnMacLine)
    }

    // MARK: - CLI: the transport goes to the right engine

    func testTheTransportVerbsGoToCompanionWhileListeningAndToMusicTUIOtherwise() throws {
        let io = CLIBridgeTestIO()
        let companion = FakeListenCompanion()
        let env = cli(io, companion: companion)
        let noRunner: (Int, Bool) throws -> Bool = { _, _ in XCTFail("the queue runner was asked"); return false }

        // Not listening: MusicTUI's own bodies.
        var musicApp: [String] = []
        try runPause(env: env, musicApp: { musicApp.append("pause") })
        XCTAssertEqual(musicApp, ["pause"])

        try env.listen!.start(ids: ["1", "2", "3"], title: "T")
        let calls = try withTripwire { () throws -> Void in
            try runPause(env: env, musicApp: { XCTFail("Music.app paused") })
            XCTAssertEqual(companion.listenOps.last, "listen.pause")
            XCTAssertTrue(io.out.contains("Paused: Song 1 \u{2014} Artist"), "\(io.out)")
            try runSkip(json: false, env: env, musicApp: { _ in XCTFail("Music.app skipped") }, runner: noRunner)
            XCTAssertEqual(companion.listenOps.last, "listen.next")
            try runBack(json: false, env: env, musicApp: { _ in XCTFail("Music.app back") }, runner: noRunner)
            XCTAssertEqual(companion.listenOps.last, "listen.previous")
            try runStop(env: env, musicApp: { XCTFail("Music.app stopped") })
            XCTAssertEqual(companion.listenOps.last, "listen.pause", "stop pauses the session; Return ends it")
            try runSeek(position: "1:30", json: false, env: env, musicApp: { _, _ in XCTFail("Music.app seeked") })
            XCTAssertEqual(companion.requests.last?["seconds"] as? Double, 90)
            try runSeek(position: "+30", json: false, env: env, musicApp: { _, _ in XCTFail("Music.app seeked") })
            XCTAssertEqual(companion.requests.last?["seconds"] as? Double, 120)
            try runNow(json: false, env: env, musicApp: { _ in XCTFail("Music.app read") })
            XCTAssertEqual(companion.listenOps.last, "listen.status")
        }.calls
        XCTAssertEqual(calls, [], "nothing reached Music.app")
        XCTAssertTrue(io.out.contains("Listening on this Mac without adding · AAC 44.1 observed · Library unchanged"))

        // A play that is not --listen-on-mac is refused in the CLI's words.
        XCTAssertThrowsError(try runPlay(args: ["Teardrop"], playlist: nil, album: nil, song: nil, artist: nil,
                                         json: false, env: env,
                                         musicAppDeps: PlayMusicAppDeps(readSongs: { XCTFail(); return [] },
                                                                        resolveIndexed: { _, _ in XCTFail() })))
        XCTAssertEqual(io.out.last,
                       "Listening on this Mac without adding. Run music output return to go back to Kitchen + Office first.")
    }

    // MARK: - No rate write in a session

    private final class TripMusic: RateMusicControlling {
        var calls: [String] = []
        func playTrack(persistentID: String) throws { calls.append("play") }
        func pause() throws { calls.append("pause") }
        func resume() throws { calls.append("resume") }
        func seekToStart() throws { calls.append("seek") }
        func readCurrentTrack() -> RateTrackRead? { calls.append("read"); return nil }
        func readPlayerState() -> RatePlayerState? { calls.append("state"); return nil }
    }

    func testTheDACRateExecutorWritesNothingAndStartsNothingWhileListening() throws {
        let rig = ListenRig()
        let fence = RateFence(lock: rig.lock)
        let music = TripMusic()
        let route = MacDACRouteState(initial: true)
        let player = MacRoutePlayer(streamWait: .instant, route: route, outputIsMusicApp: { true }, fence: fence,
                                    owner: "tui",
                                    makeMusic: { _ in music },
                                    resolvePersistentID: { _, _ in "AAAAAAAAAAAAAAAA" },
                                    makeFollow: { _ in fatalError("a rate follow was built during a session") },
                                    post: { _ in })
        player.listenHolds = { rig.store.read().holds }
        // The session's own rate-fence move is the real one here.
        var seams = rig.world.seams(writer: "tui 1")
        seams.takeRateFence = { try fence.beginHoldingLock(.pause, owner: "listen").fence }
        let companion = rig.companion
        let listen = ListenSessionController(store: rig.store, ordering: OutputLockListenOrdering(lock: rig.lock),
                                             engine: { ListenWireClient(path: "/x", transport: companion.transport) },
                                             seams: seams)
        try listen.start(ids: ["1"], title: "T")
        let before = try fence.current()

        XCTAssertEqual(player.play(playlist: "Mixtape", position: 1, command: .play, isCurrent: { true }),
                       .notStarted(listenSessionHoldsRateLine))
        XCTAssertThrowsError(try player.playStation(start: { XCTFail("a station started") }))
        player.noteCommand(.pause)
        player.refreshRateStatus()
        XCTAssertEqual(music.calls, [], "Music was never touched")
        XCTAssertEqual(try fence.current(), before, "no rate fence moved: no rate command at all")

        // Start moved the rate fence itself (M1), so a play reserved before
        // the session can never play after it.
        XCTAssertGreaterThan(before, 0)
    }

    // MARK: - The poller reads Companion's engine

    func testThePollerShowsCompanionsSongAndNeverReadsMusicTUIWhileListening() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        let store = NowPlayingStore()
        let poller = PlaybackPoller(store: store, backend: AppleScriptBackend(executable: "/usr/bin/false"),
                                    appQueue: AppQueueStore())
        poller.listen = listen
        var recoveries = 0
        poller.onListenNeedsRecovery = { recoveries += 1 }
        try listen.start(ids: ["55"], title: "T")
        let calls = withTripwire { poller.tick() }.calls
        XCTAssertEqual(calls, [], "Music.app was not read")
        guard case .active(let np) = store.read().outcome else { return XCTFail("\(store.read().outcome)") }
        XCTAssertEqual(np.track, "Song 55")
        XCTAssertEqual(np.artist, "Artist")
        XCTAssertEqual(np.state, "playing")
        XCTAssertEqual(np.duration, 200)
        XCTAssertEqual(recoveries, 0)

        rig.companion.restart()
        _ = withTripwire { poller.tick() }
        XCTAssertEqual(recoveries, 1, "Companion answered for another session: recover")
    }

    // MARK: - The shell: `o`, the globals, the help

    func testOIsTheReturnKeyOnNowAndOutputOnly() {
        for scene in [SceneID.nowPlaying, .speakers] {
            XCTAssertTrue(listenReturnKeyApplies(.char("o"), scene: scene, capturing: false))
            XCTAssertFalse(listenReturnKeyApplies(.char("o"), scene: scene, capturing: true), "typing in a box")
            XCTAssertFalse(listenReturnKeyApplies(.char("O"), scene: scene, capturing: false))
        }
        for scene in [SceneID.discover, .library, .playlists, .radio, .search, .queue] {
            XCTAssertFalse(listenReturnKeyApplies(.char("o"), scene: scene, capturing: false), "\(scene)")
        }
        // `o` is not a global, so nothing else answers it.
        XCTAssertNil(resolveGlobalKey(.char("o")))
    }

    func testTheGlobalTransportGoesToTheListenEngine() throws {
        XCTAssertEqual(listenGlobalOp(.playPause), .toggle)
        XCTAssertEqual(listenGlobalOp(.next), .next)
        XCTAssertEqual(listenGlobalOp(.prev), .previous)
        for other in [GlobalAction.volumeUp, .volumeDown, .shuffle, .cycleTheme, .help, .quit, .switchScene(2)] {
            XCTAssertNil(listenGlobalOp(other))
        }
        XCTAssertTrue(ActionRunner.supersedingLabels.isSuperset(of: [listenGlobalLabel(.toggle),
                                                                     listenGlobalLabel(.next),
                                                                     listenGlobalLabel(.previous)]))
        let rig = ListenRig()
        let listen = rig.controller()
        try listen.start(ids: ["1", "2"], title: "T")
        try performListenGlobal(.toggle, listen: listen)
        try performListenGlobal(.next, listen: listen)
        try performListenGlobal(.previous, listen: listen)
        XCTAssertEqual(rig.companion.listenOps,
                       ["listen.start", "listen.status", "listen.pause", "listen.next", "listen.previous"])
    }

    func testTheHelpNamesTheReturnKeyOnNowAndOutput() {
        func keys(_ scene: SceneID) -> [String] {
            helpSections(for: scene, mode: .musicApp).first?.entries.map(\.key) ?? []
        }
        XCTAssertTrue(keys(.nowPlaying).contains("o"))
        XCTAssertTrue(keys(.speakers).contains("o"))
        XCTAssertFalse(keys(.discover).contains("o"))
        XCTAssertFalse(keys(.library).contains("o"))
    }

    func testTheRecoverySchedulerKeepsOneRecoveryWaiting() {
        let scheduler = ListenRecoveryScheduler()
        var queued: [() -> Void] = []
        var ran = 0
        for _ in 0..<5 { scheduler.schedule(enqueue: { queued.append($0) }, recover: { ran += 1 }) }
        XCTAssertEqual(queued.count, 1)
        queued.first?()
        XCTAssertEqual(ran, 1)
        XCTAssertFalse(scheduler.isPending)
        XCTAssertNil(listenRecoveryLine(.resumed(ListenRig().world.route.dummyRecord)))
        XCTAssertEqual(listenRecoveryLine(.unreachable("x")), "x")
    }

    // MARK: - Now and Output draw the active line

    private func nowScreen(listen: ListenSessionController?, width: Int) -> [String] {
        let status = StatusStore()
        let rig = SceneDataRig(output: .musicApp, accepted: false)
        let scene = NowPlayingScene(backend: AppleScriptBackend(executable: "/usr/bin/true"), appQueue: AppQueueStore(),
                                    status: status, actions: ActionRunner(status: status), routing: rig.coordinator())
        scene.listenSession = listen
        var np = NowPlayingState()
        np.track = "Song 1"; np.artist = "Artist"; np.album = "Kid A"
        np.state = "playing"; np.duration = 200; np.position = 10
        let snap = NowPlayingSnapshot(outcome: .active(np), history: [], surrounding: [])
        _ = scene.tick(snapshot: snap)
        return screenText(scene.render(frame: shellLayout(width: width, height: 40), snapshot: snap),
                          width: width, height: 40)
    }

    func testNowDrawsTheActiveLineUnderTheAlbumWithinTheWidth() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        XCTAssertFalse(nowScreen(listen: listen, width: 120).joined().contains("Listening on this Mac"))
        try listen.start(ids: ["1"], title: "Kid A")
        for width in [60, 80, 120, 200] {
            let rows = nowScreen(listen: listen, width: width)
            guard let i = rows.firstIndex(where: { $0.contains("Kid A") }) else { return XCTFail("no album at \(width)") }
            let line = rows[i + 1]
            XCTAssertTrue(line.contains("Listening on this Mac"), "width \(width): \(line)")
            XCTAssertTrue(line.contains("[o] Back"), "width \(width): \(line)")
            XCTAssertTrue(rows.allSatisfy { $0.count <= width }, "width \(width)")
        }
        try listen.returnToSavedOutput()
        XCTAssertFalse(nowScreen(listen: listen, width: 120).joined().contains("Listening on this Mac"))
    }

    func testOutputDrawsTheActiveLineUnderPlayingThrough() throws {
        let dir = NSTemporaryDirectory() + "listen-output-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        let rig = ListenRig()
        let listen = rig.controller()
        try listen.start(ids: ["1"], title: "Kid A")
        for width in [80, 110] {
            let s = makeOutputTabScene(dir: dir, mode: .musicApp, spandac: FakeSpanDACOutputs(), speakers: [])
            settleOutputTab(s, speakers: 0)
            s.listenSession = listen
            _ = s.tick(snapshot: outputTabSnapshot())
            let rows = screenText(s.render(frame: shellLayout(width: width, height: 30), snapshot: outputTabSnapshot()),
                                  width: width, height: 30)
            let i = try XCTUnwrap(rows.firstIndex { $0.contains("Playing through") })
            XCTAssertTrue(rows[i + 2].contains("Listening on this Mac") && rows[i + 2].contains("[o] Back"),
                          "width \(width): \(rows[i + 2])")
            XCTAssertTrue(rows.allSatisfy { $0.count <= width })
        }
    }

    // MARK: - The planner

    func testThePlannerOffersListeningOnlyToThePaidCompanionAndNeverForTheCatalogueDJ() {
        func plan(_ surface: PlaybackSurface, _ kind: PlaybackItemKind = .album, _ companion: CompanionState)
            -> PlaybackPlan {
            PlaybackPlanner.plan(PlaybackPlanInput(surface: surface, kind: kind,
                                                   membership: LibraryMembershipSummary(ids: [], statuses: [:]),
                                                   output: .musicAppAirPlay, companion: companion,
                                                   listenOnMacRequested: true))
        }
        XCTAssertEqual(plan(.discoverRail, .album, .paid), .listenOnMac)
        XCTAssertEqual(plan(.searchRow, .song, .trial), .listenOnMac)
        XCTAssertEqual(plan(.cliSongLink, .song, .free), .unavailable(listenNeedsPaidCompanion))
        XCTAssertEqual(plan(.discoverRail, .album, .outdated), .unavailable(updateCompanionToListenOnMac))
        XCTAssertEqual(plan(.discoverRail, .album, .absent), .unavailable(listenNeedsCompanion))
        XCTAssertEqual(plan(.djCatalogue, .song, .paid), .unavailable(catalogueDJOnIPhoneIPadOnly), "D-B3")
        XCTAssertEqual(plan(.discoverRail, .station, .paid), .unavailable(listenOnMacPlaysSongs))
    }
}

private extension ListenSavedRoute {
    var dummyRecord: ListenSessionRecord {
        ListenSessionRecord(fence: 1, phase: .active, sessionID: "s", instanceID: "i", queueToken: "q", savedRoute: self,
                            title: "T", ids: ["1"], resumePhase: nil, writer: "t", updatedAt: Date())
    }
}
