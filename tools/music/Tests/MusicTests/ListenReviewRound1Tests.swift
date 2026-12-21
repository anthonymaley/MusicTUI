// tools/music/Tests/MusicTests/ListenReviewRound1Tests.swift
//
// Phase 2 review round 1 (Codex + Gemini, NEEDS_CHANGES), the MusicTUI side:
// replacement ownership (B2), recovery of in-flight and abandoned
// transitions (B3), the session fence on delayed plays (B6), the Output tab
// and Mac route while listening (B5), fresh-status transport (I4), `music
// now` (Gemini I2), the `.recovering` trap (Gemini I3), the AirPlay restore
// (I1, Gemini B4) and the consent's `minted_at` (A3). Against the fake
// Companion (amendments A1-A3); nothing reaches the real one, Music.app, the
// real output lock or ~/.config/music.
import XCTest
@testable import music

final class ListenReviewRound1Tests: XCTestCase {

    private func assertAction(_ expected: String, file: StaticString = #filePath, line: UInt = #line,
                              _ body: () throws -> Void) {
        do {
            try body()
            XCTFail("expected a refusal: \(expected)", file: file, line: line)
        } catch let error as ActionError {
            XCTAssertTrue(error.message.contains(expected), "\(error.message)", file: file, line: line)
        } catch {
            XCTFail("\(error)", file: file, line: line)
        }
    }

    private func wire(_ rig: ListenRig) -> ListenWireClient {
        ListenWireClient(path: "/x", transport: rig.companion.transport)
    }

    // MARK: - B2: a replacement keeps both identities until reconciled

