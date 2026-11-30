// tools/music/Tests/MusicTests/MacSpanDACPairingTests.swift
//
// Pairing with SpanDAC on this Mac from the Output tab (score M2): the Mac
// row's words in every pairing state, Enter on "needs pairing" bringing
// SpanDAC forward once and beginning once, Esc cancelling, a success saving
// to the injected path (replacing any earlier Mac pair) and turning the row
// ready, the refusal words, and `p Pair` offered only while the socket works
// with no Mac pair and the loopback link listening.
//
// Nothing here is live: the pairing driver, the starter, the port probe, the
// pairs file and SpanDAC's answers are all fakes or temp paths. The real
// socket, ports 47321/47322, ~/.config/music and the keychain are never
// touched, and the live composition is shown to be inert under XCTest.
import XCTest
@testable import music

// MARK: - Fakes

/// Stands in for `SpanDACNetworkPairing`: records every `begin`, and lets the
/// test play SpanDAC's side (the code, the save, the finish).
final class FakeMacPairingDriver: SpanDACPairingDriving {
    final class Handle: SpanDACPairingHandle {
        private let lock = NSLock()
        private var _answers: [Bool] = []
        private var _cancels = 0
        var onCancel: (() -> Void)?
        var answers: [Bool] { lock.lock(); defer { lock.unlock() }; return _answers }
        var cancels: Int { lock.lock(); defer { lock.unlock() }; return _cancels }
        func answer(matches: Bool) { lock.lock(); _answers.append(matches); lock.unlock() }
        func cancel() {
            lock.lock(); _cancels += 1; lock.unlock()
            onCancel?()
        }
    }

    struct Begun {
        let serviceName: String
        let port: UInt16
        let controllerID: String
        let controllerName: String
        let save: (SpanDACPairResult) -> String?
        let events: (SpanDACPairingEvent) -> Void
        let handle: Handle
    }

    private let lock = NSLock()
    private var _begun: [Begun] = []
    var begun: [Begun] { lock.lock(); defer { lock.unlock() }; return _begun }
    var last: Begun? { begun.last }

    func begin(serviceName: String, port: UInt16, controllerID: String, controllerName: String,
               save: @escaping (SpanDACPairResult) -> String?,
               events: @escaping (SpanDACPairingEvent) -> Void) -> SpanDACPairingHandle {
        let handle = Handle()
        // A cancel ends the session the way the real one does: with
        // `.cancelled`, through the events.
        handle.onCancel = { events(.finished(.failure(.cancelled))) }
        lock.lock()
        _begun.append(Begun(serviceName: serviceName, port: port, controllerID: controllerID,
                            controllerName: controllerName, save: save, events: events, handle: handle))
        lock.unlock()
        return handle
    }
}

/// SpanDAC's pairing responder with its ONE pending slot: a probe connection
/// holds the slot until the responder notices it closed (`holdAfterProbe`
/// later), and a pairing that arrives while it is held is answered `busy`.
/// A free slot shows the code and the person allows at once.
final class FakeSingleSlotResponder: SpanDACPairingDriving {
    private let lock = NSLock()
    private let result: SpanDACPairResult
    private let holdAfterProbe: TimeInterval
    private var heldUntil = Date.distantPast
    private var _begins = 0
    private var _busy = 0
    private var _alwaysBusy = false
    var alwaysBusy: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _alwaysBusy }
        set { lock.lock(); _alwaysBusy = newValue; lock.unlock() }
    }
    var begins: Int { lock.lock(); defer { lock.unlock() }; return _begins }
    var busyAnswers: Int { lock.lock(); defer { lock.unlock() }; return _busy }

    init(result: SpanDACPairResult, holdAfterProbe: TimeInterval) {
        self.result = result
        self.holdAfterProbe = holdAfterProbe
    }

    /// The pairing-port probe: the connect is accepted and takes the slot.
    func probe() -> Bool {
        lock.lock(); heldUntil = Date().addingTimeInterval(holdAfterProbe); lock.unlock()
        return true
    }

    func begin(serviceName: String, port: UInt16, controllerID: String, controllerName: String,
               save: @escaping (SpanDACPairResult) -> String?,
               events: @escaping (SpanDACPairingEvent) -> Void) -> SpanDACPairingHandle {
        lock.lock()
        _begins += 1
        let busy = _alwaysBusy || Date() < heldUntil
        if busy { _busy += 1 }
        lock.unlock()
        let handle = FakeMacPairingDriver.Handle()
        handle.onCancel = { events(.finished(.failure(.cancelled))) }
        let result = self.result
        DispatchQueue.global().async {
            if busy { events(.finished(.failure(.busy))); return }
            events(.code("123 456", sourceName: result.sourceName))
            if let why = save(result) { events(.finished(.failure(.notSaved(why)))); return }
            events(.finished(.success(result)))
        }
        return handle
    }
}

/// A port probe the test flips.
final class FakePortProbe {
    private let lock = NSLock()
    private var _open: Bool
    private var _calls = 0
    init(open: Bool) { _open = open }
    func set(open: Bool) { lock.lock(); _open = open; lock.unlock() }
    var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
    func probe() -> Bool { lock.lock(); defer { lock.unlock() }; _calls += 1; return _open }
}

final class MacSpanDACPairingTests: XCTestCase {

    private var dir: String!
    private let newSourceID = "D2C4A6E8-1B3D-4F5A-8C7E-9A0B2C4D6E8F"
    private let oldSourceID = "A1B2C3D4-0000-4000-8000-00000000BEEF"

