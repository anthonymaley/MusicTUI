// tools/music/Tests/MusicTests/ListenSimplifiedScoreTests.swift
//
// The simplified Phase 2 score (round 3, S1-S5; Anthony 2026-12-21), the
// MusicTUI side, against a fake Companion that models the real player as the
// live stop probe measured it (stop answers after 1 s of silence;
// `stop_unconfirmed` when it never goes quiet; a natural end is `paused`).
// Nothing here reaches the real Companion, Music.app, the real output lock
// or ~/.config/music.
import XCTest
@testable import music

final class ListenSimplifiedScoreTests: XCTestCase {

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

    // MARK: - S1: one session, no replacement

    func testWhileASessionHoldsEveryStartRefusesAndNothingIsSent() throws {
        let rig = ListenRig()
        guard case .started(let first, _) = try rig.controller("cli 1").start(ids: ["1"], title: "One") else {
            return XCTFail()
        }
        let sent = rig.companion.requests.count
        for writer in ["cli 2", "tui 3"] {
            assertAction(listenOutputTabRefusal) { try rig.controller(writer).start(ids: ["2"], title: "Two") }
        }
        XCTAssertEqual(rig.companion.requests.count, sent, "no listen.start, no expect, nothing sent")
        XCTAssertEqual(rig.record, first, "the session stands as it was")
        XCTAssertEqual(listenOutputTabRefusal, "Listening on this Mac \u{2014} press o to go back first.")
    }

    /// Companion's own `session_active` (a session the record didn't know):
    /// the same line, and the fence kept.
    func testCompanionSessionActiveIsTheSameLineAndKeepsTheFence() throws {
        let rig = ListenRig()
        _ = try wire(rig).start(ids: ["9"], startIndex: 0, sessionID: "theirs", queueToken: "their-q")
        assertAction(listenOutputTabRefusal) { try rig.controller().start(ids: ["1"], title: "T") }
        XCTAssertEqual(rig.record?.phase, .recovering, "held")
        XCTAssertFalse(rig.world.events.contains("restore:Kitchen + Office"))
        XCTAssertEqual(rig.companion.stoppedIDs, [], "nothing of theirs was stopped")
    }

    // MARK: - S2: the fence goes only on (a), (b) or (c)