    func testAReplacementSendsExpectAndAdoptsTheNewQueue() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        guard case .started(let first, _) = try listen.start(ids: ["1"], title: "One") else { return XCTFail() }
        guard case .replaced(let second, _) = try listen.start(ids: ["2", "3"], title: "Two") else { return XCTFail() }
        let start = try XCTUnwrap(rig.companion.requests.last)
        let expect = try XCTUnwrap(start["expect"] as? [String: Any])
        XCTAssertEqual(expect["session_id"] as? String, first.sessionID)
        XCTAssertEqual(expect["queue_token"] as? String, first.queueToken, "names the queue it replaces")
        XCTAssertEqual(second.queueToken, start["queue_token"] as? String)
        XCTAssertNil(second.pending)
        XCTAssertEqual(second.title, "Two")
        XCTAssertEqual(second.phase, .active)
    }

    /// Killed after persisting the pending queue, before Companion got it:
    /// Companion still plays the OLD queue, which is still ours.
    func testACrashBeforeTheReplacementReachedCompanionKeepsTheOldQueue() throws {
        let rig = ListenRig()
        guard case .started(let first, _) = try rig.controller().start(ids: ["1"], title: "One") else { return XCTFail() }
        var crashed = first
        crashed.phase = .starting
        crashed.resumePhase = .active
        crashed.pending = ListenPendingQueue(queueToken: "never-sent", title: "Two", ids: ["2"])
        crashed.fence += 1
        try rig.store.write(crashed)

        guard case .resumed(let record) = try rig.controller("tui 2").recover() else { return XCTFail() }
        XCTAssertEqual(record.queueToken, first.queueToken)
        XCTAssertNil(record.pending, "the replacement that never became current is dropped")
        XCTAssertEqual(record.phase, .active)
        XCTAssertTrue(rig.companion.isPlaying)
        XCTAssertFalse(rig.world.events.contains("restore:Kitchen + Office"), "the fence was never released")
    }

    /// Killed after Companion accepted the replacement: the new queue is
    /// adopted, never mistaken for a takeover.
    func testACrashAfterCompanionAcceptedTheReplacementAdoptsIt() throws {
        let rig = ListenRig()
        guard case .started(let first, _) = try rig.controller().start(ids: ["1"], title: "One") else { return XCTFail() }
        _ = try wire(rig).start(ids: ["2"], startIndex: 0, sessionID: first.sessionID, queueToken: "new-q",
                                expect: (first.sessionID, first.queueToken))
        var crashed = first
        crashed.phase = .starting
        crashed.resumePhase = .active
        crashed.pending = ListenPendingQueue(queueToken: "new-q", title: "Two", ids: ["2"])
        crashed.fence += 1
        try rig.store.write(crashed)

        guard case .resumed(let record) = try rig.controller("tui 2").recover() else { return XCTFail() }
        XCTAssertEqual(record.queueToken, "new-q")
        XCTAssertEqual(record.title, "Two")
        XCTAssertNil(record.pending)
        XCTAssertEqual(record.phase, .active)
        XCTAssertTrue(rig.companion.isPlaying)
    }

    /// Companion restarted just before the replacement: `expect` is not
    /// current, so nothing changed there; the old session is ended (Companion
    /// is silent) and the new one starts afresh.
    func testAReplacementAfterACompanionRestartStartsAfresh() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        guard case .started(let first, _) = try listen.start(ids: ["1"], title: "One") else { return XCTFail() }
        rig.companion.restart()
        guard case .started(let next, _) = try listen.start(ids: ["2"], title: "Two") else { return XCTFail("not afresh") }
        XCTAssertNotEqual(next.sessionID, first.sessionID)
        XCTAssertEqual(next.instanceID, "inst-2")
        XCTAssertEqual(next.phase, .active)
    }

    /// A1: a failure after the old queue was touched carries the current
    /// listen; the client adopts what Companion has (the new identity,
    /// stopped) and keeps the session paused, fence held.
    func testAPlayerFailedReplacementAdoptsWhatCompanionHas() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        try listen.start(ids: ["1"], title: "One")
        rig.companion.startFailsAfterMutation = true
        assertAction("couldn't be played") { try listen.start(ids: ["2"], title: "Two") }
        let record = try XCTUnwrap(rig.record)
        XCTAssertEqual(record.queueToken, rig.companion.queueToken, "the client reads the returned listen")
        XCTAssertEqual(record.phase, .paused)
        XCTAssertNil(record.pending)
        // Return confirms the stop of what Companion has.
        XCTAssertEqual(try listen.returnToSavedOutput(), .returned(to: "Kitchen + Office", route: .verified, note: nil))
    }

    /// A refusal before any mutation (A1) leaves the previous queue current.
    func testARefusedReplacementKeepsThePreviousQueue() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        guard case .started(let first, _) = try listen.start(ids: ["1"], title: "One") else { return XCTFail() }
        rig.companion.faults["listen.start"] = .error(kind: "bad_request", detail: "No such song.")
        assertAction("No such song.") { try listen.start(ids: ["2"], title: "Two") }
        let record = try XCTUnwrap(rig.record)
        XCTAssertEqual(record.queueToken, first.queueToken)
        XCTAssertNil(record.pending)
        XCTAssertEqual(record.phase, .active)
        // And a replacement with no answer keeps BOTH, recovering.
        rig.companion.faults["listen.start"] = .timedOut
        assertAction("not reachable") { try listen.start(ids: ["3"], title: "Three") }
        XCTAssertEqual(rig.record?.phase, .recovering)
        XCTAssertNotNil(rig.record?.pending)
        XCTAssertEqual(rig.record?.queueToken, first.queueToken)
    }

    // MARK: - B3: starting is in flight; matching paused sessions stay

    func testAStartStillStartingIsKeptAndSettledLater() throws {
        let rig = ListenRig()
        rig.companion.startAnswersState = .starting
        let listen = rig.controller()
        assertAction("still starting") { try listen.start(ids: ["1"], title: "T") }
        XCTAssertEqual(rig.record?.phase, .recovering)
        guard case .inFlight = try rig.controller("tui 2").recover() else { return XCTFail("judged abandoned") }
        XCTAssertNotNil(rig.record)
        XCTAssertFalse(rig.world.events.contains("restore:Kitchen + Office"))
        rig.companion.finishStart()
        guard case .resumed(let record) = try rig.controller("tui 2").recover() else { return XCTFail() }
        XCTAssertEqual(record.phase, .active)
    }

    /// The starter died before writing `.active`, and the session was paused
    /// meanwhile (a media key): it is preserved, not cleared.
    func testAMatchingPausedSessionLeftStartingIsPreserved() throws {
        let rig = ListenRig()
        guard case .started(let first, _) = try rig.controller().start(ids: ["1"], title: "T") else { return XCTFail() }
        var crashed = first
        crashed.phase = .starting
        crashed.instanceID = nil
        try rig.store.write(crashed)
        rig.companion.pauseFromOutside()
        guard case .resumed(let record) = try rig.controller("tui 2").recover() else { return XCTFail() }
        XCTAssertEqual(record.phase, .paused)
    }

    /// The poller flags abandoned `.starting` and `.stopping` records; the
    /// recovery waits only briefly for the lock, so a transition another
    /// process still runs (it holds the lock) is left alone.
    func testAbandonedTransitionsAreFlaggedAndARunningOneIsNotJudged() throws {
        let rig = ListenRig()
        guard case .started(var record, _) = try rig.controller().start(ids: ["1"], title: "T") else { return XCTFail() }
        for phase in [ListenPhase.starting, .stopping] {
            record.phase = phase
            try rig.store.write(record)
            XCTAssertEqual(rig.controller("tui 2").poll()?.needsRecovery, true, "\(phase)")
        }
        // Another process holds the lock (its start is running).
        let held = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let other = OutputLock(path: rig.lock.path)
        DispatchQueue.global().async { try? other.withLock { held.signal(); release.wait() } }
        held.wait()
        XCTAssertThrowsError(try rig.controller("tui 2").recover(lockTimeout: 0.05))
        XCTAssertEqual(rig.record?.phase, .stopping, "nothing judged while the lock is held")
        release.signal()
        // Free: the abandoned Return is finished.
        guard case .ended = try rig.controller("tui 2").recover(lockTimeout: 1) else { return XCTFail() }
        XCTAssertNil(rig.record)
    }

    // MARK: - B4: compensating stops

    func testAFailedCompensatingStopKeepsTheFence() throws {
        let rig = ListenRig()
        rig.companion.startAnswersState = .paused
        rig.companion.faults["listen.stop"] = .timedOut
        assertAction("didn't start") { try rig.controller().start(ids: ["1"], title: "T") }
        XCTAssertEqual(rig.record?.phase, .recovering, "not proven silent: held")
        XCTAssertFalse(rig.world.events.contains("restore:Kitchen + Office"))
    }

    // MARK: - A1/A2 as built (private 26f327d)

    /// `stop_unconfirmed`: the player didn't confirm. Return keeps the fence
    /// (after one retry) and may be retried.
    func testStopUnconfirmedKeepsTheFenceAndReturnCanBeRetried() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        try listen.start(ids: ["1"], title: "T")
        rig.companion.faults["listen.stop"] = .errorWithListen(kind: "stop_unconfirmed", detail: "The player didn't stop.")
        // The first stop is unconfirmed, the retry inside Return confirms it.
        XCTAssertEqual(try listen.returnToSavedOutput(), .returned(to: "Kitchen + Office", route: .verified, note: nil))
        XCTAssertEqual(rig.companion.listenOps.suffix(2), ["listen.stop", "listen.stop"])

        // Unconfirmed twice: the fence stays; a later Return completes.
        let again = ListenRig()
        let l2 = again.controller()
        try l2.start(ids: ["1"], title: "T")
        again.companion.faults["listen.stop"] = .errorWithListen(kind: "stop_unconfirmed", detail: "The player didn't stop.")
        let wire = FakeListenCompanionFaultChain(again.companion)
        wire.refaultStopOnce()
        assertAction("The player didn't stop.") { try l2.returnToSavedOutput() }
        XCTAssertNotNil(again.record)
        XCTAssertTrue(again.companion.isPlaying)
        XCTAssertEqual(try l2.returnToSavedOutput(), .returned(to: "Kitchen + Office", route: .verified, note: nil))
    }

    /// `rate_busy`: admitted DAC rate work didn't finish; nothing changed.
    /// A new start ends with nothing held; a replacement keeps the old queue.
    func testRateBusyChangesNothing() throws {
        let rig = ListenRig()
        rig.companion.faults["listen.start"] = .errorWithListen(kind: "rate_busy", detail: "The DAC is still changing rate.")
        assertAction("The DAC is still changing rate.") { try rig.controller().start(ids: ["1"], title: "T") }
        XCTAssertNil(rig.record, "Companion idle (the old, empty session unchanged): nothing held")

        let listen = rig.controller()
        guard case .started(let first, _) = try listen.start(ids: ["1"], title: "One") else { return XCTFail() }
        rig.companion.faults["listen.start"] = .errorWithListen(kind: "rate_busy", detail: "The DAC is still changing rate.")
        assertAction("The DAC is still changing rate.") { try listen.start(ids: ["2"], title: "Two") }
        XCTAssertEqual(rig.record?.queueToken, first.queueToken, "the old queue stands")
        XCTAssertNil(rig.record?.pending)
        XCTAssertEqual(rig.record?.phase, .active)
        XCTAssertTrue(rig.companion.isPlaying)
    }

    /// A status for our old ids while another start is in flight gets
    /// `stale_session` with state `starting`: in flight, never a takeover.
    func testAStartingStaleReplyIsInFlightNotATakeover() throws {
        let rig = ListenRig()
        guard case .started(let first, _) = try rig.controller().start(ids: ["1"], title: "T") else { return XCTFail() }
        rig.companion.beginStartElsewhere(session: first.sessionID, token: "in-flight")
        guard case .inFlight = try rig.controller("tui 2").recover() else { return XCTFail("judged a takeover") }
        XCTAssertNotNil(rig.record)
        XCTAssertFalse(rig.world.events.contains("restore:Kitchen + Office"))
        XCTAssertEqual(rig.controller("tui 2").poll()?.needsRecovery, true)
        // A transport meanwhile says so and changes nothing.
        assertAction("still starting") { try rig.controller("tui 2").transport(.next) }
        XCTAssertNotNil(rig.record)
    }

    /// `player_failed` before the queue was touched (the OLD session
    /// unchanged) versus after (the NEW ids, stopped).
    func testPlayerFailedOldUnchangedVersusNewStopped() throws {
        // Before: a new start, Companion idle: nothing held.
        do {
            let rig = ListenRig()
            rig.companion.faults["listen.start"] = .errorWithListen(kind: "player_failed", detail: "Couldn't resolve.")
            assertAction("Couldn't resolve.") { try rig.controller().start(ids: ["1"], title: "T") }
            XCTAssertNil(rig.record)
        }
        // Before: a replacement: the old queue stands, still playing.
        do {
            let rig = ListenRig()
            let listen = rig.controller()
            guard case .started(let first, _) = try listen.start(ids: ["1"], title: "One") else { return XCTFail() }
            rig.companion.faults["listen.start"] = .errorWithListen(kind: "player_failed", detail: "Couldn't resolve.")
            assertAction("Couldn't resolve.") { try listen.start(ids: ["2"], title: "Two") }
            XCTAssertEqual(rig.record?.queueToken, first.queueToken)
            XCTAssertEqual(rig.record?.phase, .active)
        }
        // After, new ids stopped: a new start is silent, so nothing is held.
        do {
            let rig = ListenRig()
            rig.companion.startFailsAfterMutation = true
            assertAction("couldn't be played") { try rig.controller().start(ids: ["1"], title: "T") }
            XCTAssertNil(rig.record)
        }
        // After, the stop not confirmed (the player still playing): held.
        do {
            let rig = ListenRig()
            rig.companion.startFailsAfterMutation = true
            rig.companion.stateAfterFailedMutation = .playing
            rig.companion.faults["listen.stop"] = .errorWithListen(kind: "stop_unconfirmed", detail: "No.")
            let chain = FakeListenCompanionFaultChain(rig.companion)
            chain.refaultStopOnce()
            assertAction("didn't start") { try rig.controller().start(ids: ["1"], title: "T") }
            XCTAssertEqual(rig.record?.phase, .recovering, "not proven silent: the fence holds")
        }
    }

    // MARK: - B6: delayed plays are bound to the durable session fence

    private func reservingCoordinator(_ rig: ListenRig) -> RoutingCoordinator {
        let data = SceneDataRig(output: .musicApp, accepted: true)
        let routing = data.coordinator()
        routing.listenStore = rig.store
        return routing
    }

    private func reserve(_ c: RoutingCoordinator) throws -> RoutingReservation {
        var taken: RoutingReservation?
        try c.perform(.discoverPlayAll, expecting: c.stamp, origin: .spandacDiscoverContainer,
                      musicApp: { _ in taken = try c.reservationForThisBranch() },
                      source: { _ in XCTFail() }, unaffected: { XCTFail() })
        return try XCTUnwrap(taken)
    }

    func testADelayedPlayAfterAListenStartPlaysNothing() throws {
        let rig = ListenRig()
        let routing = reservingCoordinator(rig)
        let reservation = try reserve(routing)
        try rig.controller("cli 1").start(ids: ["1"], title: "T")   // another process
        XCTAssertEqual(routing.reservationCheck(reservation), .superseded)
        var played = false
        for lock in [false, true] {
            XCTAssertEqual(try routing.whileReserved(reservation, holdingOutputLock: lock) { played = true }, .superseded)
        }
        XCTAssertFalse(played)
    }

    func testADelayedPlayAfterAListenStartAndReturnPlaysNothing() throws {
        let rig = ListenRig()
        let routing = reservingCoordinator(rig)
        let reservation = try reserve(routing)
        let cli = rig.controller("cli 1")
        try cli.start(ids: ["1"], title: "T")
        try cli.returnToSavedOutput()
        XCTAssertFalse(rig.store.read().holds)
        var played = false
        XCTAssertEqual(try routing.whileReserved(reservation, holdingOutputLock: true) { played = true }, .superseded,
                       "the record is free again, but its fence moved")
        XCTAssertFalse(played)
        // A reservation taken now plays.
        let fresh = try reserve(routing)
        XCTAssertEqual(try routing.whileReserved(fresh, holdingOutputLock: true) { played = true }, .holds)
        XCTAssertTrue(played)
    }

    // MARK: - B5: the Output tab changes nothing while listening

    func testTheOutputTabRefusesEveryChangeWhileListening() throws {
        let dir = NSTemporaryDirectory() + "listen-b5-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        let status = StatusStore()
        let s = makeOutputTabScene(dir: dir, mode: .musicApp, spandac: FakeSpanDACOutputs(), speakers: [],
                                   status: status)
        settleOutputTab(s, speakers: 0)
        let rig = ListenRig()
        let listen = rig.controller()
        try listen.start(ids: ["1"], title: "T")
        s.listenSession = listen
        let routeFile = dir + "/mac-route.json"
        for key in [KeyPress.enter, .char(" "), .left, .right, .char("e"), .char("f"), .char("y"), .char("l"), .char("h")] {
            _ = s.handle(key)
            XCTAssertEqual(status.current()?.text, listenOutputTabRefusal, "\(key)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: routeFile), "mac-route.json never written")
        // Moving is fine.
        for key in [KeyPress.up, .down, .escape] { XCTAssertTrue(SpeakersScene.leavesOutputUnchanged(key)) }
        XCTAssertFalse(SpeakersScene.leavesOutputUnchanged(.enter))
    }

    func testTheMacRouteSendsNoRateFollowChangeWhileListening() throws {
        let rig = ListenRig()
        let fence = RateFence(lock: rig.lock)
        let player = MacRoutePlayer(streamWait: .instant, route: MacDACRouteState(initial: true),
                                    outputIsMusicApp: { true }, fence: fence, owner: "tui",
                                    makeMusic: { _ in fatalError("Music touched") },
                                    resolvePersistentID: { _, _ in nil },
                                    makeFollow: { _ in fatalError("rate follow built") }, post: { _ in })
        player.listenHolds = { rig.store.read().holds }
        try rig.controller().start(ids: ["1"], title: "T")
        let before = try fence.current()
        player.routeChanged(on: false)
        player.routeChanged(on: true)
        XCTAssertEqual(try fence.current(), before, "no route command moved the fence")
    }

    // MARK: - I4: transport decides from a fresh status in the same fence

    func testSpaceDecidesFromAFreshStatusNotTheCache() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        try listen.start(ids: ["1"], title: "T")
        _ = try listen.transport(.pause)
        XCTAssertEqual(listen.lastStatus?.state, .paused, "the cache says paused")
        rig.companion.resumeFromOutside()   // another process resumed it
        XCTAssertEqual(try listen.togglePlayPause().state, .paused, "Space paused what was playing")
        XCTAssertEqual(rig.companion.listenOps.suffix(2), ["listen.status", "listen.pause"])
    }

    // MARK: - Gemini I2: `music now` polls once and recovers

    func testMusicNowRecoversADeadSession() throws {
        let io = CLIBridgeTestIO()
        var env = CLIBridgeEnv.test(mode: .musicApp, io: io)
        let rig = ListenRig()
        env.routing.listenStore = rig.store
        env.listen = rig.controller("cli 1")
        try env.listen!.start(ids: ["1"], title: "T")
        rig.companion.restart()
        try runNow(json: false, env: env, musicApp: { _ in XCTFail("Music.app read") })
        XCTAssertTrue(io.out.last?.hasPrefix(listenCompanionRestartedLine) == true, "\(io.out)")
        XCTAssertNil(rig.record)
        XCTAssertEqual(rig.companion.listenOps.filter { $0 == "listen.status" }.count, 2,
                       "one poll, and the recovery's own read")
    }

    // MARK: - Gemini I3: a recovering record is recovered before a start

    func testAStartOverARecoveringRecordRecoversFirst() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        try listen.start(ids: ["1"], title: "One")
        rig.companion.faults["listen.pause"] = .timedOut
        assertAction("not reachable") { try listen.transport(.pause) }
        XCTAssertEqual(rig.record?.phase, .recovering)
        guard case .replaced(let record, _) = try listen.start(ids: ["2"], title: "Two") else {
            return XCTFail("refused as still changing")
        }
        XCTAssertEqual(record.title, "Two")
    }

    // MARK: - AirPlay restore (I1, Gemini B4): per device, by name, in `try`

    private final class FakeMusicAirPlay {
        var devices: [String: Bool]   // name -> selected
        var readFails = false
        private(set) var scripts: [String] = []
        init(_ devices: [String: Bool]) { self.devices = devices }

        func run(_ script: String) -> String? {
            scripts.append(script)
            if script.contains("every AirPlay device whose selected is true") {
                if readFails { return "<<unreadable>>" }
                return "<<ok>>" + devices.filter(\.value).keys.sorted().joined(separator: "\u{1F}")
            }
            guard let name = script.range(of: #"exists AirPlay device "([^"]*)""#, options: .regularExpression)
                .map({ String(script[$0].dropFirst(#"exists AirPlay device ""#.count).dropLast()) }) else { return nil }
            guard devices[name] != nil else { return "missing" }
            devices[name] = script.contains("to true")
            return "ok"
        }
    }

    private func route(_ names: [String]?) -> ListenSavedRoute {
        ListenSavedRoute(outputMode: "music_app", macDACRoute: false, airPlayNames: names, dacUID: nil, dacName: nil,
                         routingEpoch: 0, displayName: "x")
    }

    func testTheRestoreSelectsEachSpeakerByNameOneCallEachAndSaysWhatIsMissing() {
        let music = FakeMusicAirPlay(["Kitchen": false, "Office": false, "Den": true])
        let result = restoreAirPlaySelection(route(["Kitchen", "Office"]), run: music.run)
        XCTAssertEqual(result, .verified)
        XCTAssertEqual(music.devices, ["Kitchen": true, "Office": true, "Den": false])
        let writes = music.scripts.filter { $0.contains("set selected") }
        XCTAssertEqual(writes.count, 3, "one osascript call per device, never a batched list")
        // Selected before anything is deselected, so the selection is never empty.
        XCTAssertTrue(writes[0].contains("to true") && writes[1].contains("to true") && writes[2].contains("to false"))

        // A saved speaker Music no longer has does not fail the rest.
        let gone = FakeMusicAirPlay(["Office": false, "Den": true])
        XCTAssertEqual(restoreAirPlaySelection(route(["Kitchen", "Office"]), run: gone.run),
                       .mismatch(found: ["Office"], missing: ["Kitchen"]))
        XCTAssertEqual(gone.devices, ["Office": true, "Den": false])

        // Unreadable now, unread at Start, none selected, the DAC route.
        let blind = FakeMusicAirPlay(["Kitchen": false])
        blind.readFails = true
        XCTAssertEqual(restoreAirPlaySelection(route(["Kitchen"]), run: blind.run),
                       .notChecked("the selection couldn't be read", incomplete: true))
        XCTAssertEqual(restoreAirPlaySelection(route(nil), run: blind.run),
                       .notChecked("the selection couldn't be read when listening started", incomplete: true))
        XCTAssertEqual(restoreAirPlaySelection(route([]), run: blind.run), .notChecked("no AirPlay speakers were selected"))
        XCTAssertEqual(parseSelectedAirPlayNamesStrict("<<ok>>"), [], "genuinely none")
        XCTAssertNil(parseSelectedAirPlayNamesStrict("<<unreadable>>"))
        XCTAssertNil(parseSelectedAirPlayNamesStrict(nil))
    }

    func testTheSelectScriptResolvesTheDeviceInsideTry() {
        let script = setAirPlayDeviceSelectedScript("Office \"East\"", selected: true)
        XCTAssertTrue(script.contains(#"if exists AirPlay device "Office \"East\"" then"#), script)
        XCTAssertTrue(script.hasPrefix("try"))
        XCTAssertTrue(script.contains("on error"))
        XCTAssertFalse(script.contains("current AirPlay devices"), "never the batched list form")
    }

    // MARK: - A3: the consent carries minted_at

    func testTheConsentWireCarriesMintedAt() throws {
        let before = Int(Date().timeIntervalSince1970)
        let consent = LibraryAddConsent.fromConsentPrompt(.addSongs(title: "T", ids: ["1"]), fence: nil)
        let minted = try XCTUnwrap(consent.wireObject["minted_at"] as? Int)
        XCTAssertGreaterThanOrEqual(minted, before)
        XCTAssertLessThanOrEqual(minted, Int(Date().timeIntervalSince1970))
    }
}

/// Re-arms a `stop_unconfirmed` fault once after it fires, so two stops in a
/// row are unconfirmed.
final class FakeListenCompanionFaultChain {
    private let companion: FakeListenCompanion
    init(_ companion: FakeListenCompanion) { self.companion = companion }
    func refaultStopOnce() { companion.faultsAfterUse["listen.stop"] = companion.faults["listen.stop"] }
}