    override func setUp() {
        dir = NSTemporaryDirectory() + "mac-pairing-\(UUID().uuidString)"
        try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }

    private var storePath: String { dir + "/spandac/mac-paired.json" }

    private func result(_ sourceID: String? = nil) -> SpanDACPairResult {
        SpanDACPairResult(sourceID: sourceID ?? newSourceID, sourceName: "SpanDAC",
                          pskID: String(repeating: "ab", count: 16), pairKey: Data(repeating: 7, count: 32))
    }

    private func oldRecord() -> SpanDACPairRecord {
        SpanDACPairRecord(sourceID: oldSourceID, sourceName: "SpanDAC (older)",
                          pskID: String(repeating: "c0", count: 16), pairKey: Data(repeating: 1, count: 32),
                          serviceName: MacSpanDACLink.serviceName, pairedAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    private func pairing(starter: FakeMacStarter, driver: FakeMacPairingDriver, probe: FakePortProbe,
                         portWait: TimeInterval = 2, now: @escaping () -> Date = Date.init) -> MacSpanDACPairing {
        MacSpanDACPairing(starter: starter, driver: driver, store: SpanDACPairedStore(path: storePath),
                          pairingPortOpen: { probe.probe() }, controllerName: "MusicTUI on Studio Mac",
                          now: now, portWait: portWait, pollInterval: 0.02)
    }

    private func wait(_ timeout: TimeInterval = 5, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { usleep(5_000) }
        return condition()
    }

    // MARK: - Pure: the offer

    func testPairIsOfferedOnlyWithNoMacPairTheSocketAndTheLinkListening() {
        var probed = 0
        let listening: () -> Bool = { probed += 1; return true }
        XCTAssertTrue(MacSpanDACPairing.offersPairing(pairs: .success([]), socketExists: true, listening: listening))
        XCTAssertFalse(MacSpanDACPairing.offersPairing(pairs: .success([]), socketExists: false, listening: listening),
                       "no socket: Enter pairs instead, p is not offered")
        XCTAssertFalse(MacSpanDACPairing.offersPairing(pairs: .success([oldRecord()]), socketExists: true,
                                                       listening: listening),
                       "a Mac pair exists: nothing to offer")
        XCTAssertFalse(MacSpanDACPairing.offersPairing(pairs: .failure(.pairingsUnavailable("unsafe")),
                                                       socketExists: true, listening: listening),
                       "an unusable pairs file is never written over by an offer")
        XCTAssertEqual(probed, 1, "the link is probed only when the file and the socket allow an offer")
        XCTAssertFalse(MacSpanDACPairing.offersPairing(pairs: .success([]), socketExists: true, listening: { false }),
                       "an older SpanDAC with no loopback link cannot pair")
    }

    // MARK: - Pure: the row's words

    func testRowWordsForEveryPairingState() {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        func text(_ s: MacDataRowState) -> String { macDataRowDetail(s, now: now).text }
        XCTAssertEqual(text(.needsPairing), "needs pairing  Enter to pair")
        XCTAssertEqual(text(.pairAgain), "SpanDAC on this Mac no longer knows MusicTUI  Enter to pair again")
        XCTAssertEqual(text(.pairing(.opening)), "opening SpanDAC to pair\u{2026}")
        XCTAssertEqual(text(.pairing(.waitingForAllow(code: "123 456", deadline: now.addingTimeInterval(120)))),
                       "Click Allow in SpanDAC on this Mac  2:00 left")
        XCTAssertEqual(text(.pairing(.waitingForAllow(code: "123 456", deadline: now.addingTimeInterval(65)))),
                       "Click Allow in SpanDAC on this Mac  1:05 left")
        XCTAssertEqual(text(.pairingFailed(.busy)), "pairing with something else  Enter to try again")
        XCTAssertEqual(text(.pairingFailed(.windowClosed)), "not ready to pair  Enter to try again")
        XCTAssertEqual(text(.pairingFailed(.tooMany)), "asked MusicTUI to wait  try again shortly")
        XCTAssertEqual(text(.pairingFailed(.codesDiffer)), "not allowed  Enter to try again")
        XCTAssertEqual(text(.pairingFailed(.timedOut)), "pairing timed out  Enter to try again")
        XCTAssertEqual(macDataRowDetail(.pairing(.opening), now: now).tone, .active)
        XCTAssertEqual(macDataRowDetail(.needsPairing, now: now).tone, .warning)

        // The status line says it in a sentence, nothing paired.
        XCTAssertEqual(SpanDACPairFailure.busy.macPairSentence,
                       "SpanDAC on this Mac is pairing with something else; try again in a moment.")
        XCTAssertEqual(SpanDACPairFailure.windowClosed.macPairSentence,
                       "SpanDAC on this Mac did not open pairing; nothing was paired. Press Enter to bring it forward and try again.")
        XCTAssertEqual(SpanDACPairFailure.codesDiffer.macPairSentence,
                       "SpanDAC on this Mac did not allow pairing; nothing was paired.")
        XCTAssertEqual(SpanDACPairFailure.timedOut.macPairSentence,
                       "Pairing timed out; nothing was paired. Press Enter on this Mac's row to try again.")
    }

    func testTheRowStateReadsTheLinkSentences() {
        let needs = SourceReadiness.unavailable(SpanDACLinkFailure.notPaired.macSentence)
        let refused = SourceReadiness.unavailable(SpanDACLinkFailure.refused(-9864).macSentence)
        XCTAssertEqual(macDataRowState(readiness: needs, installed: true, starting: false, startOutcome: nil),
                       .needsPairing)
        XCTAssertEqual(macDataRowState(readiness: refused, installed: true, starting: false, startOutcome: nil),
                       .pairAgain)
        // A pairing in progress wins, even over a ready row (`p` while the socket works).
        XCTAssertEqual(macDataRowState(readiness: .ready, installed: true, starting: false, startOutcome: nil,
                                       pairing: .opening), .pairing(.opening))
        // A failure is shown only where the row needs pairing; a working row stays ready.
        XCTAssertEqual(macDataRowState(readiness: needs, installed: true, starting: false, startOutcome: nil,
                                       pairingFailure: .busy), .pairingFailed(.busy))
        XCTAssertEqual(macDataRowState(readiness: refused, installed: true, starting: false, startOutcome: nil,
                                       pairingFailure: .windowClosed), .pairingFailed(.windowClosed))
        XCTAssertEqual(macDataRowState(readiness: .ready, installed: true, starting: false, startOutcome: nil,
                                       pairingFailure: .busy), .ready)

        // After the switch: the same sentences, the network row's states.
        XCTAssertEqual(macSpanDACRowState(readiness: needs, output: nil), .notPaired(pairable: true))
        XCTAssertEqual(macSpanDACRowState(readiness: refused, output: nil),
                       .needsRepair(SpanDACLinkFailure.refused(-9864).macSentence))
        let now = Date()
        XCTAssertEqual(spandacRowDetail(state: .needsRepair("x"), output: nil, device: "Studio Mac",
                                        isThisMac: true, now: now).text,
                       "SpanDAC on this Mac no longer knows MusicTUI  Enter to pair again")
        XCTAssertEqual(spandacRowDetail(state: .needsRepair("x"), output: nil, device: "iPhone",
                                        isThisMac: false, now: now).text,
                       "pairing broken  Enter to pair again", "the network rows' words are unchanged")
    }

    func testADamagedMacPairOffersPairingAgainLikeARefusedOne() {
        let damaged = SourceReadiness.unavailable(MacSpanDACLink.damagedPairSentence)
        XCTAssertTrue(macSpanDACDamagedPair(damaged))
        XCTAssertFalse(macSpanDACDamagedPair(.unavailable(SpanDACLinkFailure.pairingsUnavailable("unsafe").macSentence)),
                       "an unreadable or unsafe pairs file is not offered a pair")
        XCTAssertFalse(macSpanDACDamagedPair(.ready))

        // Before the switch.
        XCTAssertEqual(macDataRowState(readiness: damaged, installed: true, starting: false, startOutcome: nil),
                       .pairDamaged)
        XCTAssertEqual(macDataRowState(readiness: damaged, installed: true, starting: false, startOutcome: nil,
                                       pairingFailure: .busy), .pairingFailed(.busy))
        XCTAssertEqual(macDataRowState(readiness: damaged, installed: true, starting: false, startOutcome: nil,
                                       pairing: .opening), .pairing(.opening))
        XCTAssertEqual(macDataRowDetail(.pairDamaged).text, "pair damaged  Enter to pair again")
        XCTAssertEqual(macDataRowDetail(.pairDamaged).tone, .warning)

        // After the switch: the network row's repair state, this Mac's words.
        XCTAssertEqual(macSpanDACRowState(readiness: damaged, output: nil),
                       .needsRepair(MacSpanDACLink.damagedPairSentence))
        XCTAssertEqual(spandacRowDetail(state: .needsRepair(MacSpanDACLink.damagedPairSentence), output: nil,
                                        device: "Studio Mac", isThisMac: true, now: Date()).text,
                       "pair damaged  Enter to pair again")
        XCTAssertEqual(spandacRowDetail(state: .needsRepair(MacSpanDACLink.damagedPairSentence), output: nil,
                                        device: "iPhone", isThisMac: false, now: Date()).text,
                       "pairing broken  Enter to pair again", "the network rows' words are unchanged")
    }

    // MARK: - The session

    func testBeginBringsSpanDACForwardOnceWaitsForThePortThenPairsOnLoopback() throws {
        let starter = FakeMacStarter(installed: true)
        let driver = FakeMacPairingDriver()
        let probe = FakePortProbe(open: false)
        let p = pairing(starter: starter, driver: driver, probe: probe)
        XCTAssertTrue(p.begin())
        XCTAssertFalse(p.begin(), "one pairing at a time")
        XCTAssertEqual(p.phase, .opening)
        XCTAssertTrue(wait { probe.calls >= 2 }, "the pairing port is polled until it opens")
        XCTAssertTrue(driver.begun.isEmpty, "nothing begins before the port opens")
        probe.set(open: true)
        XCTAssertTrue(wait { driver.begun.count == 1 })
        usleep(50_000)
        XCTAssertEqual(starter.bringForwardCalls, 1)
        XCTAssertEqual(starter.ensureCalls, 0, "bringing it forward is not a start")
        XCTAssertEqual(driver.begun.count, 1)
        let begun = (try XCTUnwrap(driver.last))
        XCTAssertEqual(begun.serviceName, "loopback")
        XCTAssertEqual(begun.port, 47322)
        XCTAssertEqual(begun.controllerName, "MusicTUI on Studio Mac")
        XCTAssertEqual(try SpanDACPairedStore(path: storePath).controllerID(), begun.controllerID,
                       "the controller id lives in the Mac pairs file")

        begun.events(.code("123 456", sourceName: "SpanDAC"))
        XCTAssertEqual(begun.handle.answers, [true], "MusicTUI answers its own side, as the iPhone flow does")
        guard case .waitingForAllow(let code, _)? = p.phase else { return XCTFail("\(String(describing: p.phase))") }
        XCTAssertEqual(code, "123 456")
        XCTAssertTrue(p.isPairing)
    }

    func testAPortThatNeverOpensFailsInWordsWithNothingBegunOrWritten() {
        let starter = FakeMacStarter(installed: true)
        let driver = FakeMacPairingDriver()
        let p = pairing(starter: starter, driver: driver, probe: FakePortProbe(open: false), portWait: 0.1)
        XCTAssertTrue(p.begin())
        XCTAssertTrue(wait { !p.isPairing })
        XCTAssertEqual(p.takeOutcomes(), [.failed(.windowClosed)])
        XCTAssertTrue(driver.begun.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: storePath), "nothing is written before the port opens")
        XCTAssertEqual(starter.bringForwardCalls, 1)
    }

    func testSuccessSavesToTheInjectedPathAndReplacesAnEarlierMacPair() throws {
        let store = SpanDACPairedStore(path: storePath)
        try store.save(oldRecord())
        let driver = FakeMacPairingDriver()
        let fixed = Date(timeIntervalSince1970: 1_800_000_000)
        let p = pairing(starter: FakeMacStarter(), driver: driver, probe: FakePortProbe(open: true), now: { fixed })
        XCTAssertTrue(p.begin())
        XCTAssertTrue(wait { driver.begun.count == 1 })
        let begun = (try XCTUnwrap(driver.last))
        begun.events(.code("000 042", sourceName: "SpanDAC"))
        XCTAssertNil(begun.save(result()), "the save succeeds")
        begun.events(.finished(.success(result())))
        XCTAssertTrue(wait { !p.isPairing })
        XCTAssertEqual(p.takeOutcomes(), [.paired(sourceName: "SpanDAC")])

        let pairs = store.pairs()
        XCTAssertEqual(pairs.map(\.sourceID), [newSourceID],
                       "the new Mac pair REPLACES the earlier one; it is never kept beside it")
        XCTAssertEqual(pairs.first?.serviceName, "loopback")
        XCTAssertEqual(pairs.first?.pskID, String(repeating: "ab", count: 16))
        XCTAssertEqual(pairs.first?.pairedAt, fixed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/spandac/paired.json"),
                       "the network pairs file is never touched")
    }

    func testASaveThatFailsSaysWhyAndKeepsTheEarlierPair() throws {
        let store = SpanDACPairedStore(path: storePath)
        try store.save(oldRecord())
        let driver = FakeMacPairingDriver()
        let p = pairing(starter: FakeMacStarter(), driver: driver, probe: FakePortProbe(open: true))
        XCTAssertTrue(p.begin())
        XCTAssertTrue(wait { driver.begun.count == 1 })
        // The folder stops being private: the store refuses, nothing replaced.
        chmod(dir + "/spandac", 0o755)
        defer { chmod(dir + "/spandac", 0o700) }
        XCTAssertNotNil((try XCTUnwrap(driver.last)).save(result()))
        chmod(dir + "/spandac", 0o700)
        XCTAssertEqual(store.pairs().map(\.sourceID), [oldSourceID])
    }

    func testCancelWhileOpeningEndsAtOnceAndWhileWaitingCancelsTheSession() throws {
        let driver = FakeMacPairingDriver()
        let probe = FakePortProbe(open: false)
        let p = pairing(starter: FakeMacStarter(), driver: driver, probe: probe, portWait: 5)
        XCTAssertFalse(p.cancel(), "nothing to cancel")
        XCTAssertTrue(p.begin())
        XCTAssertTrue(p.cancel())
        XCTAssertFalse(p.isPairing)
        XCTAssertEqual(p.takeOutcomes(), [.cancelled])
        probe.set(open: true)
        usleep(150_000)
        XCTAssertTrue(driver.begun.isEmpty, "a cancelled wait never begins")

        XCTAssertTrue(p.begin())
        XCTAssertTrue(wait { driver.begun.count == 1 })
        (try XCTUnwrap(driver.last)).events(.code("123 456", sourceName: "SpanDAC"))
        XCTAssertTrue(p.cancel())
        XCTAssertEqual((try XCTUnwrap(driver.last)).handle.cancels, 1)
        XCTAssertTrue(wait { !p.isPairing })
        XCTAssertEqual(p.takeOutcomes(), [.cancelled])
    }

    // MARK: - The probe and the responder's single pending slot (Codex r1 I1)

    private func pairing(responder: FakeSingleSlotResponder) -> MacSpanDACPairing {
        MacSpanDACPairing(starter: FakeMacStarter(), driver: responder, store: SpanDACPairedStore(path: storePath),
                          pairingPortOpen: { responder.probe() }, controllerName: "MusicTUI on Studio Mac",
                          portWait: 2, pollInterval: 0.02)
    }

    func testAProbeTheResponderStillCountsDoesNotFailThePairingAsBusy() throws {
        // The probe closes at once; the responder notices 150 ms later, and a
        // pairing that arrives before then is answered busy.
        let responder = FakeSingleSlotResponder(result: result(), holdAfterProbe: 0.15)
        let p = pairing(responder: responder)
        XCTAssertTrue(p.begin())
        XCTAssertTrue(wait { !p.isPairing })
        XCTAssertEqual(p.takeOutcomes(), [.paired(sourceName: "SpanDAC")])
        XCTAssertGreaterThanOrEqual(responder.busyAnswers, 1, "the race was exercised: the first pairing met the probe")
        XCTAssertEqual(responder.begins, responder.busyAnswers + 1)
        XCTAssertEqual(SpanDACPairedStore(path: storePath).pairs().map(\.sourceID), [newSourceID])
    }

    func testABusyThatLastsIsReportedAfterABoundedRetry() {
        let responder = FakeSingleSlotResponder(result: result(), holdAfterProbe: 0)
        responder.alwaysBusy = true
        let p = pairing(responder: responder)
        let started = Date()
        XCTAssertTrue(p.begin())
        XCTAssertTrue(wait { !p.isPairing })
        XCTAssertEqual(p.takeOutcomes(), [.failed(.busy)], "SpanDAC really pairing with something else still says so")
        XCTAssertEqual(responder.begins, 1 + MacSpanDACPairing.busyRetries)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/spandac/mac-paired.json") &&
                       !SpanDACPairedStore(path: storePath).pairs().isEmpty, "nothing paired")
    }