    func testReleaseAOnAnOkStopThatSaysStopped() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        try listen.start(ids: ["1"], title: "T")
        XCTAssertEqual(try listen.returnToSavedOutput(),
                       .returned(to: "Kitchen + Office", route: .verified, paused: true, note: nil))
        XCTAssertEqual(rig.companion.simulatedSeconds, 1.0, "the reply came after a second of silence")
        XCTAssertFalse(rig.companion.hasSession)
        XCTAssertNil(rig.record)
    }

    func testReleaseBOnAStatusSayingThereIsNoSession() throws {
        // The session is gone at Companion (it restarted): Return's stop is
        // refused, and the status says no session at all.
        let rig = ListenRig()
        let listen = rig.controller()
        try listen.start(ids: ["1"], title: "T")
        rig.companion.restart()
        guard case .returned = try listen.returnToSavedOutput() else { return XCTFail() }
        XCTAssertEqual(Array(rig.companion.listenOps.suffix(2)), ["listen.stop", "listen.status"])
        XCTAssertNil(rig.record)
    }

    func testReleaseCOnlyOnTheProcessBeingAbsentNeverOnASocketFile() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        try listen.start(ids: ["1"], title: "T")
        // A refused connect alone is not proof: a stale socket answers so.
        rig.companion.faults["listen.stop"] = .notRunning
        assertAction("may still be running") { try listen.returnToSavedOutput() }
        XCTAssertNotNil(rig.record)
        // The process is gone: (c).
        rig.companion.faults["listen.stop"] = .notRunning
        rig.world.companionAbsent = true
        guard case .returned = try listen.returnToSavedOutput() else { return XCTFail() }
        XCTAssertNil(rig.record)
    }

    func testEveryOtherOutcomeKeepsTheFenceAndSaysSo() throws {
        let cases: [(String, (ListenRig) -> Void, String)] = [
            ("malformed ok", { $0.companion.faults["listen.stop"] = .malformedOK }, "Couldn't confirm"),
            ("unlicensed", { $0.companion.faults["listen.stop"] = .error(kind: "unlicensed", detail: "No.") }, "No."),
            ("I/O", { $0.companion.faults["listen.stop"] = .timedOut }, "may still be running"),
            ("stop_unconfirmed", { $0.companion.playerKeepsPlayingOnStop = true }, "The player didn't go quiet."),
            ("unknown_op", { $0.companion.faults["listen.stop"] = .error(kind: "unknown_op", detail: "x") }, "Couldn't confirm"),
            ("a foreign session", { $0.companion.restart(); $0.companion.replaceSessionElsewhere() },
             "playing something MusicTUI didn't start"),
        ]
        for (name, setup, said) in cases {
            let rig = ListenRig()
            let listen = rig.controller()
            try listen.start(ids: ["1"], title: "T")
            setup(rig)
            assertAction(said) { try listen.returnToSavedOutput() }
            XCTAssertNotNil(rig.record, name)
            XCTAssertNotEqual(rig.record?.phase, .stopping, name)
            XCTAssertFalse(rig.world.events.contains("restore:Kitchen + Office"), name)
            XCTAssertFalse(rig.companion.stoppedIDs.contains("someone-else"), "\(name): never stops a foreign session")
        }
        // stop_unconfirmed is retryable: once the player goes quiet, Return completes.
        let rig = ListenRig()
        let listen = rig.controller()
        try listen.start(ids: ["1"], title: "T")
        rig.companion.playerKeepsPlayingOnStop = true
        assertAction("didn't go quiet") { try listen.returnToSavedOutput() }
        XCTAssertTrue(rig.companion.hasSession, "Companion kept the session")
        rig.companion.playerKeepsPlayingOnStop = false
        guard case .returned = try listen.returnToSavedOutput() else { return XCTFail() }
    }

    /// Recovery never stops a session it does not own: a foreign session ends
    /// the record (inactive, with a line), and nothing is stopped.
    func testRecoveryNeverStopsAForeignSession() throws {
        let rig = ListenRig()
        try rig.controller().start(ids: ["1"], title: "T")
        rig.companion.restart()
        rig.companion.replaceSessionElsewhere()
        guard case .ended(let line) = try rig.controller("tui 2").recover() else { return XCTFail() }
        XCTAssertTrue(line.hasPrefix(listenCompanionRestartedLine), line)
        XCTAssertEqual(rig.companion.stoppedIDs, [], "nothing stopped")
        XCTAssertTrue(rig.companion.isPlaying)
        XCTAssertNil(rig.record)

        // Same instance, another session: the other-session line.
        let other = ListenRig()
        try other.controller().start(ids: ["1"], title: "T")
        _ = try wire(other).send(.stop, sessionID: other.record!.sessionID, queueToken: other.record!.queueToken)
        other.companion.replaceSessionElsewhere()
        guard case .ended(let l2) = try other.controller("tui 2").recover() else { return XCTFail() }
        XCTAssertTrue(l2.hasPrefix(listenAnotherSessionLine), l2)
        XCTAssertEqual(other.companion.stoppedIDs.filter { $0 == "someone-else" }, [])
    }

    func testRecoveryReleasesOnNoSessionOrAbsenceAndKeepsOtherwise() throws {
        // No session (restarted): (b).
        do {
            let rig = ListenRig()
            try rig.controller().start(ids: ["1"], title: "T")
            rig.companion.restart()
            guard case .ended(let line) = try rig.controller("tui 2").recover() else { return XCTFail() }
            XCTAssertTrue(line.hasPrefix(listenCompanionRestartedLine), line)
        }
        // Unreachable: kept; then absent: (c).
        do {
            let rig = ListenRig()
            try rig.controller().start(ids: ["1"], title: "T")
            rig.companion.faults["listen.status"] = .notRunning
            XCTAssertEqual(try rig.controller("tui 2").recover(), .unreachable(companionNotReachableLine))
            XCTAssertEqual(rig.record?.phase, .recovering)
            rig.companion.faults["listen.status"] = .notRunning
            rig.world.companionAbsent = true
            guard case .ended(let line) = try rig.controller("tui 2").recover() else { return XCTFail() }
            XCTAssertTrue(line.hasPrefix(listenCompanionQuitLine), line)
        }
        // A natural queue end is paused: kept (S2).
        do {
            let rig = ListenRig()
            try rig.controller().start(ids: ["1"], title: "T")
            rig.companion.finishQueue()
            guard case .resumed(let record) = try rig.controller("tui 2").recover() else { return XCTFail() }
            XCTAssertEqual(record.phase, .paused)
        }
        // A first start in flight: kept.
        do {
            let rig = ListenRig()
            rig.companion.startAnswersState = .starting
            assertAction("still starting") { try rig.controller().start(ids: ["1"], title: "T") }
            guard case .inFlight = try rig.controller("tui 2").recover() else { return XCTFail() }
            rig.companion.finishStart()
            guard case .resumed(let record) = try rig.controller("tui 2").recover() else { return XCTFail() }
            XCTAssertEqual(record.phase, .active)
        }
    }

    /// A start's refusals: before anything was touched (no session), nothing
    /// is held; our session left failed, it is kept paused; ambiguous, held.
    func testAStartsRefusalsReleaseOnlyWhatNeverExisted() throws {
        // rate_busy / bad_request with no session carried: released.
        for kind in ["rate_busy", "bad_request", "unavailable"] {
            let rig = ListenRig()
            rig.companion.faults["listen.start"] = .errorWithListen(kind: kind, detail: "Not now.")
            assertAction("Not now.") { try rig.controller().start(ids: ["1"], title: "T") }
            XCTAssertNil(rig.record, kind)
        }
        // player_failed with our session installed: kept, paused.
        do {
            let rig = ListenRig()
            rig.companion.startFailsAfterMutation = true
            assertAction("couldn't be played") { try rig.controller().start(ids: ["1"], title: "T") }
            XCTAssertEqual(rig.record?.phase, .paused, "only a confirmed stop ends it")
            guard case .returned = try rig.controller().returnToSavedOutput() else { return XCTFail() }
        }
        // B2: an ok reply that breaks the contract: ambiguous, held.
        do {
            let rig = ListenRig()
            rig.companion.faults["listen.start"] = .malformedOK
            assertAction("didn't answer clearly") { try rig.controller().start(ids: ["1"], title: "T") }
            XCTAssertEqual(rig.record?.phase, .recovering)
        }
    }

    // MARK: - S5: resetUnreadable needs (b) or (c) (G-B6)

    func testAnUnreadableRecordIsResetOnlyOnNoSessionOrAbsence() throws {
        func corrupt(_ rig: ListenRig) throws {
            try Data("not json".utf8).write(to: URL(fileURLWithPath: rig.store.path))
        }
        // (b): Companion has no session.
        do {
            let rig = ListenRig()
            try corrupt(rig)
            guard case .reset(let line) = try rig.controller().returnToSavedOutput() else { return XCTFail() }
            XCTAssertTrue(line.contains("has no listening session"), line)
            XCTAssertEqual(rig.companion.listenOps, ["listen.status"], "nothing is stopped")
        }
        // A session there (ours or not, it can't be told): NOT reset, nothing stopped.
        do {
            let rig = ListenRig()
            _ = try wire(rig).start(ids: ["1"], startIndex: 0, sessionID: "lost", queueToken: "lost-q")
            try corrupt(rig)
            assertAction("It wasn't reset") { try rig.controller().returnToSavedOutput() }
            XCTAssertTrue(rig.store.read().holds)
            XCTAssertTrue(rig.companion.isPlaying)
            XCTAssertEqual(rig.companion.stoppedIDs, [])
        }
        // A refusal with no listen object: NOT reset.
        do {
            let rig = ListenRig()
            try corrupt(rig)
            rig.companion.faults["listen.status"] = .error(kind: "stale_session", detail: "?")
            assertAction("It wasn't reset") { try rig.controller().returnToSavedOutput() }
        }
        // (c): the process is absent.
        do {
            let rig = ListenRig()
            try corrupt(rig)
            rig.companion.faults["listen.status"] = .notRunning
            rig.world.companionAbsent = true
            guard case .reset = try rig.controller().returnToSavedOutput() else { return XCTFail() }
        }
    }

    // MARK: - S5: the pause claim on Return (C-I1 / G-O3)

    func testReturnNeverClaimsAPauseItCouldNotConfirmAndThenLeavesTheSpeakers() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        try listen.start(ids: ["1"], title: "T")
        rig.world.pauseConfirms = false
        let outcome = try listen.returnToSavedOutput()
        guard case .returned(_, let route, let paused, _) = outcome else { return XCTFail() }
        XCTAssertFalse(paused)
        XCTAssertEqual(route, .skipped("MusicTUI's pause couldn't be confirmed"))
        XCTAssertFalse(outcome.line.contains("MusicTUI is paused"), outcome.line)
        XCTAssertTrue(outcome.line.hasPrefix("MusicTUI Companion stopped. Couldn't confirm MusicTUI paused"), outcome.line)
        XCTAssertFalse(rig.world.events.contains("restore:Kitchen + Office"), "speakers not moved over unconfirmed playback")
        XCTAssertNil(rig.record, "Companion is silent: the fence goes")
    }

    // MARK: - S5: status bound to the session identity (C-I4)

    func testACachedStatusIsShownOnlyForTheSessionItAnswered() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        try listen.start(ids: ["1"], title: "One")
        XCTAssertNotNil(listen.lastStatus)
        try listen.returnToSavedOutput()
        XCTAssertNil(listen.lastStatus)
        // Another process starts a different session: this process's cached
        // answer (if any) is not shown for it.
        let other = rig.controller("cli 2")
        try other.start(ids: ["2"], title: "Two")
        listen.refresh()
        if let status = listen.lastStatus {
            XCTAssertTrue(ListenSessionController.isOurs(status, rig.record!))
        }
    }

    // MARK: - S5: the DAC identity (C-I5)

    func testAMacDACRouteWithNoUIDIsSaidToBeUnverified() {
        let saved = ListenSavedRoute(outputMode: "music_app", macDACRoute: true, airPlayNames: [], dacUID: nil,
                                     dacName: "SSL 2+", routingEpoch: 0, displayName: "SSL 2+")
        let restore = restoreAirPlaySelection(saved, run: { _ in XCTFail("no AirPlay read for the DAC route"); return nil })
        XCTAssertEqual(restore, .notChecked("the DAC's identity isn't known", incomplete: true))
        let line = ListenReturnOutcome.returned(to: "SSL 2+", route: restore, paused: true, note: nil).line
        XCTAssertTrue(line.contains("Route unverified"), line)
        var known = saved
        known.dacUID = "AppleUSBAudioEngine:SSL:2+"
        XCTAssertEqual(restoreAirPlaySelection(known, run: { _ in nil }), .notChecked("the Mac DAC route", incomplete: false))
    }

    // MARK: - S5: `music output return --json` (G-B2)

    func testOutputReturnJSONSerializesForEveryRestore() throws {
        let restores: [ListenRouteRestore] = [
            .verified, .mismatch(found: ["Kitchen"], missing: ["Office"], failed: ["Den"]),
            .notChecked("the DAC's identity isn't known", incomplete: true), .skipped("x"),
        ]
        for restore in restores {
            let io = CLIBridgeTestIO()
            var env = CLIBridgeEnv.test(mode: .musicApp, io: io)
            let rig = ListenRig()
            rig.world.restoreAnswer = restore
            env.routing.listenStore = rig.store
            env.listen = rig.controller("cli 1")
            try env.listen!.start(ids: ["1"], title: "T")
            try runOutputReturn(json: true, env: env)
            let out = try XCTUnwrap(io.out.last)
            XCTAssertFalse(out.contains("could not serialize"), "\(restore): \(out)")
            let object = try JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any]
            XCTAssertEqual(object?["returned"] as? Bool, true, "\(restore)")
        }
    }

    // MARK: - S5: `g` (Genius) is held (G-I3)

    func testGeniusIsHeldWhileListening() {
        XCTAssertTrue(MusicTUIAction.genius.heldByListenSession)
    }

    // MARK: - S4: Output mutations re-check the session where they apply

    func testAnOutputMutationQueuedBeforeAListenStartChangesNothing() throws {
        let rig = ListenRig()
        let routing = RoutingCoordinator(store: rig.modes, surface: .tui,
                                         makeSource: { SourceAppClient(path: "/nonexistent/x.sock", transport: { _, _ in "" }) },
                                         outputLock: rig.lock)
        routing.listenStore = rig.store
        var applied = 0
        try routing.whileNoListenSession { applied += 1 }
        XCTAssertEqual(applied, 1)
        // A CLI start lands between the queued toggle and its application.
        try rig.controller("cli 1").start(ids: ["1"], title: "T")
        XCTAssertThrowsError(try routing.whileNoListenSession { applied += 1 }) {
            XCTAssertEqual(($0 as? ActionError)?.message, listenOutputTabRefusal)
        }
        XCTAssertEqual(applied, 1, "the mutation never ran")
        // And the check is made under the output lock: held elsewhere, it waits.
        let held = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { try? OutputLock(path: rig.lock.path).withLock { held.signal(); release.wait() } }
        held.wait()
        XCTAssertThrowsError(try routing.whileNoListenSession(timeout: 0.05) { applied += 1 })
        release.signal()
        XCTAssertEqual(applied, 1)
    }

    // MARK: - A crash at each phase, recovered by the next process

    func testACrashAtEachPhaseIsRecoveredByTheNextProcess() throws {
        func crashed(_ rig: ListenRig, _ phase: ListenPhase, instance: String?) -> ListenSessionRecord {
            ListenSessionRecord(fence: 5, phase: phase, sessionID: "s-crash", instanceID: instance, queueToken: "t-crash",
                                savedRoute: rig.world.route, title: "T", ids: ["1"], resumePhase: nil, writer: "tui 0",
                                updatedAt: Date())
        }
        // starting, Companion never got the start: no session (b), released.
        do {
            let rig = ListenRig()
            try rig.store.write(crashed(rig, .starting, instance: nil))
            guard case .ended(let line) = try rig.controller().recover() else { return XCTFail() }
            XCTAssertTrue(line.hasPrefix("Listening on this Mac didn't start."), line)
            XCTAssertNil(rig.record)
        }
        // starting, Companion did start it: resumed, active.
        do {
            let rig = ListenRig()
            _ = try wire(rig).start(ids: ["1"], startIndex: 0, sessionID: "s-crash", queueToken: "t-crash")
            try rig.store.write(crashed(rig, .starting, instance: nil))
            guard case .resumed(let record) = try rig.controller().recover() else { return XCTFail() }
            XCTAssertEqual(record.phase, .active)
            XCTAssertEqual(record.instanceID, "inst-1")
        }
        // starting, and paused meanwhile (a media key): kept, paused.
        do {
            let rig = ListenRig()
            _ = try wire(rig).start(ids: ["1"], startIndex: 0, sessionID: "s-crash", queueToken: "t-crash")
            rig.companion.pauseFromOutside()
            try rig.store.write(crashed(rig, .starting, instance: nil))
            guard case .resumed(let record) = try rig.controller().recover() else { return XCTFail() }
            XCTAssertEqual(record.phase, .paused)
        }
        // active / paused: resumed as Companion says.
        for pause in [false, true] {
            let rig = ListenRig()
            try rig.controller("tui 1").start(ids: ["1"], title: "T")
            if pause { rig.companion.pauseFromOutside() }
            guard case .resumed(let record) = try rig.controller("tui 2").recover() else { return XCTFail() }
            XCTAssertEqual(record.phase, pause ? .paused : .active)
        }
        // stopping (a Return cut short): finished, with a confirmed stop.
        do {
            let rig = ListenRig()
            try rig.controller().start(ids: ["1"], title: "T")
            var record = try XCTUnwrap(rig.record)
            record.phase = .stopping
            try rig.store.write(record)
            guard case .ended(let line) = try rig.controller("cli 9").recover() else { return XCTFail() }
            XCTAssertTrue(line.contains("Back to Kitchen + Office"), line)
            XCTAssertFalse(rig.companion.hasSession)
            XCTAssertNil(rig.record)
        }
    }

    // MARK: - The wire as sent and read

    func testTheWireMatchesTheSimplifiedContract() throws {
        let companion = FakeListenCompanion()
        let client = ListenWireClient(path: "/x", transport: companion.transport)
        _ = try client.start(ids: ["5"], startIndex: 0, sessionID: "s", queueToken: "q")
        XCTAssertEqual(Set(companion.requests.last!.keys), ["op", "ids", "start_index", "session_id", "queue_token"],
                       "no expect")
        XCTAssertThrowsError(try client.start(ids: ["6"], startIndex: 0, sessionID: "s2", queueToken: "q2")) {
            guard case .sessionActive(_, let current?) = $0 as? ListenWireError else { return XCTFail("\($0)") }
            XCTAssertEqual(current.sessionID, "s")
            XCTAssertEqual(($0 as? ListenWireError)?.message, listenOutputTabRefusal)
        }
        XCTAssertThrowsError(try client.send(.pause, sessionID: "other", queueToken: "q")) {
            guard case .staleSession(_, let current?) = $0 as? ListenWireError else { return XCTFail("\($0)") }
            XCTAssertEqual(current.sessionID, "s")
        }
        let stopped = try client.send(.stop, sessionID: "s", queueToken: "q")
        XCTAssertEqual(stopped.state, .stopped)
        XCTAssertThrowsError(try client.send(.status, sessionID: "s", queueToken: "q")) {
            guard case .nothingLoaded(_, let current?) = $0 as? ListenWireError else { return XCTFail("\($0)") }
            XCTAssertTrue(current.noSession, "null session ids: no session")
        }
        companion.faults["listen.next"] = .errorWithListen(kind: "player_failed", detail: "x")
        _ = try client.start(ids: ["7"], startIndex: 0, sessionID: "s3", queueToken: "q3")
        XCTAssertThrowsError(try client.send(.next, sessionID: "s3", queueToken: "q3")) {
            guard case .playerFailed(_, let current?) = $0 as? ListenWireError else { return XCTFail("\($0)") }
            XCTAssertEqual(current.sessionID, "s3", "a transport player_failed carries listen (G-B4)")
        }
        companion.faults["listen.stop"] = .errorWithListen(kind: "stop_unconfirmed", detail: "y")
        XCTAssertThrowsError(try client.send(.stop, sessionID: "s3", queueToken: "q3")) {
            guard case .stopUnconfirmed = $0 as? ListenWireError else { return XCTFail("\($0)") }
        }
    }

    /// G-B4: a transport `player_failed` keeps the session, with or without a
    /// listen object.
    func testATransportPlayerFailedKeepsTheSession() throws {
        for carries in [true, false] {
            let rig = ListenRig()
            let listen = rig.controller()
            try listen.start(ids: ["1", "2"], title: "T")
            rig.companion.faults["listen.next"] = carries ? .errorWithListen(kind: "player_failed", detail: "Skip failed.")
                                                         : .error(kind: "player_failed", detail: "Skip failed.")
            assertAction("Skip failed.") { try listen.transport(.next) }
            XCTAssertEqual(rig.record?.phase, .active, "carries listen: \(carries)")
        }
    }

    // MARK: - As built (private 251e146)

    func testTheStartRefusalsAsBuiltReleaseOnlyANullSession() throws {
        // Null ids, stopped: silenced, no session: released.
        do {
            let rig = ListenRig()
            rig.companion.faults["listen.start"] = .errorWithListen(kind: "terminating", detail: "Not now.")
            assertAction("Not now.") { try rig.controller().start(ids: ["1"], title: "T") }
            XCTAssertNil(rig.record)
        }
        // C-B2: start_timeout stays ambiguous, whatever it carries.
        do {
            let rig = ListenRig()
            rig.companion.faults["listen.start"] = .errorWithListen(kind: "start_timeout", detail: "Too slow.")
            assertAction("Too slow.") { try rig.controller().start(ids: ["1"], title: "T") }
            XCTAssertEqual(rig.record?.phase, .recovering)
        }
        XCTAssertEqual(listenStartRefusalKinds,
                       ["bad_request", "unavailable", "rate_busy", "terminating", "start_timeout", "start_busy"])
    }

    func testTheStopReplyTimeoutCoversCompanionsSilenceWait() {
        XCTAssertGreaterThanOrEqual(listenReplyTimeoutSeconds, 6, "a stop answers after 1.0-5 s of silence")
    }

    func testTheOkStopAsBuiltIsReleaseA() throws {
        let stop = try ListenWireClient.decodeListen(
            ["instance_id": "i", "session_id": "s", "queue_token": "q", "state": "stopped", "index": NSNull(),
             "position": 0, "duration": NSNull(), "now": NSNull(), "format": NSNull()])
        XCTAssertEqual(stop.state, .stopped)
        XCTAssertNil(stop.now)
        XCTAssertTrue(stop.matches(sessionID: "s", queueToken: "q"))
    }

    // MARK: - Last pass: C-B2 / G-I2, the no-session proof is explicit

    private static let missingListen = #"{"ok":false,"op":"listen.status","error":{"kind":"nothing_loaded","detail":"x"}}"#
    private static let missingField = #"{"ok":false,"op":"listen.status","error":{"kind":"nothing_loaded","detail":"x"},"listen":{"instance_id":"inst-1","queue_token":null,"state":"stopped"}}"#
    private static let malformedListen = #"{"ok":false,"op":"listen.status","error":{"kind":"nothing_loaded","detail":"x"},"listen":{"instance_id":"inst-1","session_id":null,"queue_token":null,"state":"loud"}}"#
    private static let notStopped = #"{"ok":false,"op":"listen.status","error":{"kind":"nothing_loaded","detail":"x"},"listen":{"instance_id":"inst-1","session_id":null,"queue_token":null,"state":"paused"}}"#
    private static let staleNulls = #"{"ok":false,"op":"listen.status","error":{"kind":"stale_session","detail":"x"},"listen":{"instance_id":"inst-1","session_id":null,"queue_token":null,"state":"stopped"}}"#
    private static let explicit = #"{"ok":false,"op":"listen.status","error":{"kind":"nothing_loaded","detail":"x"},"listen":{"instance_id":"inst-1","session_id":null,"queue_token":null,"state":"stopped"}}"#

    func testTheNoSessionPredicateIsExplicit() throws {
        func error(_ raw: String) -> ListenWireError? {
            do { _ = try ListenWireClient(path: "/x", transport: { _, _ in raw }).send(.status, sessionID: "a", queueToken: "b") }
            catch { return error as? ListenWireError }
            return nil
        }
        XCTAssertEqual(error(Self.explicit)?.provesNoSession, true)
        for raw in [Self.missingListen, Self.missingField, Self.malformedListen, Self.notStopped, Self.staleNulls] {
            XCTAssertEqual(error(raw)?.provesNoSession, false, raw)
        }
    }

    /// Every path that releases on (b) uses the one predicate: Return, the
    /// unreadable-record reset and recovery all keep the fence otherwise.
    func testReturnResetAndRecoveryKeepTheFenceWithoutExplicitNoSessionEvidence() throws {
        for raw in [Self.missingListen, Self.missingField, Self.malformedListen, Self.notStopped, Self.staleNulls] {
            // Return: our stop is refused as stale, then the status says this.
            do {
                let rig = ListenRig()
                let listen = rig.controller()
                try listen.start(ids: ["1"], title: "T")
                rig.companion.faults["listen.stop"] = .raw(#"{"ok":false,"op":"listen.stop","error":{"kind":"stale_session","detail":"x"}}"#)
                rig.companion.faults["listen.status"] = .raw(raw)
                assertAction("Couldn't confirm") { try listen.returnToSavedOutput() }
                XCTAssertNotNil(rig.record, raw)
            }
            // The unreadable-record reset.
            do {
                let rig = ListenRig()
                try Data("not json".utf8).write(to: URL(fileURLWithPath: rig.store.path))
                rig.companion.faults["listen.status"] = .raw(raw)
                assertAction("It wasn't reset") { try rig.controller().returnToSavedOutput() }
                XCTAssertTrue(rig.store.read().holds, raw)
            }
            // Recovery.
            do {
                let rig = ListenRig()
                try rig.controller().start(ids: ["1"], title: "T")
                rig.companion.faults["listen.status"] = .raw(raw)
                guard case .unreachable = try rig.controller("tui 2").recover() else { return XCTFail(raw) }
                XCTAssertNotNil(rig.record, raw)
            }
        }
        // The explicit form releases on all three.
        let rig = ListenRig()
        try Data("not json".utf8).write(to: URL(fileURLWithPath: rig.store.path))
        rig.companion.faults["listen.status"] = .raw(Self.explicit)
        guard case .reset = try rig.controller().returnToSavedOutput() else { return XCTFail() }
    }

    /// A start refusal with an unreadable payload stays ambiguous.
    func testAStartRefusalWithAnUnreadablePayloadIsAmbiguous() throws {
        for raw in [#"{"ok":false,"op":"listen.start","error":{"kind":"bad_request","detail":"x"},"listen":{"state":"stopped"}}"#,
                    #"{"ok":false,"op":"listen.start","error":{"kind":"rate_busy","detail":"x"}}"#,
                    #"{"ok":false,"op":"listen.start","error":{"kind":"start_timeout","detail":"x"},"listen":{"instance_id":"i","session_id":null,"queue_token":null,"state":"stopped"}}"#] {
            let rig = ListenRig()
            rig.companion.faults["listen.start"] = .raw(raw)
            XCTAssertThrowsError(try rig.controller().start(ids: ["1"], title: "T"))
            XCTAssertEqual(rig.record?.phase, .recovering, raw)
        }
    }

    // MARK: - Last pass: C-B3 / G-I4, the final off-route play under the lock

    private func gatedQueue(_ rig: ListenRig) -> AppQueueStore {
        let routing = RoutingCoordinator(store: rig.modes, surface: .tui,
                                         makeSource: { SourceAppClient(path: "/nonexistent/x.sock", transport: { _, _ in "" }) },
                                         outputLock: rig.lock)
        routing.listenStore = rig.store
        let store = AppQueueStore()
        store.offRouteSoundGate = { play in try routing.underOutputLockWithNoListenSession(play) }
        return store
    }

    /// A hand-off whose verification read is still running when a CLI start
    /// begins listening plays nothing.
    func testAHandOffWhoseVerificationOutlivesAListenStartPlaysNothing() throws {
        let rig = ListenRig()
        let store = gatedQueue(rig)
        final class StartsListeningWhileReading: PersistentIDTrackReading {
            let during: () -> Void
            init(_ during: @escaping () -> Void) { self.during = during }
            func tracks(persistentIDs: [String]) throws -> [String: [HandoffTrackHit]] {
                during()   // a CLI process starts listening while this read runs
                return Dictionary(uniqueKeysWithValues: persistentIDs.map {
                    ($0, [HandoffTrackHit(persistentID: $0, inLibrary: true, databaseID: "1", libraryIndex: 1, name: "Song")])
                })
            }
        }
        let cli = rig.controller("cli 9")
        let library = StartsListeningWhileReading { _ = try? cli.start(ids: ["999"], title: "Elsewhere") }
        let player = AppQueueHandoffPlayer(store: store,
                                           playFirst: requestedHandoffPlayFirst(
                                               backend: AppleScriptBackend(executable: "/usr/bin/false"), appQueue: store))
        let handoff = PersistentIDHandoff(library: library, player: player, selfCheck: LibraryAliasSelfCheck(),
                                          currentStamp: { MusicTUIHandoffStamp(epoch: 1, dataEpoch: 1) })
        let rows = [MusicRow(id: "l.1", title: "Song", artist: "A", album: "B", kind: .song, alias: "178")]
        var thrown: Error?
        let calls = withTripwire { () -> Void in
            do { _ = try handoff.playLibrary(rows: rows, startAt: 1, shuffle: false, title: "B") } catch { thrown = error }
        }.calls
        XCTAssertNotNil(thrown, "nothing played")
        XCTAssertTrue(rig.store.read().holds, "the CLI is listening")
        XCTAssertEqual(calls, [], "no play reached Music.app")
    }

    /// The poller's off-route auto-advance (and any AppQueue play) goes
    /// through the same gate.
    func testTheOffRouteAdvanceIsRefusedWhileListening() throws {
        let rig = ListenRig()
        let store = gatedQueue(rig)
        var played = 0
        XCTAssertEqual(store.offRoutePlay { played += 1; return true }, .played)
        try rig.controller("cli 1").start(ids: ["1"], title: "T")
        guard case .notStarted(let why) = store.offRoutePlay({ played += 1; return true }) else { return XCTFail() }
        XCTAssertTrue(why.contains("Listening on this Mac"), why)
        XCTAssertEqual(played, 1)
        // playQueueEntry off the route uses it.
        let calls = withTripwire {
            guard case .notStarted = playQueueEntry(backend: AppleScriptBackend(executable: "/usr/bin/false"),
                                                    appQueue: store, playlist: "P", position: 1) else {
                return XCTFail("played")
            }
        }.calls
        XCTAssertEqual(calls, [])
    }

    // MARK: - Last pass: C-I4 / G-I3, the start's own timeout

    func testListenStartHasItsOwnLongerTimeout() throws {
        XCTAssertGreaterThanOrEqual(listenStartTimeoutSeconds, 22, "15 s start bound + up to 5 s silence wait")
        var viaStart = 0, viaOther = 0
        let companion = FakeListenCompanion()
        let client = ListenWireClient(path: "/x",
                                      transport: { p, l in viaOther += 1; return try companion.transport(p, l) },
                                      startTransport: { p, l in viaStart += 1; return try companion.transport(p, l) })
        _ = try client.start(ids: ["1"], startIndex: 0, sessionID: "s", queueToken: "q")
        _ = try client.send(.status, sessionID: "s", queueToken: "q")
        XCTAssertEqual(viaStart, 1)
        XCTAssertEqual(viaOther, 1)
    }

    // MARK: - start_busy (as built)

    private static let startBusy = #"{"ok":false,"op":"listen.start","error":{"kind":"start_busy","detail":"MusicTUI Companion is still finishing the last start; try again in a moment."},"listen":{"instance_id":"inst-1","session_id":null,"queue_token":null,"state":"stopped","index":null,"position":0,"duration":null,"now":null,"format":null}}"#
    private static let startBusyLine = "MusicTUI Companion is still finishing the last start; try again in a moment."

    func testStartBusyReleasesTheRecordAndSaysCompanionsSentenceInTheTUI() throws {
        let rig = ListenRig()
        rig.companion.faults["listen.start"] = .raw(Self.startBusy)
        do {
            try rig.controller("tui 1").start(ids: ["1"], title: "T")
            XCTFail("started")
        } catch let error as ActionError {
            XCTAssertEqual(error.message, Self.startBusyLine, "the whole line is Companion's sentence")
        }
        XCTAssertNil(rig.record, "null ids and stopped: nothing was touched")
        XCTAssertEqual(listenStartRefusalKinds.contains("start_busy"), true)
    }

    func testStartBusyReleasesTheRecordAndSaysCompanionsSentenceOnTheCLI() throws {
        let io = CLIBridgeTestIO()
        var env = CLIBridgeEnv.test(mode: .musicApp, io: io)
        let rig = ListenRig()
        env.routing.listenStore = rig.store
        env.listen = rig.controller("cli 1")
        rig.companion.faults["listen.start"] = .raw(Self.startBusy)
        XCTAssertThrowsError(try runPlayListenOnMac(args: ["https://music.apple.com/us/song/1823019438"], playlist: nil,
                                                    album: nil, song: nil, artist: nil, json: false,
                                                    addToLibrary: false, env: env))
        XCTAssertEqual(io.out.last, Self.startBusyLine)
        XCTAssertNil(rig.record)
    }
}
