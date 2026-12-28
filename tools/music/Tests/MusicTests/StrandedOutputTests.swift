// tools/music/Tests/MusicTests/StrandedOutputTests.swift
//
// An iPhone or iPad SpanDAC that cannot be reached must not strand the Output
// tab. Enter on another output refuses and the tab ASKS "Can't reach <device>.
// It may still be playing. Leave it and use <target>?"; y leaves, n or Esc
// stays. Only for a SpanDAC on the network; the Mac's own SpanDAC keeps the
// strict rule. Injected fakes only: no socket, no keychain, no ~/.config/music.
import XCTest
@testable import music

final class StrandedOutputTests: XCTestCase {

    private let ipad = "D2C4A6E8-1B3D-4F5A-8C7E-9A0B2C4D6E8F"
    private let other = "6B1F3C2E-8D4A-4F0B-9C7E-2A5D1E0F3B91"
    private let third = "A1B2C3D4-0000-4000-8000-000000000003"
    private var dir: String!

    override func setUp() {
        dir = NSTemporaryDirectory() + "stranded-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }
    override func tearDown() {
        chmod(dir, 0o755)
        try? FileManager.default.removeItem(atPath: dir)
    }

    private enum Device { case noAnswer(SpanDACLinkFailure), playing, paused, noAccess(String, playback: String) }

    /// What the outgoing device does, changeable between presses.
    private final class Wire {
        private let lock = NSLock()
        private var _device: Device = .noAnswer(.noAnswer)
        private var _stop: Device?
        private var _hold = false
        private var _macDown = false
        private var _afterPause: Device?
        private var _pauses = 0
        private var _macReply: String?
        var device: Device { get { lock.lock(); defer { lock.unlock() }; return _device }
                             set { lock.lock(); _device = newValue; lock.unlock() } }
        /// When set, `slice.stop` answers this (a refusal, unless silent) instead of `device`.
        var stopAnswer: Device? { get { lock.lock(); defer { lock.unlock() }; return _stop }
                                  set { lock.lock(); _stop = newValue; lock.unlock() } }
        /// When set, the device becomes this once it has taken a pause.
        var afterPause: Device? { get { lock.lock(); defer { lock.unlock() }; return _afterPause }
                                  set { lock.lock(); _afterPause = newValue; lock.unlock() } }
        /// Pause commands sent to the iPhone.
        var pauses: Int { lock.lock(); defer { lock.unlock() }; return _pauses }
        func sawPause() {
            lock.lock(); defer { lock.unlock() }
            _pauses += 1
            if let next = _afterPause { _device = next }
        }
        /// While true every request to the iPhone waits: a response in flight.
        var hold: Bool { get { lock.lock(); defer { lock.unlock() }; return _hold }
                         set { lock.lock(); _hold = newValue; lock.unlock() } }
        var macDown: Bool { get { lock.lock(); defer { lock.unlock() }; return _macDown }
                            set { lock.lock(); _macDown = newValue; lock.unlock() } }
        var macReply: String? { get { lock.lock(); defer { lock.unlock() }; return _macReply }
                                set { lock.lock(); _macReply = newValue; lock.unlock() } }
    }

    private final class Finished {
        private let lock = NSLock()
        private var _count = 0
        var count: Int { lock.lock(); defer { lock.unlock() }; return _count }
        func bump() { lock.lock(); _count += 1; lock.unlock() }
    }

    private func reply(_ playback: String) -> String {
        #"{"ok":true,"status":{"playback":"\#(playback)","authorization":"authorized","contract":3,"capabilities":[]}}"#
    }

    private func respond(_ d: Device) throws -> String {
        switch d {
        case .noAnswer(let why): throw SourceAppError.link(why)
        case .playing: return reply("playing")
        case .paused: return reply("paused")
        case .noAccess(let word, let playback):
            return #"{"ok":true,"status":{"playback":"\#(playback)","authorization":"\#(word)","contract":3,"capabilities":[]}}"#
        }
    }

    /// A device without Apple Music access answers a status read and refuses
    /// every command, as Companion does.
    private func respond(_ d: Device, to line: String) throws -> String {
        if case .noAccess = d, !line.contains("slice.status") {
            return #"{"ok":false,"error":{"kind":"unauthorized","detail":"not authorized"}}"#
        }
        return try respond(d)
    }

    private var fake: FakeSpanDACOutputs!

    private func rig(mode: PlaybackMode, wire: Wire, phone: String = "iPhone", listed: Bool = true,
                     speakers: Int = 0) -> (SpeakersScene, StatusStore, Finished) {
        let status = StatusStore()
        // The selected output always has a row; a forgotten device that isn't
        // on the network carries only the app's name (`spandacOutputRows`).
        fake = FakeSpanDACOutputs([listed ? spandacRow(ipad, phone, .ready)
                                          : spandacRow(ipad, companionName, .unreachable("not found on this network"), paired: false)]
                                  + [spandacRow(other, "Kitchen iPad", .ready),
                                     spandacRow(third, "New iPad", .notPaired(pairable: true), paired: false)])
        let s = makeOutputTabScene(
            dir: dir, mode: mode, spandac: fake,
            speakers: (0..<speakers).map { ["name": "Speaker \($0)", "selected": false, "volume": 50] },
            status: status,
            macReply: { [self] in
                if wire.macDown { throw SourceAppError.notRunning }
                return wire.macReply ?? reply("idle")
            },
            network: { [self] id in
                SourceAppClient(path: "/fake", transport: { [self] _, line in
                    if id != ipad { return reply("paused") }
                    while wire.hold { usleep(1_000) }
                    if line.contains("slice.pause") { defer { wire.sawPause() }; return try respond(wire.device, to: line) }
                    if line.contains("slice.stop"), let stop = wire.stopAnswer {
                        if case .noAnswer = stop { return try respond(stop) }
                        return #"{"ok":false,"error":"nope","detail":"stop refused"}"#
                    }
                    return try respond(wire.device, to: line)
                })
            },
            outputLock: OutputLock(path: dir + "/mode.json.lock"))
        settleOutputTab(s, speakers: speakers)
        let finished = Finished()
        s.selectModeFinishedForTest = { finished.bump() }
        return (s, status, finished)
    }

    private func wait(_ finished: Finished, count: Int) {
        let deadline = Date().addingTimeInterval(10)
        while finished.count < count && Date() < deadline { usleep(5_000) }
        XCTAssertGreaterThanOrEqual(finished.count, count, "the switch never finished")
    }

    private func move(_ s: SpeakersScene, to row: OutputTabRow) {
        _ = s.handle(.home)
        guard let i = s.displayRowsForTest.firstIndex(of: row) else { return XCTFail("no row \(row)") }
        for _ in 0..<i { _ = s.handle(.down) }
    }

    /// Enter on a row, and the wait for its switch attempt to finish.
    private func enter(_ s: SpeakersScene, on row: OutputTabRow, _ finished: Finished) {
        let before = finished.count
        move(s, to: row)
        _ = s.handle(.enter)
        wait(finished, count: before + 1)
    }

    /// Main-loop ticks until the condition holds (the inbox drains in `tick`).
    @discardableResult
    private func tick(_ s: SpeakersScene, until condition: () -> Bool = { true }) -> Bool {
        let deadline = Date().addingTimeInterval(3)
        repeat {
            _ = s.tick(snapshot: outputTabSnapshot())
            if condition() { return true }
            usleep(5_000)
        } while Date() < deadline
        return false
    }

    /// Enter on a row; the attempt finishes; the question arrives.
    private func ask(_ s: SpeakersScene, on row: OutputTabRow, _ finished: Finished) {
        enter(s, on: row, finished)
        XCTAssertTrue(tick(s) { s.askingLeaveForTest }, "the question never arrived")
    }

    private func answer(_ s: SpeakersScene, _ key: KeyPress, _ finished: Finished) {
        let before = finished.count
        _ = s.handle(key)
        wait(finished, count: before + 1)
    }

    private func mode() -> PlaybackMode { PlaybackModeStore(path: dir + "/mode.json").mode() }
    private func said(_ status: StatusStore) -> String? { status.current()?.text }
    private func screen(_ s: SpeakersScene, width: Int = 100) -> [String] {
        screenText(s.render(frame: shellLayout(width: width, height: 30), snapshot: outputTabSnapshot()),
                   width: width, height: 30)
    }

    private let today = "Couldn't confirm \(companionName) paused; still using it"
    private let strictMac = "Couldn't confirm \(companionName) on this Mac paused; still using it"
    private let reminder = "iPhone may still be playing. Now using \(companionName) on Kitchen iPad."
    private let keys = "y Yes  n No"

    // MARK: - The question

    func testASilentNetworkOutputAsksInsteadOfSwitchingOrToasting() {
        let (s, status, finished) = rig(mode: .networkSource(ipad), wire: Wire())
        let epoch = s.routingForTest.epoch
        ask(s, on: .spandac(other), finished)
        XCTAssertEqual(mode(), .networkSource(ipad))
        XCTAssertEqual(s.routingForTest.epoch, epoch)
        XCTAssertNil(status.current(), "a toast would claim something the question does not")
        XCTAssertEqual(s.footerHint, keys)
        let shown = screen(s).joined(separator: " ").split(separator: " ").joined(separator: " ")
        XCTAssertTrue(shown.contains("Can't reach iPhone. It may still be playing. Leave it and use Kitchen iPad? y Yes n No"), shown)
    }

    func testYLeavesAndTheStatusLineKeepsTheReminder() {
        let (s, status, finished) = rig(mode: .networkSource(ipad), wire: Wire())
        let epoch = s.routingForTest.epoch
        ask(s, on: .spandac(other), finished)
        answer(s, .char("y"), finished)
        XCTAssertEqual(mode(), .networkSource(other))
        XCTAssertEqual(s.routingForTest.epoch, epoch + 1)
        XCTAssertEqual(said(status), reminder)
        XCTAssertFalse(s.askingLeaveForTest)
    }

    func testNAndEscapeStayAndCloseTheQuestion() {
        for key in [KeyPress.char("n"), .char("N"), .escape] {
            let (s, _, finished) = rig(mode: .networkSource(ipad), wire: Wire())
            ask(s, on: .spandac(other), finished)
            let before = finished.count
            XCTAssertEqual(s.handle(key), .redraw)
            XCTAssertFalse(s.askingLeaveForTest)
            XCTAssertEqual(finished.count, before, "no switch attempt")
            XCTAssertEqual(mode(), .networkSource(ipad))
        }
    }

    func testEveryOtherKeyIsIgnoredWhileAsking() {
        let (s, _, finished) = rig(mode: .networkSource(ipad), wire: Wire())
        ask(s, on: .spandac(other), finished)
        let before = finished.count
        for key in [KeyPress.enter, .down, .up, .char("e"), .space] {
            XCTAssertEqual(s.handle(key), .none, "\(key)")
        }
        XCTAssertTrue(s.askingLeaveForTest)
        XCTAssertEqual(finished.count, before)
        XCTAssertEqual(mode(), .networkSource(ipad))
    }

    func testTwoQueuedEntersNeverSwitchWithoutAY() {
        let wire = Wire()
        let (s, _, finished) = rig(mode: .networkSource(ipad), wire: wire)
        wire.hold = true
        move(s, to: .spandac(other))
        _ = s.handle(.enter)
        _ = s.handle(.enter)
        wire.hold = false
        wait(finished, count: 2)
        XCTAssertEqual(mode(), .networkSource(ipad))
        XCTAssertTrue(tick(s) { s.askingLeaveForTest })
    }

    func testAKeyPressedWhileTheFirstAttemptIsPendingDropsItsQuestion() {
        let wire = Wire()
        let (s, _, finished) = rig(mode: .networkSource(ipad), wire: wire)
        wire.hold = true
        move(s, to: .spandac(other))
        _ = s.handle(.enter)
        _ = s.handle(.char("z"))
        wire.hold = false
        wait(finished, count: 1)
        tick(s)
        XCTAssertFalse(s.askingLeaveForTest, "the person did something since that Enter")
        XCTAssertEqual(mode(), .networkSource(ipad))
    }

    func testALeaveAndReEntryBeforeTheReplyDropsTheQuestion() {
        let wire = Wire()
        let (s, _, finished) = rig(mode: .networkSource(ipad), wire: wire)
        wire.hold = true
        move(s, to: .spandac(other))
        _ = s.handle(.enter)
        s.resignedActive()
        s.becameActive()
        wire.hold = false
        wait(finished, count: 1)
        tick(s)
        XCTAssertFalse(s.askingLeaveForTest, "a different visit to the tab")
        XCTAssertEqual(mode(), .networkSource(ipad))
    }

    func testTheQuestionStaysInViewWithTheCursorOnTheBottomRow() {
        let (s, _, finished) = rig(mode: .networkSource(ipad), wire: Wire(), speakers: 8)
        ask(s, on: .speaker(7), finished)
        let frame = shellLayout(width: 100, height: 14)
        let lines = screenText(s.render(frame: frame, snapshot: outputTabSnapshot()), width: 100, height: 14)
        let shown = lines.joined(separator: " ").split(separator: " ").joined(separator: " ")
        XCTAssertTrue(shown.contains("may still be playing"), lines.joined(separator: "\n"))
        XCTAssertTrue(shown.contains("y Yes n No"), lines.joined(separator: "\n"))
    }

    func testAQuestionForATabThatIsNoLongerShowingIsDropped() {
        let wire = Wire()
        let (s, _, finished) = rig(mode: .networkSource(ipad), wire: wire)
        wire.hold = true
        move(s, to: .spandac(other))
        _ = s.handle(.enter)
        s.resignedActive()
        wire.hold = false
        wait(finished, count: 1)
        tick(s)
        XCTAssertFalse(s.askingLeaveForTest)
    }

    // MARK: - The y attempt is strict about anything that changed

    func testAnEpochChangeBetweenTheQuestionAndYIsTheStrictResult() throws {
        let (s, status, finished) = rig(mode: .networkSource(ipad), wire: Wire())
        ask(s, on: .spandac(other), finished)
        // Away and back: the same mode, two epochs later.
        _ = try s.routingForTest.switchMode(to: .networkSource(other), readiness: { .ready },
                                            pauseOutgoing: { _ in true }, dropQueue: { _ in })
        _ = try s.routingForTest.switchMode(to: .networkSource(ipad), readiness: { .ready },
                                            pauseOutgoing: { _ in true }, dropQueue: { _ in })
        answer(s, .char("y"), finished)
        XCTAssertEqual(mode(), .networkSource(ipad), "no unconfirmed leave")
        XCTAssertNotEqual(said(status), reminder)
    }

    func testAModeChangedByAnotherProcessBetweenTheQuestionAndYDoesNotLeave() {
        let (s, status, finished) = rig(mode: .networkSource(ipad), wire: Wire())
        ask(s, on: .spandac(other), finished)
        PlaybackModeStore(path: dir + "/mode.json").set(.musicApp)
        answer(s, .char("y"), finished)
        XCTAssertEqual(said(status), "Output was changed by another MusicTUI process; nothing was switched.")
        XCTAssertEqual(mode(), .musicApp, "we did not write over the other process's choice")
    }

    func testADeviceThatAnswersPlayingOnTheYAttemptIsRefusedAsToday() {
        let wire = Wire()
        let (s, status, finished) = rig(mode: .networkSource(ipad), wire: wire)
        ask(s, on: .spandac(other), finished)
        wire.device = .playing
        answer(s, .char("y"), finished)
        XCTAssertEqual(mode(), .networkSource(ipad))
        XCTAssertEqual(said(status), today)
        XCTAssertFalse(s.askingLeaveForTest)
    }

    func testADeviceThatAnswersPausedOnTheYAttemptSwitchesNormally() {
        let wire = Wire()
        let (s, status, finished) = rig(mode: .networkSource(ipad), wire: wire)
        ask(s, on: .spandac(other), finished)
        wire.device = .paused
        answer(s, .char("y"), finished)
        XCTAssertEqual(mode(), .networkSource(other))
        XCTAssertEqual(said(status), "Output: \(companionName) \u{00B7} Kitchen iPad")
    }

    // MARK: - What counts as no answer

    func testEveryNoAnswerKindAsksAndAWrongKeyOrOldBuildNeverDoes() {
        for why in [SpanDACLinkFailure.noAnswer, .asleep, .notFound, .localNetworkDenied] {
            let wire = Wire(); wire.device = .noAnswer(why)
            let (s, _, finished) = rig(mode: .networkSource(ipad), wire: wire)
            ask(s, on: .spandac(other), finished)
            XCTAssertEqual(mode(), .networkSource(ipad), "\(why)")
            try? FileManager.default.removeItem(atPath: dir + "/mode.json")
        }
        for why in [SpanDACLinkFailure.refused(-9858), .refused(-9820), .refused(-9846), .unsafeCipher] {
            let wire = Wire(); wire.device = .noAnswer(why)
            let (s, status, finished) = rig(mode: .networkSource(ipad), wire: wire)
            enter(s, on: .spandac(other), finished)
            tick(s)
            XCTAssertFalse(s.askingLeaveForTest, "\(why)")
            XCTAssertEqual(said(status), today, "\(why)")
            XCTAssertEqual(mode(), .networkSource(ipad), "\(why)")
        }
    }

    func testASilentMacSpanDACKeepsTheStrictRuleAndNeverAsks() {
        let wire = Wire()
        let (s, status, finished) = rig(mode: .source, wire: wire)
        wire.macDown = true
        enter(s, on: .spandac(other), finished)
        tick(s)
        XCTAssertFalse(s.askingLeaveForTest)
        XCTAssertEqual(mode(), .source)
        XCTAssertEqual(said(status), strictMac)
    }

    // MARK: - An unconfirmed leave

    func testASilentStopAfterASilentPauseIsIgnored() {
        let wire = Wire(); wire.stopAnswer = .noAnswer(.asleep)
        let (s, _, finished) = rig(mode: .networkSource(ipad), wire: wire)
        ask(s, on: .spandac(other), finished)
        answer(s, .char("y"), finished)
        XCTAssertEqual(mode(), .networkSource(other))
    }

    func testAStopThatAnswersARefusalIsTodaysQueueRefusal() {
        let wire = Wire()
        let (s, status, finished) = rig(mode: .networkSource(ipad), wire: wire)
        ask(s, on: .spandac(other), finished)
        wire.stopAnswer = .paused      // any answer that is a refusal, not silence
        answer(s, .char("y"), finished)
        XCTAssertEqual(mode(), .networkSource(ipad))
        XCTAssertEqual(said(status), "Couldn't clear \(companionName)'s queue; still using it")
    }

    func testASaveFailureAfterAnUnconfirmedLeaveDoesNotClaimTheQueueWasCleared() {
        let (s, status, finished) = rig(mode: .networkSource(ipad), wire: Wire())
        ask(s, on: .spandac(other), finished)
        chmod(dir, 0o555)      // the atomic write of mode.json fails
        answer(s, .char("y"), finished)
        XCTAssertEqual(said(status),
                       "Couldn't save the playback mode; still using \(companionName) on iPhone, which could not be reached.")
        XCTAssertEqual(mode(), .networkSource(ipad))
    }

    func testLeavingForMusicTUIKeepsBothTheReminderAndTheMacSoundNotice() {
        let wire = Wire()
        wire.macReply = #"{"ok":true,"status":{"playback":"idle","authorization":"authorized","contract":3,"capabilities":[],"output":{"dac":"connected","name":"SSL 2+"}}}"#
        let (s, status, finished) = rig(mode: .networkSource(ipad), wire: wire)
        ask(s, on: .musicApp, finished)
        answer(s, .char("y"), finished)
        XCTAssertEqual(mode(), .musicApp)
        XCTAssertEqual(said(status), "iPhone may still be playing. Now using \(musicTUIOutputName). "
                       + "Mac sound still on DAC; check Sound settings (SSL 2+).")
    }

    // MARK: - The Mac row's question completes the Mac route on y (2026-11-16 live check)

    /// Choosing the Mac SpanDAC row while the output is an unreachable iPhone
    /// asks the same question; y must finish the SELECTION the person made (the
    /// route on, useDAC, rate follow), exactly as a direct Mac-row choice does.
    /// Live, y switched to the plain MusicTUI output and left the route off.
    func testYOnTheMacRowQuestionTurnsTheMacRouteOnLikeADirectChoice() {
        let (s, _, finished) = rig(mode: .networkSource(ipad), wire: Wire())
        var followed = 0
        s.onMacRateFollowWanted = { followed += 1 }
        ask(s, on: .spandacMac, finished)
        XCTAssertEqual(mode(), .networkSource(ipad), "the question must not switch anything")
        XCTAssertFalse(s.macDACRouteOn)
        answer(s, .char("y"), finished)
        XCTAssertEqual(mode(), .musicApp)
        XCTAssertTrue(s.macDACRouteOn, "y left the Mac route off")
        XCTAssertTrue(s.macRateFollowWanted)
        XCTAssertEqual(followed, 1)
        XCTAssertTrue(MacRouteStore(beside: PlaybackModeStore(path: dir + "/mode.json")).isOn, "mac-route.json was not written")
    }

    /// The plain MusicTUI row's question keeps what it always did: y leaves the
    /// route off.
    func testYOnThePlainMusicTUIQuestionLeavesTheRouteOff() {
        let (s, _, finished) = rig(mode: .networkSource(ipad), wire: Wire())
        ask(s, on: .musicApp, finished)
        answer(s, .char("y"), finished)
        XCTAssertEqual(mode(), .musicApp)
        XCTAssertFalse(s.macDACRouteOn)
    }

    // MARK: - Drawn at the narrowest width, wrapped, nothing cut

    func testTheQuestionWrapsAtANarrowWidthKeepingTheRiskAndTheKeys() {
        let (s, _, finished) = rig(mode: .networkSource(ipad), wire: Wire(),
                                   phone: "Anthony's long-named iPhone 17 Pro Max in the studio")
        ask(s, on: .spandac(other), finished)
        let lines = screen(s, width: 40)
        let shown = lines.joined(separator: " ").split(separator: " ").joined(separator: " ")
        XCTAssertTrue(shown.contains("may still be playing"), lines.joined(separator: "\n"))
        XCTAssertTrue(shown.contains("y Yes n No"), lines.joined(separator: "\n"))
        XCTAssertTrue(shown.contains("Kitchen iPad?"), lines.joined(separator: "\n"))
    }

    // MARK: - No longer paired, or without Apple Music access

    private func prose(_ s: SpeakersScene) -> String {
        screen(s, width: 200).joined(separator: " ").split(separator: " ").joined(separator: " ")
    }

    func testAForgottenPhoneAsksAndYLeaves() {
        for why in [SpanDACLinkFailure.notPaired, .forgotten, .refused(-9864)] {
            let wire = Wire(); wire.device = .noAnswer(why)
            let (s, status, finished) = rig(mode: .networkSource(ipad), wire: wire)
            ask(s, on: .musicApp, finished)
            XCTAssertTrue(prose(s).contains("This Mac is no longer paired with iPhone. It may still be playing. "
                                            + "Leave it and use \(musicTUIOutputName)? y Yes n No"), prose(s))
            XCTAssertNil(status.current())
            XCTAssertEqual(mode(), .networkSource(ipad), "\(why)")
            answer(s, .char("y"), finished)
            XCTAssertEqual(mode(), .musicApp, "\(why)")
            XCTAssertEqual(said(status), "iPhone may still be playing. Now using \(musicTUIOutputName).")
            try? FileManager.default.removeItem(atPath: dir + "/mode.json")
        }
    }

    func testAForgottenPhoneThatIsNoLongerListedIsThatDevice() {
        let wire = Wire(); wire.device = .noAnswer(.notPaired)
        let (s, status, finished) = rig(mode: .networkSource(ipad), wire: wire, listed: false)
        ask(s, on: .musicApp, finished)
        XCTAssertTrue(prose(s).contains("This Mac is no longer paired with that device. It may"), prose(s))
        answer(s, .char("y"), finished)
        XCTAssertEqual(said(status), "That device may still be playing. Now using \(musicTUIOutputName).")
    }

    /// Playing or not: without access the phone cannot clear its queue either.
    func testAPhoneWithoutAppleMusicAccessAsksAndYLeaves() {
        for word in ["denied", "restricted", "not_determined"] {
            for playback in ["playing", "paused", "idle"] {
                let wire = Wire(); wire.device = .noAccess(word, playback: playback)
                let (s, status, finished) = rig(mode: .networkSource(ipad), wire: wire)
                ask(s, on: .spandac(other), finished)
                XCTAssertTrue(prose(s).contains("Apple Music access is off on iPhone, so MusicTUI can't stop it. "
                                                + "It may still be playing. Leave it and use Kitchen iPad? y Yes n No"), prose(s))
                XCTAssertEqual(mode(), .networkSource(ipad))
                answer(s, .char("y"), finished)
                XCTAssertEqual(mode(), .networkSource(other), "\(word) \(playback)")
                XCTAssertEqual(said(status), reminder)
                try? FileManager.default.removeItem(atPath: dir + "/mode.json")
            }
        }
    }

    func testAnUnknownAccessWordKeepsTheStrictRule() {
        let wire = Wire(); wire.device = .noAccess("something new", playback: "playing")
        let (s, status, finished) = rig(mode: .networkSource(ipad), wire: wire)
        enter(s, on: .spandac(other), finished)
        tick(s)
        XCTAssertFalse(s.askingLeaveForTest)
        XCTAssertEqual(said(status), today)
        XCTAssertEqual(mode(), .networkSource(ipad))
    }

    /// The question comes before anything is sent, so "n" has changed nothing
    /// on the phone either.
    func testNothingIsSentToThePhoneBeforeTheQuestion() {
        for device in [Device.noAnswer(.asleep), .noAnswer(.notPaired), .noAccess("denied", playback: "playing")] {
            let wire = Wire(); wire.device = device
            let (s, _, finished) = rig(mode: .networkSource(ipad), wire: wire)
            ask(s, on: .spandac(other), finished)
            _ = s.handle(.char("n"))
            XCTAssertEqual(wire.pauses, 0)
        }
    }

    /// It answered, took the pause and then went silent: the question says that
    /// it may be paused.
    func testAPhoneLostAfterThePauseSaysItMayBePaused() {
        let wire = Wire(); wire.device = .playing; wire.afterPause = .noAnswer(.noAnswer)
        let (s, _, finished) = rig(mode: .networkSource(ipad), wire: wire)
        ask(s, on: .spandac(other), finished)
        XCTAssertEqual(wire.pauses, 1)
        XCTAssertTrue(prose(s).contains("Can't reach iPhone. It may be paused or still playing. Leave it and use Kitchen iPad?"), prose(s))
        _ = s.handle(.char("n"))
        XCTAssertEqual(mode(), .networkSource(ipad))
    }

    /// Access was off when it was left and a refused stop has another cause:
    /// kept only while its own status still says access is off.
    func testAnotherStopRefusalCountsOnlyWhileAccessIsStillOff() {
        for (later, leaves) in [(Device.noAccess("denied", playback: "playing"), true), (.playing, false)] {
            let wire = Wire(); wire.device = .noAccess("denied", playback: "playing")
            let control = SourceAppClient(path: "/fake", transport: { [self] _, line in
                if line.contains("slice.stop") {
                    wire.device = later
                    return #"{"ok":false,"error":{"kind":"bad_request","detail":"refused"}}"#
                }
                return try respond(wire.device, to: line)
            }).control
            let phone = NetworkLeave(leaving: true)
            XCTAssertEqual(try? phone.pause(control), true)
            XCTAssertEqual(phone.leftFor, .noMusicAccess)
            if leaves { XCTAssertNoThrow(try phone.stop(control)) } else { XCTAssertThrowsError(try phone.stop(control)) }
        }
    }

    /// The reminder is readable where the footer is short.
    func testTheReminderSurvivesANarrowFooter() {
        let said = SpeakersScene.leftReminder("iPhone", now: "\(companionName) on Kitchen iPad")
        XCTAssertTrue(truncFooterText(said, to: 46).hasPrefix("iPhone may still be playing."), said)
        XCTAssertLessThanOrEqual(terminalDisplayWidth(said), 76, "whole at 80 columns")
        for name in [String(repeating: "n", count: 23), String(repeating: "n", count: 24), String(repeating: "long ", count: 12)] {
            let shown = truncFooterText(SpeakersScene.leftReminder(name, now: companionName), to: 46)
            XCTAssertTrue(shown.contains("may still be playing."), shown)
        }
    }

    /// The same while an answered "Stop using", or another choice of output, is
    /// still being tried: the late pairing never queues a switch behind it.
    func testAPairingThatFinishesDuringAnAttemptNeverReplacesItsQuestion() {
        for stops in [true, false] {
            let wire = Wire(); wire.device = .noAnswer(.asleep)
            let (s, status, finished) = rig(mode: .networkSource(ipad), wire: wire)
            let done = Finished()
            s.dataActionFinishedForTest = { done.bump() }
            move(s, to: .spandac(third))
            _ = s.handle(.enter)                // starts pairing "New iPad"
            wire.hold = true
            move(s, to: stops ? .stopUsingSpanDAC : .spandac(other))
            _ = s.handle(.enter)
            if stops { _ = s.handle(.char("y")) }
            fake.onPairedAndReady?(third, "New iPad")
            XCTAssertEqual(said(status), "Paired with New iPad. Press Enter to play there.")
            wire.hold = false
            wait(stops ? done : finished, count: 1)
            XCTAssertTrue(tick(s) { s.askingLeaveForTest })
            XCTAssertTrue(prose(s).contains("Leave it and use \(stops ? musicTUIOutputName : "Kitchen iPad")?"), prose(s))
            usleep(100_000)
            XCTAssertEqual(finished.count, stops ? 0 : 1, "no switch of the pairing's own")
        }
    }

    /// A device paired earlier turns ready while a y/n question is open: it is
    /// said, nothing switches, and the question keeps its keys.
    func testAPairingThatFinishesDuringAQuestionNeverSwitchesOrAsks() {
        let wire = Wire(); wire.device = .noAnswer(.asleep)
        let (s, status, finished) = rig(mode: .networkSource(ipad), wire: wire)
        move(s, to: .spandac(third))
        _ = s.handle(.enter)                    // starts pairing "New iPad"
        XCTAssertEqual(fake.pairCalls, [third])
        move(s, to: .stopUsingSpanDAC)
        _ = s.handle(.enter)                    // "Stop using ...?" is open
        XCTAssertEqual(s.footerHint, keys)
        fake.onPairedAndReady?(third, "New iPad")
        XCTAssertEqual(said(status), "Paired with New iPad. Press Enter to play there.")
        tick(s)
        XCTAssertEqual(finished.count, 0, "no switch was tried")
        XCTAssertFalse(s.askingLeaveForTest)
        XCTAssertEqual(s.footerHint, keys, "the question that was open still is")
        XCTAssertEqual(mode(), .networkSource(ipad))
    }

    // MARK: - "Stop using SpanDAC for music data" asks the same question

    private func data() -> DataProviderSelection { DataProviderStore(path: dir + "/data.json").read().data }

    /// Enter on the row, y to its own question, and the attempt's end.
    private func stopUsing(_ s: SpeakersScene) -> Finished {
        let done = Finished()
        s.dataActionFinishedForTest = { done.bump() }
        move(s, to: .stopUsingSpanDAC)
        _ = s.handle(.enter)
        _ = s.handle(.char("y"))
        wait(done, count: 1)
        return done
    }

    func testStopUsingAsksBeforeAnythingChangesAndYFinishesIt() {
        let cases: [(Device, String)] = [
            (.noAnswer(.asleep), "Can't reach iPhone."),
            (.noAnswer(.notPaired), "This Mac is no longer paired with iPhone."),
            (.noAccess("denied", playback: "playing"), "Apple Music access is off on iPhone, so MusicTUI can't stop it."),
        ]
        for (device, why) in cases {
            let wire = Wire(); wire.device = device
            let (s, status, _) = rig(mode: .networkSource(ipad), wire: wire)
            let before = data()
            let done = stopUsing(s)
            XCTAssertTrue(tick(s) { s.askingLeaveForTest }, why)
            XCTAssertTrue(prose(s).contains("\(why) It may still be playing. Leave it and use \(musicTUIOutputName)? y Yes n No"), prose(s))
            XCTAssertEqual(data(), before, "\(why) nothing changes before the answer")
            XCTAssertEqual(mode(), .networkSource(ipad), why)
            _ = s.handle(.char("y"))
            wait(done, count: 2)
            XCTAssertEqual(data(), .open, why)
            XCTAssertEqual(mode(), .musicApp, why)
            XCTAssertEqual(said(status), "iPhone may still be playing. Now using \(musicTUIOutputName).")
            try? FileManager.default.removeItem(atPath: dir + "/mode.json")
        }
    }

    func testStopUsingThenNChangesNothing() {
        let wire = Wire(); wire.device = .noAnswer(.notPaired)
        let (s, _, _) = rig(mode: .networkSource(ipad), wire: wire)
        let before = data()
        let done = stopUsing(s)
        XCTAssertTrue(tick(s) { s.askingLeaveForTest })
        XCTAssertEqual(s.handle(.char("n")), .redraw)
        XCTAssertFalse(s.askingLeaveForTest)
        XCTAssertEqual(done.count, 1, "no second attempt")
        XCTAssertEqual(data(), before)
        XCTAssertEqual(mode(), .networkSource(ipad))
    }

    /// The person already said y to "Stop using"; when they moved on before
    /// the second question could show, the tab says that nothing changed.
    func testStopUsingSaysSoWhenItsQuestionCameTooLate() {
        for leavesTheTab in [false, true] {
            let wire = Wire(); wire.device = .noAnswer(.asleep)
            let (s, status, _) = rig(mode: .networkSource(ipad), wire: wire)
            let before = data()
            _ = stopUsing(s)            // delivered, not drained
            if leavesTheTab { s.resignedActive(); s.becameActive() } else { _ = s.handle(.down) }
            tick(s) { status.current() != nil }
            XCTAssertFalse(s.askingLeaveForTest)
            XCTAssertEqual(said(status), stopUsingSpanDACWaits)
            XCTAssertEqual(data(), before)
            XCTAssertEqual(mode(), .networkSource(ipad))
        }
    }

    /// The same when the question was on screen and the tab was left without an
    /// answer. A plain choice of output is still dropped silently.
    func testLeavingTheTabWithTheStopUsingQuestionOpenSaysSo() {
        for stops in [true, false] {
            let wire = Wire(); wire.device = .noAnswer(.asleep)
            let (s, status, finished) = rig(mode: .networkSource(ipad), wire: wire)
            if stops { _ = stopUsing(s) } else { ask(s, on: .spandac(other), finished) }
            XCTAssertTrue(tick(s) { s.askingLeaveForTest })
            s.resignedActive()
            XCTAssertFalse(s.askingLeaveForTest)
            XCTAssertEqual(status.current()?.text, stops ? stopUsingSpanDACWaits : nil)
            XCTAssertEqual(mode(), .networkSource(ipad))
        }
    }

    /// The usual order: the tab is left while the phone is still being tried.
    /// Nothing ticks this scene then, and the message still comes.
    func testStopUsingSaysSoWhenTheTabWasLeftBeforeThePhoneGaveUp() {
        let wire = Wire(); wire.device = .noAnswer(.asleep); wire.hold = true
        let (s, status, _) = rig(mode: .networkSource(ipad), wire: wire)
        let done = Finished()
        s.dataActionFinishedForTest = { done.bump() }
        move(s, to: .stopUsingSpanDAC)
        _ = s.handle(.enter)
        _ = s.handle(.char("y"))
        s.resignedActive()
        XCTAssertNil(status.current())
        wire.hold = false
        wait(done, count: 1)
        XCTAssertEqual(said(status), stopUsingSpanDACWaits)
        s.becameActive()
        tick(s)
        XCTAssertFalse(s.askingLeaveForTest)
        XCTAssertEqual(mode(), .networkSource(ipad))
    }

    /// Nothing could be saved: the phone's queue was never cleared, so no
    /// sentence may say it was.
    func testStopUsingWithAFailedSaveNeverClaimsTheQueueWasCleared() {
        let wire = Wire(); wire.device = .noAnswer(.asleep)
        let (s, status, _) = rig(mode: .networkSource(ipad), wire: wire)
        let done = stopUsing(s)
        XCTAssertTrue(tick(s) { s.askingLeaveForTest })
        chmod(dir, 0o555)
        _ = s.handle(.char("y"))
        wait(done, count: 2)
        XCTAssertTrue(tick(s) { status.current() != nil })
        let text = said(status) ?? ""
        XCTAssertTrue(text.contains("still using \(companionName) on iPhone, which could not be reached."), text)
        XCTAssertFalse(text.contains("queue was cleared"), text)
        XCTAssertEqual(mode(), .networkSource(ipad))
    }

    /// A phone that can be controlled and will not pause is not left: music
    /// data still returns and the output stays, as before.
    func testStopUsingWithAPhoneThatKeepsPlayingIsTheStrictResult() {
        let wire = Wire(); wire.device = .playing
        let (s, _, _) = rig(mode: .networkSource(ipad), wire: wire)
        _ = stopUsing(s)
        tick(s)
        XCTAssertFalse(s.askingLeaveForTest)
        XCTAssertEqual(data(), .open)
        XCTAssertEqual(mode(), .networkSource(ipad))
    }
}