    func testEscDuringABusyRetryEndsAtOnceAndBeginsNoMore() {
        let responder = FakeSingleSlotResponder(result: result(), holdAfterProbe: 0)
        responder.alwaysBusy = true
        let p = pairing(responder: responder)
        XCTAssertTrue(p.begin())
        XCTAssertTrue(wait { responder.begins >= 1 })
        usleep(20_000)
        XCTAssertTrue(p.cancel())
        XCTAssertTrue(wait { !p.isPairing })
        let begins = responder.begins
        usleep(400_000)
        XCTAssertEqual(responder.begins, begins, "a cancelled pairing is never retried")
        XCTAssertEqual(p.takeOutcomes(), [.cancelled])
    }

    func testTheLiveCompositionIsInertUnderXCTest() {
        let starter = FakeMacStarter()
        let p = MacSpanDACPairing.live(starter: starter, underTest: true)
        XCTAssertNotEqual(p.storePathForTest, MacSpanDACLink.pairedStorePath,
                          "under XCTest the live pairing never names ~/.config/music")
        XCTAssertTrue(p.begin())
        XCTAssertTrue(wait { !p.isPairing })
        XCTAssertEqual(p.takeOutcomes(), [.failed(.windowClosed)])
        XCTAssertFalse(MacSpanDACPairing.liveOffersPairing(underTest: true))
        XCTAssertEqual(MacSpanDACPairing.live(starter: starter, underTest: false).storePathForTest,
                       MacSpanDACLink.pairedStorePath, "outside tests it is the real Mac pairs file")
    }
}

