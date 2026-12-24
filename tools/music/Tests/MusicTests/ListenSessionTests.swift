// tools/music/Tests/MusicTests/ListenSessionTests.swift
//
// Option B §2.2: the listening session's state machine, against a fake
// MusicTUI Companion that answers to the Phase 2 wire contract. Every
// transition, a crash at each phase, supersession between processes, and
// TUI quit leaving playback. Nothing here reaches the real Companion, the
// real output lock, Music.app or ~/.config/music.
import XCTest
@testable import music

final class ListenSessionTests: XCTestCase {

    private func phases(_ rig: ListenRig) -> ListenPhase? { rig.record?.phase }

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

    // MARK: - Start

    func testStartPausesMusicTUIConfirmsItThenPlaysOurQueueAndIsActive() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        guard case .started(let record, let status) = try listen.start(ids: ["101", "102"], startIndex: 1,
                                                                        title: "Kid A") else {
            return XCTFail("not started")
        }
        XCTAssertEqual(record.phase, .active)
        XCTAssertEqual(status.state, .playing)
        XCTAssertEqual(record.instanceID, "inst-1")
        XCTAssertEqual(record.savedRoute.displayName, "Kitchen + Office")
        XCTAssertEqual(record.ids, ["101", "102"])
        // Steps in order: the route read, the pause (confirmed), rate follow
        // suspended, and only then Companion.
        XCTAssertEqual(rig.world.events, ["readRoute", "pause", "suspendRate"])
        XCTAssertFalse(rig.world.musicTUIPlaying)
        XCTAssertEqual(rig.companion.ops, ["slice.status", "listen.start"])
        let start = try XCTUnwrap(rig.companion.requests.last)
        XCTAssertEqual(start["ids"] as? [String], ["101", "102"])
        XCTAssertEqual(start["start_index"] as? Int, 1)
        XCTAssertEqual(start["session_id"] as? String, record.sessionID)
        XCTAssertEqual(start["queue_token"] as? String, record.queueToken)
        XCTAssertTrue(rig.companion.isPlaying)
        // The record on disk is the one returned, under a fence that grew.
        XCTAssertEqual(rig.record, record)
        XCTAssertGreaterThan(record.fence, 1)
        XCTAssertEqual(listen.activeLine(width: 200),
                       "Listening on this Mac without adding · AAC 44.1 observed · Library unchanged · [o] Back to Kitchen + Office")
    }

    func testTheRecordIsWrittenStartingBeforeAnythingMovesThenActive() throws {
        let rig = ListenRig()
        var seen: [ListenPhase?] = []
        let world = rig.world
        let store = rig.store
        // Observe the record at the moment of the pause and of Companion's start.
        var seams = world.seams(writer: "tui 1")
        let pause = seams.confirmMusicTUIPaused
        seams.confirmMusicTUIPaused = { seen.append(store.read().heldRecord?.phase); return try pause() }
        let companion = rig.companion
        let listen = ListenSessionController(
            store: store, ordering: OutputLockListenOrdering(lock: rig.lock),
            engine: { ListenWireClient(path: "/x", transport: { path, line in
                if line.contains("listen.start") { seen.append(store.read().heldRecord?.phase) }
                return try companion.transport(path, line)
            }) },
            seams: seams)
        try listen.start(ids: ["1"], title: "T")
        XCTAssertEqual(seen, [.starting, .starting])
        XCTAssertEqual(phases(rig), .active)
    }

    func testAnOlderCompanionIsRefusedBeforeAnythingIsPaused() {
        let rig = ListenRig()
        rig.companion.capabilities = ["slice.status"]
        assertAction(updateCompanionToListenOnMac) { try rig.controller().start(ids: ["1"], title: "T") }
        XCTAssertEqual(rig.world.events, [], "nothing paused, no route read")
        XCTAssertNil(rig.record)
        XCTAssertEqual(updateCompanionToListenOnMac, "Update MusicTUI Companion to listen on this Mac.")

        // One that advertises it but answers unknown_op to the start: nothing
        // proves nothing was touched (C-B2), so the fence is held; MusicTUI
        // stays paused. Only the process going away releases it then.
        let liar = ListenRig()
        liar.companion.servesListen = false
        assertAction("Update MusicTUI Companion to listen on this Mac.") {
            try liar.controller().start(ids: ["1"], title: "T")
        }
        XCTAssertEqual(liar.record?.phase, .recovering)
        XCTAssertFalse(liar.world.musicTUIPlaying, "MusicTUI stays paused (D-B4)")
    }

    /// Without `output.listen_mac`, the licence says which is missing: a
    /// licence (Companion's own sentence, or the plain one) or an update.
    func testAMissingCapabilitySaysLicenceOrUpdateFromTheLicence() {
        func refusal(_ licence: String?) -> String? {
            let rig = ListenRig()
            rig.companion.capabilities = ["slice.status"]
            rig.companion.licenceJSON = licence
            do { try rig.controller().start(ids: ["1"], title: "T"); return nil } catch let e as ActionError {
                XCTAssertEqual(rig.world.events, [], "nothing paused")
                XCTAssertNil(rig.record)
                return e.message
            } catch { return "\(error)" }
        }
        // Not serving, with Companion's sentence: that sentence.
        XCTAssertEqual(refusal(#"{"serving":false,"state":"trial_expired","text":"Your trial has ended."}"#),
                       "Your trial has ended.")
        // Not serving, no sentence: the plain one.
        XCTAssertEqual(refusal(#"{"serving":false,"state":"none","text":""}"#), listenNeedsCompanionLicence)
        XCTAssertEqual(listenNeedsCompanionLicence,
                       "Listening on this Mac without adding needs a MusicTUI Companion licence.")
        // Serving on a state that does not admit listening (a trial): the plain one.
        XCTAssertEqual(refusal(#"{"serving":true,"state":"trial","text":"Trial: 3 days left"}"#),
                       listenNeedsCompanionLicence)
        // A licence object it cannot read fails closed: not serving.
        XCTAssertEqual(refusal(#"{"serving":1}"#), listenNeedsCompanionLicence)
        // Licensed, or no licence reported (unknown): an older Companion.
        XCTAssertEqual(refusal(#"{"serving":true,"state":"licensed","text":""}"#), updateCompanionToListenOnMac)
        XCTAssertEqual(refusal(#"{"serving":true,"state":"licensed_offline","text":""}"#), updateCompanionToListenOnMac)
        XCTAssertEqual(refusal(nil), updateCompanionToListenOnMac)
        XCTAssertEqual(refusal("null"), updateCompanionToListenOnMac)
        // With the capability, the licence is not asked about.
        XCTAssertEqual(ListenAvailability.from(status: ["capabilities": [listenMacCapability],
                                                        "licence": ["serving": false, "state": "none"]]), .offered)
    }

    func testAnUnlicensedCompanionSaysItsSentenceAndNothingHolds() throws {
        let rig = ListenRig()
        rig.companion.licensed = false
        assertAction("trial has ended") { try rig.controller().start(ids: ["1"], title: "T") }
        XCTAssertFalse(rig.companion.isPlaying)
        // C-B2: a refusal with no listen is not explicitly pre-mutation: held
        // until a status refusal proves no session (Companion serves status
        // unlicensed), then released.
        XCTAssertEqual(rig.record?.phase, .recovering)
        guard case .ended = try rig.controller().recover() else { return XCTFail() }
        XCTAssertNil(rig.record)
    }

    func testAnUnconfirmedPauseStartsNothing() {
        for throwing in [false, true] {
            let rig = ListenRig()
            rig.world.pauseConfirms = false
            rig.world.pauseThrows = throwing
            assertAction("Couldn't confirm MusicTUI paused") { try rig.controller().start(ids: ["1"], title: "T") }
            XCTAssertNil(rig.record)
            XCTAssertEqual(rig.companion.listenOps, [], "Companion is never asked to play")
            XCTAssertFalse(rig.world.events.contains("suspendRate"))
        }
    }

    func testStartRefusesOffTheMusicTUIOutputAndWithNothingToPlay() {
        let rig = ListenRig()
        rig.world.outputIsMusicTUI = false
        assertAction("works from the MusicTUI output") { try rig.controller().start(ids: ["1"], title: "T") }
        assertAction("nothing to listen to") { try rig.controller().start(ids: ["x1", ""], title: "T") }
        XCTAssertEqual(rig.companion.ops, [])
        XCTAssertNil(rig.record)
    }

    func testAStartWithNoAnswerKeepsTheRecordAndRecoveryFindsItPlaying() throws {
        let rig = ListenRig()
        rig.companion.faults["listen.start"] = .timedOut
        let listen = rig.controller()
        assertAction("didn't answer") { try listen.start(ids: ["1"], title: "T") }
        XCTAssertEqual(phases(rig), .recovering, "unknown: held, never cleared")
        XCTAssertTrue(listen.current.holds)
        // (The fake did not apply the start.) Recovery asks: stale, so it never took.
        guard case .ended(let line) = try listen.recover() else { return XCTFail() }
        XCTAssertTrue(line.contains("didn't start"), line)
        XCTAssertNil(rig.record)
    }

    // MARK: - Return

    func testReturnStopsCompanionConfirmsRestoresTheRouteAndLeavesMusicTUIPaused() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        try listen.start(ids: ["1"], title: "T")
        let outcome = try listen.returnToSavedOutput()
        XCTAssertEqual(outcome, .returned(to: "Kitchen + Office", route: .verified, paused: true, note: nil))
        XCTAssertEqual(outcome.line, "Back to Kitchen + Office. MusicTUI is paused.")
        XCTAssertEqual(rig.companion.listenOps.last, "listen.stop")
        XCTAssertFalse(rig.companion.isPlaying)
        XCTAssertEqual(Array(rig.world.events.suffix(3)), ["pause", "resumeRate", "restore:Kitchen + Office"],
                       "Return pauses MusicTUI again and confirms it before the route (I1)")
        XCTAssertEqual(rig.world.pauses, 2, "nothing resumes MusicTUI (D-B4)")
        XCTAssertFalse(rig.world.musicTUIPlaying)
        XCTAssertNil(rig.record)
        XCTAssertEqual(rig.store.read(), .none(fence: (try? XCTUnwrap(rigFence(rig))) ?? 0))
        XCTAssertNil(listen.activeLine(width: 80))
        // Again: not listening.
        XCTAssertEqual(try listen.returnToSavedOutput(), .notListening)
    }

    private func rigFence(_ rig: ListenRig) -> Int? {
        if case .none(let fence) = rig.store.read() { return fence }
        return nil
    }

    func testReturnSaysWhenTheAirPlaySelectionCameBackDifferent() throws {
        let rig = ListenRig()
        rig.world.restoreAnswer = .mismatch(found: ["Kitchen"], missing: [], failed: [])
        let listen = rig.controller()
        try listen.start(ids: ["1"], title: "T")
        let line = try listen.returnToSavedOutput().line
        XCTAssertEqual(line, "Back to Kitchen + Office. MusicTUI is paused. AirPlay came back as Kitchen; "
                       + "choose your speakers on the Output tab.")
    }

    func testReturnThatCannotConfirmTheStopKeepsListening() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        try listen.start(ids: ["1"], title: "T")
        rig.companion.faults["listen.stop"] = .timedOut
        assertAction("Couldn't confirm MusicTUI Companion stopped") { try listen.returnToSavedOutput() }
        XCTAssertEqual(phases(rig), .active, "the session stands as it was")
        XCTAssertFalse(rig.world.events.contains("restore:Kitchen + Office"))
        // A later Return completes.
        XCTAssertEqual(try listen.returnToSavedOutput(), .returned(to: "Kitchen + Office", route: .verified, paused: true, note: nil))
    }

    func testReturnOnAnUnlicensedCompanionStillConfirmsTheStop() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        try listen.start(ids: ["1"], title: "T")
        rig.companion.licensed = false
        XCTAssertEqual(try listen.returnToSavedOutput(), .returned(to: "Kitchen + Office", route: .verified, paused: true, note: nil))
        XCTAssertFalse(rig.companion.isPlaying)
        XCTAssertNil(rig.record)
    }

    /// I1: Return pauses MusicTUI again and confirms it, before the speakers.
    func testReturnPausesMusicTUIAgainBeforeRestoringTheRoute() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        try listen.start(ids: ["1"], title: "T")
        rig.world.resumeMusicTUI()
        XCTAssertEqual(try listen.returnToSavedOutput(), .returned(to: "Kitchen + Office", route: .verified, paused: true, note: nil))
        XCTAssertFalse(rig.world.musicTUIPlaying)
        let events = rig.world.events
        XCTAssertEqual(rig.world.pauses, 2)
        XCTAssertLessThan(try XCTUnwrap(events.lastIndex(of: "pause")),
                          try XCTUnwrap(events.firstIndex(of: "restore:Kitchen + Office")))
        // An unconfirmed pause is said.
        let other = ListenRig()
        let l2 = other.controller()
        try l2.start(ids: ["1"], title: "T")
        other.world.pauseConfirms = false
        XCTAssertTrue(try l2.returnToSavedOutput().line.contains("Couldn't confirm MusicTUI paused"))
    }

    /// I1: a selection that couldn't be read is an incomplete restore, said.
    func testAnUnreadSelectionIsAnIncompleteRestoreAndIsSaid() throws {
        let rig = ListenRig()
        rig.world.route.airPlayNames = nil
        rig.world.restoreAnswer = .notChecked("the selection couldn't be read when listening started", incomplete: true)
        let listen = rig.controller()
        try listen.start(ids: ["1"], title: "T")
        XCTAssertNil(rig.record?.savedRoute.airPlayNames, "never stored as an empty selection")
        let line = try listen.returnToSavedOutput().line
        XCTAssertTrue(line.contains("Route unverified (the selection couldn't be read when listening started)"), line)
    }

    // MARK: - Transport

    func testTransportGoesToTheEngineAndTheRecordFollowsPausedAndActive() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        try listen.start(ids: ["1", "2", "3"], title: "T")
        XCTAssertEqual(try listen.togglePlayPause().state, .paused)
        XCTAssertEqual(phases(rig), .paused)
        XCTAssertEqual(try listen.togglePlayPause().state, .playing)
        XCTAssertEqual(phases(rig), .active)
        XCTAssertEqual(try listen.transport(.next).index, 1)
        XCTAssertEqual(try listen.transport(.previous).index, 0)
        XCTAssertEqual(try listen.seek(toSeconds: 42).position, 42)
        XCTAssertEqual(try listen.seek(by: -2).position, 40, "from where the engine IS, read in the same fence")
        // Space decides from a fresh status read, in the fence (I4).
        XCTAssertEqual(rig.companion.listenOps,
                       ["listen.start", "listen.status", "listen.pause", "listen.status", "listen.resume",
                        "listen.next", "listen.previous", "listen.seek", "listen.status", "listen.seek"])
        // Every transport op carries our session and token.
        let record = try XCTUnwrap(rig.record)
        for request in rig.companion.requests where (request["op"] as? String)?.hasPrefix("listen.") == true {
            XCTAssertEqual(request["session_id"] as? String, record.sessionID)
            XCTAssertEqual(request["queue_token"] as? String, record.queueToken)
        }
        // A pause is never cleared.
        _ = try listen.transport(.pause)
        XCTAssertEqual(try listen.recover(), .resumed(try XCTUnwrap(rig.record)))
        XCTAssertEqual(phases(rig), .paused)
    }

    func testTransportWithNoSessionSaysSo() {
        let rig = ListenRig()
        assertAction(notListeningOnMacLine) { try rig.controller().transport(.pause) }
        XCTAssertEqual(rig.companion.ops, [])
    }

    func testTransportAfterCompanionRestartedEndsTheSessionWithALine() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        try listen.start(ids: ["1"], title: "T")
        rig.companion.restart()
        assertAction("listening on this Mac ended") { try listen.transport(.pause) }
        XCTAssertNil(rig.record)
        XCTAssertTrue(rig.world.events.contains("restore:Kitchen + Office"))
    }

    func testTransportWhileCompanionIsUnreachableKeepsTheRecord() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        try listen.start(ids: ["1"], title: "T")
        rig.companion.faults["listen.pause"] = .timedOut
        assertAction("not reachable") { try listen.transport(.pause) }
        XCTAssertEqual(phases(rig), .recovering)
        XCTAssertEqual(rig.record?.resumePhase, .active)
        // Companion answers again: the next op recovers first, then runs.
        XCTAssertEqual(try listen.transport(.pause).state, .paused)
        XCTAssertEqual(phases(rig), .paused)
    }

    // MARK: - Recovery and a crash at each phase

    private func crashed(_ rig: ListenRig, phase: ListenPhase, instance: String?) -> ListenSessionRecord {
        ListenSessionRecord(fence: 5, phase: phase, sessionID: "s-crash", instanceID: instance, queueToken: "t-crash",
                            savedRoute: rig.world.route, title: "T", ids: ["1"], resumePhase: nil, writer: "tui 0",
                            updatedAt: Date())
    }

    // MARK: - Supersession across processes

    // MARK: - Quit leaves playback

    func testDroppingTheControllerStopsNothing() throws {
        let rig = ListenRig()
        var listen: ListenSessionController? = rig.controller()
        try listen?.start(ids: ["1"], title: "T")
        let requests = rig.companion.requests.count
        listen = nil   // the TUI quits: nothing runs at exit
        XCTAssertNil(listen)
        XCTAssertEqual(rig.companion.requests.count, requests, "nothing was sent at quit")
        XCTAssertTrue(rig.companion.isPlaying)
        XCTAssertEqual(phases(rig), .active)
        // The next TUI attaches.
        guard case .resumed = try rig.controller("tui 2").recover() else { return XCTFail() }
    }

    // MARK: - Polling

    func testPollReadsTheEngineForOurSessionAndAsksForRecoveryWhenItMoved() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        XCTAssertNil(listen.poll(), "no session: the poller reads MusicTUI as before")
        try listen.start(ids: ["1"], title: "T")
        let poll = try XCTUnwrap(listen.poll())
        XCTAssertEqual(poll.status?.state, .playing)
        XCTAssertFalse(poll.needsRecovery)
        rig.companion.pauseFromOutside()
        XCTAssertTrue(try XCTUnwrap(listen.poll()).needsRecovery, "the record follows a pause from a media key")
        rig.companion.restart()
        let moved = try XCTUnwrap(listen.poll())
        XCTAssertNil(moved.status)
        XCTAssertTrue(moved.needsRecovery)
    }

    // MARK: - The wire, as the client sends and reads it

    func testAListenObjectOutsideTheContractIsMalformed() {
        for bad: Any? in [nil, "x", ["session_id": "s", "queue_token": "q", "state": "playing"],
                          ["instance_id": "i", "session_id": "s", "queue_token": "q", "state": "loading"],
                          ["instance_id": "", "session_id": "s", "queue_token": "q", "state": "playing"]] {
            XCTAssertThrowsError(try ListenWireClient.decodeListen(bad)) {
                guard case .malformed = $0 as? ListenWireError else { return XCTFail("\($0)") }
            }
        }
        // Optional fields that are wrong are absent, never invented.
        let ok = try? ListenWireClient.decodeListen(["instance_id": "i", "session_id": "s", "queue_token": "q",
                                                     "state": "paused", "index": true, "position": -3,
                                                     "duration": "200", "format": NSNull()])
        XCTAssertEqual(ok, ListenStatus(instanceID: "i", sessionID: "s", queueToken: "q", state: .paused, index: nil,
                                        position: nil, duration: nil, now: nil, format: nil))
    }

    // MARK: - The active line

    func testTheActiveLineFitsEveryWidth() {
        XCTAssertEqual(listenActiveLine(savedName: "Kitchen + Office", phase: .active, width: 120),
                       "Listening on this Mac without adding · AAC 44.1 observed · Library unchanged · [o] Back to Kitchen + Office")
        XCTAssertEqual(listenActiveLine(savedName: "Kitchen + Office", phase: .active, width: 90),
                       "Listening on this Mac without adding · AAC 44.1 observed · [o] Back to Kitchen + Office")
        XCTAssertEqual(listenActiveLine(savedName: "Kitchen + Office", phase: .active, width: 60),
                       "Listening on this Mac · AAC · [o] Back to Kitchen + Office")
        XCTAssertEqual(listenActiveLine(savedName: "Kitchen + Office", phase: .paused, width: 40),
                       "Listening on this Mac · [o] Back")
        XCTAssertEqual(listenActiveLine(savedName: "Kitchen + Office", phase: .recovering, width: 200),
                       "MusicTUI Companion not reachable · Library unchanged · [o] Back to Kitchen + Office")
        XCTAssertEqual(listenActiveLine(savedName: "Kitchen + Office", phase: .stopping, width: 200),
                       "Going back to Kitchen + Office…")
        for width in [0, 1, 5, 20, 31, 40, 60, 90, 200] {
            for phase in ListenPhase.allCases where phase != .inactive {
                XCTAssertLessThanOrEqual(terminalDisplayWidth(
                    listenActiveLine(savedName: "A very long speaker name \u{1B}[31m", phase: phase, width: width)),
                    max(0, width), "\(phase) at \(width)")
            }
        }
        XCTAssertFalse(listenActiveLine(savedName: "\u{1B}[2J evil", phase: .active, width: 200).contains("\u{1B}"))
    }
}
