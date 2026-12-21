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
        // plays, the record goes back to inactive, MusicTUI stays paused.
        let liar = ListenRig()
        liar.companion.servesListen = false
        assertAction("Update MusicTUI Companion to listen on this Mac.") {
            try liar.controller().start(ids: ["1"], title: "T")
        }
        XCTAssertNil(liar.record)
        XCTAssertTrue(liar.world.events.contains("restore:Kitchen + Office"))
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

    func testAnUnlicensedCompanionSaysItsSentenceAndNothingHolds() {
        let rig = ListenRig()
        rig.companion.licensed = false
        assertAction("trial has ended") { try rig.controller().start(ids: ["1"], title: "T") }
        XCTAssertNil(rig.record)
        XCTAssertFalse(rig.companion.isPlaying)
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

    func testAStartThatIsNotPlayingOurTokenIsStoppedAndAbandoned() {
        for wrongToken in [false, true] {
            let rig = ListenRig()
            if wrongToken { rig.companion.startAnswersWrongToken = true } else { rig.companion.startAnswersState = .paused }
            assertAction("didn't start") { try rig.controller().start(ids: ["1"], title: "T") }
            XCTAssertNil(rig.record)
            XCTAssertEqual(rig.companion.listenOps, ["listen.start", "listen.stop"])
            XCTAssertTrue(rig.world.events.contains("resumeRate"))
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
        XCTAssertEqual(outcome, .returned(to: "Kitchen + Office", route: .verified, note: nil))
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
        rig.world.restoreAnswer = .mismatch(found: ["Kitchen"])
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
        XCTAssertEqual(try listen.returnToSavedOutput(), .returned(to: "Kitchen + Office", route: .verified, note: nil))
    }

    /// B4: Return lets the fence go only on a confirmed stop or proven
    /// process absence. Another session playing is stopped too.
    func testReturnCompletesOnlyWhenCompanionIsProvenSilent() throws {
        // A failed connect with Companion provably gone (LaunchServices + no socket).
        do {
            let rig = ListenRig()
            let listen = rig.controller()
            try listen.start(ids: ["1"], title: "T")
            rig.companion.faults["listen.stop"] = .notRunning
            rig.world.companionAbsent = true
            XCTAssertEqual(try listen.returnToSavedOutput(), .returned(to: "Kitchen + Office", route: .verified, note: nil))
            XCTAssertNil(rig.record)
        }
        // A failed connect with Companion maybe still there: the fence holds.
        do {
            let rig = ListenRig()
            let listen = rig.controller()
            try listen.start(ids: ["1"], title: "T")
            rig.companion.faults["listen.stop"] = .notRunning
            assertAction("Couldn't confirm MusicTUI Companion stopped") { try listen.returnToSavedOutput() }
            XCTAssertNotNil(rig.record)
            XCTAssertFalse(rig.world.events.contains("restore:Kitchen + Office"))
        }
        // Another session plays: it is stopped and the stop confirmed.
        do {
            let rig = ListenRig()
            let listen = rig.controller()
            try listen.start(ids: ["1"], title: "T")
            rig.companion.replaceSessionElsewhere()
            XCTAssertEqual(try listen.returnToSavedOutput(), .returned(to: "Kitchen + Office", route: .verified, note: nil))
            XCTAssertFalse(rig.companion.isPlaying)
            XCTAssertEqual(Array(rig.companion.listenOps.suffix(2)), ["listen.stop", "listen.stop"])
            XCTAssertNil(rig.record)
        }
        // Ambiguous answers keep the fence: unlicensed, malformed, timed out.
        for fault: FakeListenCompanion.Fault in [.error(kind: "unlicensed", detail: "No."), .timedOut,
                                                 .error(kind: "refused", detail: "x")] {
            let rig = ListenRig()
            let listen = rig.controller()
            try listen.start(ids: ["1"], title: "T")
            rig.companion.faults["listen.stop"] = fault
            assertAction("Couldn't confirm") { try listen.returnToSavedOutput() }
            XCTAssertNotNil(rig.record, "\(fault)")
        }
        // Gemini I3: a Companion with no listen engine (unknown_op) cannot be
        // listening: Return is not trapped.
        do {
            let rig = ListenRig()
            let listen = rig.controller()
            try listen.start(ids: ["1"], title: "T")
            rig.companion.servesListen = false
            XCTAssertEqual(try listen.returnToSavedOutput(), .returned(to: "Kitchen + Office", route: .verified, note: nil))
        }
    }

    /// Companion serves stop while unlicensed, so Return confirms it.
    func testReturnOnAnUnlicensedCompanionStillConfirmsTheStop() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        try listen.start(ids: ["1"], title: "T")
        rig.companion.licensed = false
        XCTAssertEqual(try listen.returnToSavedOutput(), .returned(to: "Kitchen + Office", route: .verified, note: nil))
        XCTAssertFalse(rig.companion.isPlaying)
        XCTAssertNil(rig.record)
    }

    /// I1: Return pauses MusicTUI again and confirms it, before the speakers.
    func testReturnPausesMusicTUIAgainBeforeRestoringTheRoute() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        try listen.start(ids: ["1"], title: "T")
        rig.world.resumeMusicTUI()
        XCTAssertEqual(try listen.returnToSavedOutput(), .returned(to: "Kitchen + Office", route: .verified, note: nil))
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
        XCTAssertTrue(try l2.returnToSavedOutput().line.contains("Couldn't confirm MusicTUI paused."))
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
        XCTAssertTrue(line.contains("Your AirPlay speakers weren't restored"), line)
    }

    /// B4 on the unreadable path: Companion is asked what it has (a refusal
    /// carries it); whatever plays is stopped; only then is it reset.
    func testAnUnreadableRecordHoldsAndReturnResetsItOnlyOnceCompanionIsSilent() throws {
        // Companion idle: reset.
        do {
            let rig = ListenRig()
            try Data("not json".utf8).write(to: URL(fileURLWithPath: rig.store.path))
            let listen = rig.controller()
            XCTAssertTrue(listen.current.holds, "fail closed")
            assertAction("Couldn't read the listening record") { try listen.start(ids: ["1"], title: "T") }
            guard case .reset(let line) = try listen.returnToSavedOutput() else { return XCTFail() }
            XCTAssertTrue(line.contains("It was reset"), line)
            XCTAssertFalse(rig.store.read().holds)
            XCTAssertEqual(rig.companion.listenOps, ["listen.status"], "only the probe; nothing of the record is sent")
        }
        // Companion still playing: stopped, confirmed, then reset.
        do {
            let rig = ListenRig()
            _ = try ListenWireClient(path: "/x", transport: rig.companion.transport)
                .start(ids: ["1"], startIndex: 0, sessionID: "lost", queueToken: "lost-q", expect: nil)
            try Data("not json".utf8).write(to: URL(fileURLWithPath: rig.store.path))
            guard case .reset = try rig.controller().returnToSavedOutput() else { return XCTFail() }
            XCTAssertFalse(rig.companion.isPlaying)
        }
        // Companion not answering: NOT reset.
        do {
            let rig = ListenRig()
            try Data("not json".utf8).write(to: URL(fileURLWithPath: rig.store.path))
            rig.companion.faults["listen.status"] = .timedOut
            assertAction("It wasn't reset") { try rig.controller().returnToSavedOutput() }
            XCTAssertTrue(rig.store.read().holds)
        }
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

    /// A new process (the next TUI, or a CLI command) attaches to a record
    /// another process left at each phase.
    func testACrashAtEachPhaseIsRecoveredByTheNextProcess() throws {
        // active / paused: same instance and token: resumed as Companion says.
        for pause in [false, true] {
            let rig = ListenRig()
            try rig.controller("tui 1").start(ids: ["1"], title: "T")
            if pause { rig.companion.pauseFromOutside() }
            let next = rig.controller("tui 2")
            guard case .resumed(let record) = try next.recover() else { return XCTFail() }
            XCTAssertEqual(record.phase, pause ? .paused : .active)
            XCTAssertEqual(record.writer, "tui 2")
            XCTAssertTrue(rig.companion.listenOps.last == "listen.status")
        }

        // starting, Companion never got the start (crash before step 4).
        do {
            let rig = ListenRig()
            try rig.store.write(crashed(rig, phase: .starting, instance: nil))
            guard case .ended(let line) = try rig.controller().recover() else { return XCTFail() }
            XCTAssertTrue(line.contains("didn't start"), line)
            XCTAssertNil(rig.record)
            XCTAssertTrue(rig.world.events.contains("restore:Kitchen + Office"))
        }

        // starting, Companion did start it (crash between step 4 and 5).
        do {
            let rig = ListenRig()
            var record = crashed(rig, phase: .starting, instance: nil)
            _ = try ListenWireClient(path: "/x", transport: rig.companion.transport)
                .start(ids: ["1"], startIndex: 0, sessionID: record.sessionID, queueToken: record.queueToken, expect: nil)
            try rig.store.write(record)
            guard case .resumed(let now) = try rig.controller().recover() else { return XCTFail() }
            record = now
            XCTAssertEqual(record.phase, .active)
            XCTAssertEqual(record.instanceID, "inst-1")
        }

        // stopping (crash mid-Return): the Return is finished.
        do {
            let rig = ListenRig()
            let listen = rig.controller()
            try listen.start(ids: ["1"], title: "T")
            var record = try XCTUnwrap(rig.record)
            record.phase = .stopping
            try rig.store.write(record)
            guard case .ended(let line) = try rig.controller("cli 9").recover() else { return XCTFail() }
            XCTAssertTrue(line.contains("Back to Kitchen + Office"), line)
            XCTAssertFalse(rig.companion.isPlaying)
            XCTAssertNil(rig.record)
        }

        // recovering, Companion still unreachable: kept, said.
        do {
            let rig = ListenRig()
            try rig.controller().start(ids: ["1"], title: "T")
            rig.companion.faults["listen.status"] = .notRunning
            XCTAssertEqual(try rig.controller("cli 2").recover(), .unreachable(companionNotReachableLine))
            XCTAssertEqual(phases(rig), .recovering)
            XCTAssertTrue(rig.store.read().holds, "never cleared")
            // Then it answers with the same instance: resumed as it was.
            guard case .resumed(let record) = try rig.controller("cli 3").recover() else { return XCTFail() }
            XCTAssertEqual(record.phase, .active)
            XCTAssertNil(record.resumePhase)
        }

        // Companion crashed and relaunched: its stale_session carries the
        // current listen object, another instance with no session (null ids).
        do {
            let rig = ListenRig()
            try rig.controller().start(ids: ["1"], title: "T")
            rig.companion.restart()
            guard case .ended(let line) = try rig.controller("tui 2").recover() else { return XCTFail() }
            XCTAssertTrue(line.hasPrefix(listenCompanionRestartedLine), line)
            XCTAssertTrue(line.hasSuffix("Back to Kitchen + Office. MusicTUI is paused."), line)
            XCTAssertNil(rig.record)
            XCTAssertFalse(rig.world.musicTUIPlaying, "MusicTUI stays paused")
        }

        // A Companion that answers with ANOTHER instance id for our session
        // and token: it restarted.
        do {
            let rig = ListenRig()
            try rig.controller().start(ids: ["1"], title: "T")
            rig.companion.answerAsAnotherInstance = true
            guard case .ended(let line) = try rig.controller("tui 2").recover() else { return XCTFail() }
            XCTAssertTrue(line.hasPrefix("MusicTUI Companion restarted, so listening on this Mac ended."), line)
            XCTAssertNil(rig.record)
        }
    }

    /// What a session refusal's current `listen` object says (MusicTUI
    /// Companion carries one on stale_session and nothing_loaded).
    func testASessionRefusalSaysWhetherCompanionRestartedOrAnotherSessionTookOver() throws {
        // A different instance: restarted.
        let restarted = ListenRig()
        try restarted.controller().start(ids: ["1"], title: "T")
        restarted.companion.restart()
        assertAction(listenCompanionRestartedLine) { try restarted.controller("cli 2").transport(.next) }
        XCTAssertNil(restarted.record)
        XCTAssertTrue(restarted.world.events.contains("restore:Kitchen + Office"))

        // The same instance, another session: it took over.
        let taken = ListenRig()
        try taken.controller().start(ids: ["1"], title: "T")
        taken.companion.replaceSessionElsewhere()
        assertAction(listenAnotherSessionLine) { try taken.controller("cli 2").transport(.pause) }
        XCTAssertNil(taken.record)

        // No listen object (an older Companion): nothing proves it silent, so
        // the fence holds...
        let older = ListenRig()
        try older.controller().start(ids: ["1"], title: "T")
        older.companion.refusalCarriesListen = false
        older.companion.restart()
        assertAction("didn't say what it has instead") { try older.controller("cli 2").transport(.next) }
        XCTAssertNotNil(older.record)
        // ...until Companion is provably gone: the neutral line.
        older.world.companionAbsent = true
        guard case .ended(let line) = try older.controller("cli 3").recover() else { return XCTFail() }
        XCTAssertTrue(line.hasPrefix(listenSessionGoneLine), line)
        XCTAssertNil(older.record)
    }

    /// `nothing_loaded` for OUR session (its queue stopped): the session is
    /// kept, paused, and the line says so.
    func testNothingLoadedForOurSessionKeepsItPaused() throws {
        let rig = ListenRig()
        let listen = rig.controller()
        try listen.start(ids: ["1"], title: "T")
        let record = try XCTUnwrap(rig.record)
        _ = try ListenWireClient(path: "/x", transport: rig.companion.transport)
            .send(.stop, sessionID: record.sessionID, queueToken: record.queueToken)
        assertAction("Nothing is playing on this Mac.") { try listen.transport(.next) }
        XCTAssertEqual(rig.record?.phase, .paused, "a stopped queue is a paused session, never cleared")
        XCTAssertFalse(rig.world.events.contains("restore:Kitchen + Office"))
    }

    private func crashed(_ rig: ListenRig, phase: ListenPhase, instance: String?) -> ListenSessionRecord {
        ListenSessionRecord(fence: 5, phase: phase, sessionID: "s-crash", instanceID: instance, queueToken: "t-crash",
                            savedRoute: rig.world.route, title: "T", ids: ["1"], resumePhase: nil, writer: "tui 0",
                            updatedAt: Date())
    }

    // MARK: - Supersession across processes

    /// The CLI starts; the TUI attaches and replaces the queue; the CLI's next
    /// command uses the record's (new) token; the CLI returns; the TUI's next
    /// key finds nothing to listen to.
    func testSupersessionTUIOverCLIAndBack() throws {
        let rig = ListenRig()
        let cli = rig.controller("cli 1")
        let tui = rig.controller("tui 2")
        guard case .started(let first, _) = try cli.start(ids: ["1"], title: "One") else { return XCTFail() }
        guard case .resumed = try tui.recover() else { return XCTFail() }
        XCTAssertNotNil(tui.activeLine(width: 80))

        guard case .replaced(let second, _) = try tui.start(ids: ["7", "8"], title: "Two") else { return XCTFail() }
        XCTAssertEqual(second.sessionID, first.sessionID, "the same session")
        XCTAssertNotEqual(second.queueToken, first.queueToken, "a new queue token")
        XCTAssertEqual(second.savedRoute, first.savedRoute, "the ORIGINAL saved route")
        XCTAssertGreaterThan(second.fence, first.fence)
        XCTAssertEqual(rig.world.events.filter { $0 == "pause" }.count, 1, "no second pause, no second route read")

        // The old token is stale at Companion; the CLI reads the record and
        // uses the new one.
        XCTAssertThrowsError(try ListenWireClient(path: "/x", transport: rig.companion.transport)
            .send(.pause, sessionID: first.sessionID, queueToken: first.queueToken)) {
            guard case .staleSession = $0 as? ListenWireError else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(try cli.transport(.pause).queueToken, second.queueToken)

        XCTAssertEqual(try cli.returnToSavedOutput(), .returned(to: "Kitchen + Office", route: .verified, note: nil))
        assertAction(notListeningOnMacLine) { try tui.transport(.resume) }
        XCTAssertNil(tui.activeLine(width: 80))
        XCTAssertEqual(try tui.returnToSavedOutput(), .notListening)
    }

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

    func testTheWireMatchesTheContract() throws {
        let companion = FakeListenCompanion()
        let client = ListenWireClient(path: "/x", transport: companion.transport)
        XCTAssertEqual(try client.capabilities(), [listenMacCapability, "slice.status"])
        let status = try client.start(ids: ["5"], startIndex: 0, sessionID: "s", queueToken: "q", expect: nil)
        XCTAssertEqual(status, ListenStatus(instanceID: "inst-1", sessionID: "s", queueToken: "q", state: .playing,
                                            index: 0, position: 0, duration: 200,
                                            now: ListenNowItem(id: "5", title: "Song 5", artist: "Artist"),
                                            format: listenFormatAACObserved))
        let seek = companion.requests.count
        _ = try client.seek(toSeconds: 12.5, sessionID: "s", queueToken: "q")
        XCTAssertEqual(companion.requests[seek]["seconds"] as? Double, 12.5)
        XCTAssertEqual(Set(companion.requests[seek].keys), ["op", "session_id", "queue_token", "seconds"])
        for op in ListenTransportOp.allCases {
            _ = try client.send(op, sessionID: "s", queueToken: "q")
            XCTAssertEqual(companion.requests.last?["op"] as? String, "listen.\(op.rawValue)")
            XCTAssertEqual(Set(companion.requests.last?.keys.map { $0 } ?? []), ["op", "session_id", "queue_token"])
        }

        // Error kinds, by kind.
        companion.faults["listen.pause"] = .error(kind: "unknown_op", detail: "x")
        XCTAssertThrowsError(try client.send(.pause, sessionID: "s", queueToken: "q")) {
            XCTAssertEqual($0 as? ListenWireError, .notOffered)
            XCTAssertEqual(($0 as? ListenWireError)?.message, "Update MusicTUI Companion to listen on this Mac.")
        }
        companion.faults["listen.pause"] = .error(kind: "unlicensed", detail: "Buy it.")
        XCTAssertThrowsError(try client.send(.pause, sessionID: "s", queueToken: "q")) {
            XCTAssertEqual($0 as? ListenWireError, .unlicensed("Buy it."))
        }
        XCTAssertThrowsError(try client.send(.pause, sessionID: "other", queueToken: "q")) {
            guard case .staleSession(_, let current?) = $0 as? ListenWireError else { return XCTFail("\($0)") }
            XCTAssertEqual(current.sessionID, "s", "the refusal names Companion's current session")
            XCTAssertEqual(current.instanceID, "inst-1")
        }
        // A refused session op from a Companion with no session: null ids read
        // as empty, the instance still read.
        let fresh = FakeListenCompanion()
        fresh.restart()
        XCTAssertThrowsError(try ListenWireClient(path: "/x", transport: fresh.transport)
            .send(.next, sessionID: "s", queueToken: "q")) {
            guard case .staleSession(_, let current?) = $0 as? ListenWireError else { return XCTFail("\($0)") }
            XCTAssertEqual(current.instanceID, "inst-2")
            XCTAssertEqual(current.sessionID, "")
        }
        // nothing_loaded carries it too.
        _ = try client.send(.stop, sessionID: "s", queueToken: "q")
        XCTAssertThrowsError(try client.send(.resume, sessionID: "s", queueToken: "q")) {
            guard case .nothingLoaded(_, let current?) = $0 as? ListenWireError else { return XCTFail("\($0)") }
            XCTAssertEqual(current.state, .stopped)
        }
        _ = try client.start(ids: ["5"], startIndex: 0, sessionID: "s", queueToken: "q", expect: nil)
        companion.faults["listen.status"] = .notRunning
        XCTAssertThrowsError(try client.send(.status, sessionID: "s", queueToken: "q")) {
            XCTAssertEqual($0 as? ListenWireError, .notRunning)
        }
        companion.faults["listen.status"] = .timedOut
        XCTAssertThrowsError(try client.send(.status, sessionID: "s", queueToken: "q")) {
            guard case .unreachable = $0 as? ListenWireError else { return XCTFail("\($0)") }
        }
    }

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