// MARK: - The Output tab

/// The Mac row in the Output tab over fakes: SpanDAC's answers come from the
/// injected pairs file (a pair answers ready, none answers "needs pairing"),
/// as the router would decide them.
final class MacSpanDACPairingOutputTabTests: XCTestCase {

    private var dir: String!
    private let sourceID = "D2C4A6E8-1B3D-4F5A-8C7E-9A0B2C4D6E8F"

    override func setUp() {
        dir = NSTemporaryDirectory() + "mac-pairing-tab-\(UUID().uuidString)"
        try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }

    private var storePath: String { dir + "/spandac/mac-paired.json" }

    private final class Clock {
        private let lock = NSLock()
        private var t = Date(timeIntervalSinceReferenceDate: 800_000_000)
        func now() -> Date { lock.lock(); defer { lock.unlock() }; return t }
        func advance(_ s: TimeInterval) { lock.lock(); t = t.addingTimeInterval(s); lock.unlock() }
    }

    /// What SpanDAC on this Mac answers without a pair: changeable mid-test.
    private final class Unpaired {
        private let lock = NSLock()
        private var _error: SourceAppError = .macLink(.notPaired)
        private var _socketReady = false
        func set(_ e: SourceAppError) { lock.lock(); _error = e; lock.unlock() }
        func set(socketReady: Bool) { lock.lock(); _socketReady = socketReady; lock.unlock() }
        var error: SourceAppError { lock.lock(); defer { lock.unlock() }; return _error }
        var socketReady: Bool { lock.lock(); defer { lock.unlock() }; return _socketReady }
    }

    private struct Rig {
        let scene: SpeakersScene
        let starter: FakeMacStarter
        let driver: FakeMacPairingDriver
        let probe: FakePortProbe
        let status: StatusStore
        let clock: Clock
    }

    private func rig(data: OutputTabData = .none, unpaired: Unpaired = Unpaired(),
                     offered: @escaping () -> Bool = { false }, portOpen: Bool = true,
                     speakers: [[String: Any]] = []) -> Rig {
        let starter = FakeMacStarter(installed: true)
        let driver = FakeMacPairingDriver()
        let probe = FakePortProbe(open: portOpen)
        let status = StatusStore()
        let clock = Clock()
        let storePath = self.storePath
        let pairing = MacSpanDACPairing(starter: starter, driver: driver, store: SpanDACPairedStore(path: storePath),
                                        pairingPortOpen: { probe.probe() }, controllerName: "MusicTUI on Studio Mac",
                                        now: { clock.now() }, portWait: 0.5, pollInterval: 0.02)
        let store = PlaybackModeStore(path: dir + "/mode.json")
        store.set(.musicApp)
        let dataStore = DataProviderStore(path: dir + "/data.json")
        switch data {
        case .accepted: dataStore.accept()
        case .declined: dataStore.decline()
        case .none: try? FileManager.default.removeItem(atPath: dir + "/data.json")
        }
        // The router's decision, from the injected file: a pair answers over
        // TLS (ready), none answers as `unpaired` says.
        let local = { SourceAppClient(path: "/nonexistent", transport: { _, _ in
            if !SpanDACPairedStore(path: storePath).pairs().isEmpty || unpaired.socketReady {
                return outputTabReadyReply
            }
            throw unpaired.error
        }) }
        let routing = RoutingCoordinator(store: store, surface: .tui, dataStore: dataStore,
                                         makeSourceFor: { _ in local() },
                                         makeDataClient: {
                                             SourceAppClient(path: "/nonexistent", transport: { _, _ in throw SourceAppError.notRunning })
                                         },
                                         starter: starter)
        let s = SpeakersScene(backend: AppleScriptBackend(executable: "/usr/bin/true"),
                              status: status, actions: ActionRunner(status: status), routing: routing,
                              confirmMusicAppPaused: musicAppPauseTripwire,
                              makeSourceClient: local, makeNetworkClient: nil, spandac: FakeSpanDACOutputs(),
                              macName: "Studio Mac", clock: { clock.now() },
                              fetchSpeakers: { speakers }, fetchNow: Date.init,
                              fetchEQ: { _ in EQSnapshot(enabled: false, current: nil, presets: []) },
                              macSocketExists: { false },
                              routeMusicToComputer: { _ in },
                              macPairing: pairing, macPairOffered: offered)
        settleOutputTab(s, speakers: speakers.count)
        return Rig(scene: s, starter: starter, driver: driver, probe: probe, status: status, clock: clock)
    }

    private func wait(_ timeout: TimeInterval = 5, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { usleep(5_000) }
        return condition()
    }

    private func tick(_ r: Rig, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            r.clock.advance(SpeakersScene.macReprobeInterval)
            _ = r.scene.tick(snapshot: outputTabSnapshot())
            if condition() { return true }
            usleep(10_000)
        }
        return condition()
    }

    private func put(_ s: SpeakersScene, on row: OutputTabRow) {
        _ = s.handle(.home)
        guard let i = s.displayRowsForTest.firstIndex(of: row) else { return XCTFail("no \(row) row") }
        for _ in 0..<i { _ = s.handle(.down) }
    }

    private func lines(_ s: SpeakersScene, width: Int = 120) -> [String] {
        screenText(s.render(frame: shellLayout(width: width, height: 30), snapshot: outputTabSnapshot()),
                   width: width, height: 30)
    }

    private func macRow(_ s: SpeakersScene) -> String {
        lines(s).first { $0.contains("Studio Mac") } ?? "<no Mac row>"
    }

    // MARK: Before the switch

    func testNeedsPairingEnterPairsOnceAndASuccessTurnsTheRowReadyAndShowsTheSwitch() throws {
        // Declined ("Not now") earlier, so the screen's one automatic showing
        // cannot be what brings it up: only the pairing success can.
        let r = rig(data: .declined)
        XCTAssertTrue(macRow(r.scene).contains("needs pairing  Enter to pair"), macRow(r.scene))
        put(r.scene, on: .spandacMac)
        XCTAssertTrue(r.scene.footerHint.contains("Enter Pair"), r.scene.footerHint)
        XCTAssertFalse(r.scene.footerHint.contains("p Pair"), "Enter pairs here; p is for a working socket")

        XCTAssertEqual(r.scene.handle(.enter), .redraw)
        XCTAssertTrue(wait { r.driver.begun.count == 1 })
        XCTAssertEqual(r.scene.handle(.enter), .none, "a second Enter while pairing does nothing")
        usleep(50_000)
        XCTAssertEqual(r.starter.bringForwardCalls, 1)
        XCTAssertEqual(r.driver.begun.count, 1)

        (try XCTUnwrap(r.driver.last)).events(.code("123 456", sourceName: "SpanDAC"))
        XCTAssertTrue(tick(r) { self.macRow(r.scene).contains("Click Allow in SpanDAC on this Mac  ") },
                      macRow(r.scene))
        XCTAssertFalse(macRow(r.scene).contains("123 456"), "the Mac row shows no code: \(macRow(r.scene))")
        XCTAssertEqual(r.scene.footerHint, "Esc Cancel pairing")

        XCTAssertNil((try XCTUnwrap(r.driver.last)).save(SpanDACPairResult(sourceID: sourceID, sourceName: "SpanDAC",
                                                          pskID: String(repeating: "ab", count: 16),
                                                          pairKey: Data(repeating: 7, count: 32))))
        (try XCTUnwrap(r.driver.last)).events(.finished(.success(SpanDACPairResult(sourceID: sourceID, sourceName: "SpanDAC",
                                                                   pskID: String(repeating: "ab", count: 16),
                                                                   pairKey: Data(repeating: 7, count: 32)))))
        XCTAssertTrue(tick(r) { r.scene.isShowingSwitchScreen },
                      "a pairing success re-reads readiness and, before the switch, shows the switch screen")
        XCTAssertEqual(SpanDACPairedStore(path: storePath).pairs().map(\.sourceID), [sourceID])
        XCTAssertEqual(r.status.current()?.text, "Paired with SpanDAC on this Mac.")
        _ = r.scene.handle(.escape)   // Not now
        XCTAssertTrue(tick(r) { self.macRow(r.scene).contains("ready  Enter to switch MusicTUI to SpanDAC") },
                      macRow(r.scene))
    }

    func testEscCancelsThePairingAndTheRowSaysItNeedsPairingAgain() throws {
        let r = rig()
        put(r.scene, on: .spandacMac)
        _ = r.scene.handle(.enter)
        XCTAssertTrue(wait { r.driver.begun.count == 1 })
        (try XCTUnwrap(r.driver.last)).events(.code("123 456", sourceName: "SpanDAC"))
        XCTAssertEqual(r.scene.handle(.escape), .redraw, "Esc cancels the pairing; it does not leave the tab")
        XCTAssertEqual((try XCTUnwrap(r.driver.last)).handle.cancels, 1)
        XCTAssertTrue(tick(r) { self.macRow(r.scene).contains("needs pairing  Enter to pair") }, macRow(r.scene))
        XCTAssertEqual(r.status.current()?.text, "Pairing cancelled; nothing was paired.")
        XCTAssertTrue(SpanDACPairedStore(path: storePath).pairs().isEmpty)
    }

    func testRefusalsSayWhyOnTheRowAndInTheStatusLine() throws {
        let r = rig()
        put(r.scene, on: .spandacMac)
        _ = r.scene.handle(.enter)
        // A busy before any code is asked again (the probe can still hold the
        // responder's one slot); one that lasts through every retry says so.
        let sessions = 1 + MacSpanDACPairing.busyRetries
        for n in 1...sessions {
            XCTAssertTrue(wait { r.driver.begun.count == n }, "session \(n)")
            (try XCTUnwrap(r.driver.last)).events(.finished(.failure(.busy)))
        }
        XCTAssertTrue(tick(r) { self.macRow(r.scene).contains("pairing with something else  Enter to try again") },
                      macRow(r.scene))
        XCTAssertEqual(r.status.current()?.text, SpanDACPairFailure.busy.macPairSentence)
        XCTAssertTrue(r.status.current()?.isError == true)

        // Enter tries again; SpanDAC's window is closed this time.
        r.probe.set(open: false)
        XCTAssertEqual(r.scene.handle(.enter), .redraw)
        XCTAssertTrue(tick(r) { self.macRow(r.scene).contains("not ready to pair  Enter to try again") },
                      macRow(r.scene))
        XCTAssertEqual(r.status.current()?.text, SpanDACPairFailure.windowClosed.macPairSentence)
        XCTAssertEqual(r.starter.bringForwardCalls, 2, "each Enter brings SpanDAC forward once")
        XCTAssertEqual(r.driver.begun.count, sessions, "a closed window begins nothing")
    }

    func testARefusedHandshakeAsksToPairAgain() {
        let unpaired = Unpaired()
        unpaired.set(.macLink(.refused(-9864)))
        let r = rig(unpaired: unpaired)
        XCTAssertTrue(macRow(r.scene).contains("SpanDAC on this Mac no longer knows MusicTUI  Enter to pair again"),
                      macRow(r.scene))
        put(r.scene, on: .spandacMac)
        _ = r.scene.handle(.enter)
        XCTAssertTrue(wait { r.driver.begun.count == 1 })
    }

    func testADamagedMacPairSaysSoAndEnterPairsAgain() {
        let unpaired = Unpaired()
        unpaired.set(.macLink(.pairingsUnavailable(MacSpanDACLink.damagedPairSentence)))
        let r = rig(unpaired: unpaired)
        XCTAssertTrue(macRow(r.scene).contains("pair damaged  Enter to pair again"), macRow(r.scene))
        put(r.scene, on: .spandacMac)
        XCTAssertTrue(r.scene.footerHint.contains("Enter Pair"), r.scene.footerHint)
        XCTAssertEqual(r.scene.handle(.enter), .redraw)
        XCTAssertTrue(wait { r.driver.begun.count == 1 })
    }

    func testADamagedMacPairAfterTheSwitchSaysSoAndEnterPairsAgain() {
        let unpaired = Unpaired()
        unpaired.set(.macLink(.pairingsUnavailable(MacSpanDACLink.damagedPairSentence)))
        let r = rig(data: .accepted, unpaired: unpaired)
        XCTAssertTrue(macRow(r.scene).contains("pair damaged  Enter to pair again"), macRow(r.scene))
        put(r.scene, on: .spandacMac)
        XCTAssertTrue(r.scene.footerHint.contains("Enter Pair"), r.scene.footerHint)
        XCTAssertEqual(r.scene.handle(.enter), .redraw)
        XCTAssertTrue(wait { r.driver.begun.count == 1 })
    }

    func testAnUnreadablePairsFileIsNotOfferedAPair() {
        let unpaired = Unpaired()
        unpaired.set(.macLink(.pairingsUnavailable("the pairs file is unsafe")))
        let r = rig(unpaired: unpaired)
        put(r.scene, on: .spandacMac)
        XCTAssertFalse(r.scene.footerHint.contains("Enter Pair"), r.scene.footerHint)
        _ = r.scene.handle(.enter)
        usleep(100_000)
        XCTAssertTrue(r.driver.begun.isEmpty, "an unusable file is never written over by a pairing")
    }

    // MARK: p Pair

    func testPIsOfferedOnlyWhileTheSocketAnswersWithNoMacPair() {
        let unpaired = Unpaired()
        unpaired.set(socketReady: true)
        // Declined earlier, so the switch screen does not cover the row.
        let r = rig(data: .declined, unpaired: unpaired, offered: { true })
        put(r.scene, on: .spandacMac)
        XCTAssertTrue(macRow(r.scene).contains("ready  Enter to switch MusicTUI to SpanDAC"), macRow(r.scene))
        XCTAssertTrue(r.scene.footerHint.contains("Enter Switch to SpanDAC"), r.scene.footerHint)
        XCTAssertTrue(r.scene.footerHint.contains("p Pair"), r.scene.footerHint)
        // Never forced: nothing pairs until the person presses p.
        usleep(100_000)
        XCTAssertTrue(r.driver.begun.isEmpty)
        XCTAssertEqual(r.starter.bringForwardCalls, 0)

        XCTAssertEqual(r.scene.handle(.char("p")), .redraw)
        XCTAssertTrue(wait { r.driver.begun.count == 1 })
        XCTAssertEqual(r.starter.bringForwardCalls, 1)
        _ = r.scene.tick(snapshot: outputTabSnapshot())
        XCTAssertTrue(macRow(r.scene).contains("opening SpanDAC to pair"), macRow(r.scene))
    }

    func testPIsHiddenAndDoesNothingWhenNotOffered() {
        let unpaired = Unpaired()
        unpaired.set(socketReady: true)
        // Not offered: the socket is absent, or a Mac pair exists (the live
        // offer decides both; `offersPairing` is pinned above).
        let r = rig(data: .declined, unpaired: unpaired, offered: { false })
        put(r.scene, on: .spandacMac)
        XCTAssertFalse(r.scene.footerHint.contains("p Pair"), r.scene.footerHint)
        XCTAssertEqual(r.scene.handle(.char("p")), .none)
        usleep(100_000)
        XCTAssertTrue(r.driver.begun.isEmpty)
        XCTAssertEqual(r.starter.bringForwardCalls, 0)
    }

    func testADeadSocketWithTheLoopbackListeningOffersEnterNotAParallelP() throws {
        // The offer says "no pair, socket file there, loopback listening", which a
        // dead socket file also satisfies; the router then answers "needs pairing"
        // (not a socket answer), so the row says Enter pairs and `p` is not drawn.
        let r = rig(data: .declined, offered: { true })
        XCTAssertTrue(macRow(r.scene).contains("needs pairing  Enter to pair"), macRow(r.scene))
        put(r.scene, on: .spandacMac)
        XCTAssertTrue(r.scene.footerHint.contains("Enter Pair"), r.scene.footerHint)
        XCTAssertFalse(r.scene.footerHint.contains("p Pair"), r.scene.footerHint)
        XCTAssertEqual(r.scene.handle(.char("p")), .none)
        usleep(100_000)
        XCTAssertTrue(r.driver.begun.isEmpty, "p did nothing")
        XCTAssertEqual(r.scene.handle(.enter), .redraw)
        XCTAssertTrue(wait { r.driver.begun.count == 1 }, "Enter pairs")
        XCTAssertEqual(r.starter.ensureCalls, 0, "no second SpanDAC is started")
    }

    func testANeedsPairingStatusIsNotASocketAnswer() {
        XCTAssertFalse(macSocketAnswered(.unavailable(SpanDACLinkFailure.notPaired.macSentence)))
        XCTAssertFalse(macSocketAnswered(.notRunning))
        XCTAssertTrue(macSocketAnswered(.ready))
        XCTAssertTrue(macSocketAnswered(.unavailable("plug in your DAC")))
    }

    func testPOnAnyOtherRowDoesNothing() {
        let unpaired = Unpaired()
        unpaired.set(socketReady: true)
        let r = rig(data: .declined, unpaired: unpaired, offered: { true },
                    speakers: [["name": "Kitchen", "kind": "AirPlay", "selected": false, "volume": 30]])
        put(r.scene, on: .speaker(0))
        XCTAssertEqual(r.scene.cursorRowForTest, .speaker(0), "the highlight stays where the person put it")
        XCTAssertFalse(r.scene.footerHint.contains("p Pair"), r.scene.footerHint)
        XCTAssertEqual(r.scene.handle(.char("p")), .none)
        XCTAssertEqual(r.scene.cursorRowForTest, .speaker(0))
        usleep(100_000)
        XCTAssertTrue(r.driver.begun.isEmpty)
    }

    // MARK: After the switch

    func testAfterTheSwitchTheMacRowPairsOnEnterToo() throws {
        let r = rig(data: .accepted)
        XCTAssertTrue(macRow(r.scene).contains("not paired  Enter to pair"), macRow(r.scene))
        put(r.scene, on: .spandacMac)
        XCTAssertTrue(r.scene.footerHint.contains("Enter Pair"), r.scene.footerHint)
        XCTAssertEqual(r.scene.handle(.enter), .redraw)
        XCTAssertTrue(wait { r.driver.begun.count == 1 })
        (try XCTUnwrap(r.driver.last)).events(.code("654 321", sourceName: "SpanDAC"))
        XCTAssertTrue(tick(r) { self.macRow(r.scene).contains("Click Allow in SpanDAC on this Mac  ") },
                      macRow(r.scene))
        XCTAssertFalse(macRow(r.scene).contains("654 321"), "the Mac row shows no code: \(macRow(r.scene))")
        XCTAssertEqual(r.scene.handle(.escape), .redraw)
        XCTAssertTrue(tick(r) { self.macRow(r.scene).contains("not paired  Enter to pair") }, macRow(r.scene))
    }
}
