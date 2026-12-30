// tools/music/Tests/MusicTests/SpanDACOutputTabTests.swift
//
// SpanDACs on the network in the Output tab: the rows, their state and notes,
// pairing at once when the device advertises it, the forgotten and broken
// states (the pair is never deleted by a TLS alert), the re-probe while the
// tab is shown, forgetting, and a real pairing session over loopback TCP
// against a source written in the tests. No Bonjour, no real SpanDAC, no
// ~/.config/music, no Music.app. Clocks are injected; nothing sleeps for a
// re-probe interval.
import Network
import XCTest
@testable import music

// MARK: - Fakes

final class FakeSpanDACBrowser: SpanDACBrowsing {
    private let lock = NSLock()
    private var callback: (([SpanDACSighting]) -> Void)?
    private(set) var starts = 0
    private(set) var stops = 0
    var running: Bool { lock.lock(); defer { lock.unlock() }; return callback != nil }

    func start(_ results: @escaping ([SpanDACSighting]) -> Void) {
        lock.lock(); callback = results; starts += 1; lock.unlock()
    }
    func stop() { lock.lock(); callback = nil; stops += 1; lock.unlock() }
    func emit(_ sightings: [SpanDACSighting]) {
        lock.lock(); let cb = callback; lock.unlock()
        cb?(sightings)
    }
}

final class FakePairingHandle: SpanDACPairingHandle {
    private(set) var answers: [Bool] = []
    private(set) var cancelled = false
    func answer(matches: Bool) { answers.append(matches) }
    func cancel() { cancelled = true }
}

final class FakePairingDriver: SpanDACPairingDriving {
    struct Begun { let serviceName: String; let port: UInt16; let controllerID: String; let controllerName: String }
    private(set) var begun: [Begun] = []
    let handle = FakePairingHandle()
    var save: ((SpanDACPairResult) -> String?)?
    var events: ((SpanDACPairingEvent) -> Void)?

    func begin(serviceName: String, port: UInt16, controllerID: String, controllerName: String,
               save: @escaping (SpanDACPairResult) -> String?,
               events: @escaping (SpanDACPairingEvent) -> Void) -> SpanDACPairingHandle {
        begun.append(Begun(serviceName: serviceName, port: port, controllerID: controllerID, controllerName: controllerName))
        self.save = save
        self.events = events
        return handle
    }
}

/// A clock a test moves by hand.
final class TestClock {
    private let lock = NSLock()
    private var _now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    var now: Date { lock.lock(); defer { lock.unlock() }; return _now }
    func advance(_ seconds: TimeInterval) { lock.lock(); _now = _now.addingTimeInterval(seconds); lock.unlock() }
}

/// Counts status requests per SpanDAC, and how many run at once.
final class ProbeLog {
    private let lock = NSLock()
    private var _calls: [String: Int] = [:]
    private var running = 0
    private(set) var maxRunning = 0
    func calls(_ id: String) -> Int { lock.lock(); defer { lock.unlock() }; return _calls[id] ?? 0 }
    func begin(_ id: String) { lock.lock(); _calls[id, default: 0] += 1; running += 1; maxRunning = max(maxRunning, running); lock.unlock() }
    func end() { lock.lock(); running -= 1; lock.unlock() }
}

final class SpanDACOutputTabTests: XCTestCase {

    private let ipad = "D2C4A6E8-1B3D-4F5A-8C7E-9A0B2C4D6E8F"
    private let other = "6B1F3C2E-8D4A-4F0B-9C7E-2A5D1E0F3B91"
    private var dir: String!

    override func setUp() {
        dir = NSTemporaryDirectory() + "spandac-tab-\(UUID().uuidString)"
        try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }

    private func sighting(_ id: String, name: String, pairPort: UInt16? = nil) -> SpanDACSighting {
        var txt = ["v": "1", "contract": "3", "id": id, "name": name]
        if let pairPort { txt["pair"] = "1"; txt["pairport"] = String(pairPort) }
        return SpanDACSighting(serviceName: id, txt: SpanDACTXT(txt)!)
    }

    private func record(_ id: String, name: String) -> SpanDACPairRecord {
        SpanDACPairRecord(sourceID: id, sourceName: name, pskID: String(repeating: "ab", count: 16),
                          pairKey: Data(repeating: 1, count: 32), serviceName: id, pairedAt: Date())
    }

    private let ready = #"{"ok":true,"status":{"playback":"idle","authorization":"authorized","contract":3,"capabilities":[]}}"#
    private let readyWithDAC = #"{"ok":true,"status":{"playback":"idle","authorization":"authorized","contract":3,"capabilities":[],"output":{"dac":"connected","name":"SSL 2+","max_rate_hz":192000}}}"#
    private let noDAC = #"{"ok":true,"status":{"playback":"idle","authorization":"authorized","contract":3,"capabilities":[],"output":{"dac":"not_connected"}}}"#

    private let playerDisconnected = #"{"ok":true,"status":{"playback":"idle","authorization":"authorized","contract":3,"capabilities":[],"player":"disconnected"}}"#

    private final class Posts {
        private let lock = NSLock()
        private var _all: [(String, Bool)] = []
        var all: [(String, Bool)] { lock.lock(); defer { lock.unlock() }; return _all }
        var texts: [String] { all.map(\.0) }
        func add(_ t: String, _ e: Bool) { lock.lock(); _all.append((t, e)); lock.unlock() }
    }

    private func outputs(pairs: SpanDACPairedStore, browser: FakeSpanDACBrowser = FakeSpanDACBrowser(),
                         driver: FakePairingDriver = FakePairingDriver(), posts: Posts = Posts(),
                         registry: SpanDACLinkRegistry = SpanDACLinkRegistry(),
                         clock: @escaping () -> Date = Date.init,
                         reply: @escaping (String) -> String? = { _ in nil }) -> SpanDACOutputs {
        outputsAnswering(pairs: pairs, browser: browser, driver: driver, posts: posts, registry: registry,
                         clock: clock, answer: { id in
                             guard let r = reply(id) else { throw SourceAppError.link(.asleep) }
                             return r
                         })
    }

    /// As `outputs`, with a status answer that may throw any error.
    private func outputsAnswering(pairs: SpanDACPairedStore, browser: FakeSpanDACBrowser = FakeSpanDACBrowser(),
                                  driver: FakePairingDriver = FakePairingDriver(), posts: Posts = Posts(),
                                  registry: SpanDACLinkRegistry = SpanDACLinkRegistry(),
                                  clock: @escaping () -> Date = Date.init,
                                  answer: @escaping (String) throws -> String) -> SpanDACOutputs {
        SpanDACOutputs(pairs: pairs, browser: browser,
                       makeClient: { id in
                           SourceAppClient(path: "spandac:\(id)", transport: { _, _ in try answer(id) })
                       },
                       driver: driver, registry: registry, controllerName: "MusicTUI on Test Mac",
                       now: clock, post: { text, error, _ in posts.add(text, error) })
    }

    private func waitUntil(_ timeout: TimeInterval = 3, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { usleep(10_000) }
    }

    private func store() -> SpanDACPairedStore { SpanDACPairedStore(path: dir + "/spandac/paired.json") }

    private func pairResult(_ id: String, name: String, key: UInt8 = 3) -> SpanDACPairResult {
        SpanDACPairResult(sourceID: id, sourceName: name, pskID: String(repeating: "cd", count: 16),
                          pairKey: Data(repeating: key, count: 32))
    }

    private func row(_ o: SpanDACOutputs, _ id: String) -> SpanDACOutputRow? {
        o.rows(selected: nil).first { $0.sourceID == id }
    }

    // MARK: - Rows

    /// Paired first, then seen-but-not-paired; each with its note and state.
    /// Readiness comes only from an authenticated answer, never from Bonjour.
    func testRowsMergePairsSightingsAndProbes() {
        let rows = spandacOutputRows(
            paired: [record(ipad, name: "Studio iPad")],
            seen: [sighting(other, name: "Kitchen iPad"), sighting(ipad, name: "Studio iPad")],
            probes: [:], pairing: nil, forgetPrompt: nil, selected: nil)
        XCTAssertEqual(rows.map(\.name), ["Studio iPad", "Kitchen iPad"])
        XCTAssertEqual(rows.map(\.note), ["checking…", "not paired · open \(companionName) on it to pair"])
        XCTAssertEqual(rows.map(\.state), [.checking, .notPaired(pairable: false)])
        XCTAssertEqual(rows.map(\.ready), [false, false], "seen on the network is never ready")

        let pairable = spandacOutputRows(paired: [], seen: [sighting(other, name: "Kitchen iPad", pairPort: 51456)],
                                         probes: [:], pairing: nil, forgetPrompt: nil, selected: nil)
        XCTAssertEqual(pairable.first?.state, .notPaired(pairable: true))
        XCTAssertEqual(pairable.first?.note, "not paired · Enter to pair")

        let dac = SourceOutputInfo(dac: .connected, name: "SSL 2+", maxRateHz: 192000)
        let probed = spandacOutputRows(paired: [record(ipad, name: "Studio iPad")], seen: [],
                                       probes: [ipad: .ready], outputs: [ipad: dac],
                                       pairing: nil, forgetPrompt: nil, selected: nil)
        XCTAssertEqual(probed.first?.note, "ready")
        XCTAssertEqual(probed.first?.state, .ready)
        XCTAssertEqual(probed.first?.ready, true)
        XCTAssertEqual(probed.first?.output, dac)

        let notReady = spandacOutputRows(paired: [record(ipad, name: "Studio iPad")], seen: [],
                                         probes: [ipad: .unavailable("plug in your DAC")],
                                         outputs: [ipad: SourceOutputInfo(dac: .notConnected, name: nil, maxRateHz: nil)],
                                         pairing: nil, forgetPrompt: nil, selected: nil)
        XCTAssertEqual(notReady.first?.state, .notReady("plug in your DAC"))
        XCTAssertEqual(notReady.first?.ready, false)

        let asleep = spandacOutputRows(paired: [record(ipad, name: "Studio iPad")], seen: [],
                                       probes: [ipad: .unreachable(SpanDACLinkFailure.asleep.note)],
                                       pairing: nil, forgetPrompt: nil, selected: nil)
        XCTAssertEqual(asleep.first?.state, .unreachable("asleep or closed · open \(companionName) on the device"))
    }

    /// `ready` is exactly `state == .ready`, for every state a row can take.
    func testReadyIsExactlyTheReadyState() {
        let probes: [SpanDACOutputs.Probe] = [.checking, .ready, .unavailable("x"), .unreachable("y"), .localNetworkDenied,
                                              .forgotten, .needsRepair("pairing broken  Enter to pair again")]
        for probe in probes {
            let row = spandacOutputRows(paired: [record(ipad, name: "Studio iPad")], seen: [], probes: [ipad: probe],
                                        pairing: nil, forgetPrompt: nil, selected: nil).first!
            XCTAssertEqual(row.ready, row.state == .ready, "\(probe)")
        }
    }

    func testThePairingAndForgetNotesAndStates() {
        let deadline = Date(timeIntervalSinceReferenceDate: 800_000_120)
        var state = SpanDACOutputs.PairingState(sourceID: other, name: "Kitchen iPad", phase: .connecting)
        func first() -> SpanDACOutputRow? {
            spandacOutputRows(paired: [], seen: [sighting(other, name: "Kitchen iPad", pairPort: 51456)], probes: [:],
                              pairing: state, forgetPrompt: nil, selected: nil).first
        }
        XCTAssertEqual(first()?.note, "pairing…")
        XCTAssertEqual(first()?.state, .connecting)
        state.phase = .confirming(deadline: deadline)
        XCTAssertEqual(first()?.note, "pairing · tap Allow on Kitchen iPad")
        XCTAssertEqual(first()?.state, .waitingForAllow(deadline: deadline))
        let forgetting = spandacOutputRows(paired: [record(ipad, name: "Studio iPad")], seen: [], probes: [ipad: .ready],
                                           pairing: nil, forgetPrompt: ipad, selected: nil)
        XCTAssertEqual(forgetting.first?.note, "forget? y / n")
        XCTAssertEqual(forgetting.first?.state, .forgetPrompt)
        XCTAssertEqual(forgetting.first?.ready, false)
    }

    /// The selected SpanDAC keeps a row even when it is neither paired nor
    /// seen, so the selection never vanishes from the tab.
    func testTheSelectedSpanDACAlwaysHasARow() {
        let rows = spandacOutputRows(paired: [], seen: [], probes: [:], pairing: nil, forgetPrompt: nil, selected: ipad)
        XCTAssertEqual(rows.map(\.sourceID), [ipad])
        XCTAssertEqual(rows.first?.note, "not paired · not found on this network")
        XCTAssertEqual(rows.first?.state, .unreachable("not found on this network"))
    }

    /// With no SpanDACs on the network, the tab is just the Mac's row
    /// followed by the Music.app section.
    func testWithNoSpanDACsTheTabIsJustTheMusicAppSection() {
        XCTAssertEqual(outputTabRows(speakerCount: 2, expanded: false, presetNames: []),
                       [.spandacMac, .speaker(0), .speaker(1), .eqPower, .eq])
        XCTAssertEqual(outputTabRows(speakerCount: 1, expanded: false, presetNames: [], spandacIDs: [ipad]),
                       [.spandacMac, .spandac(ipad), .speaker(0), .eqPower, .eq])
    }

    // MARK: - Probes

    func testOpeningTheTabAsksEachPairedSpanDACOnce() {
        let pairs = store()
        try! pairs.save(record(ipad, name: "Studio iPad"))
        try! pairs.save(record(other, name: "Kitchen iPad"))
        let o = outputs(pairs: pairs, reply: { $0 == self.ipad ? self.readyWithDAC : nil })
        o.activated()
        waitUntil { o.rows(selected: nil).allSatisfy { $0.note != "checking…" } }
        XCTAssertEqual(row(o, ipad)?.note, "ready")
        XCTAssertEqual(row(o, ipad)?.output, SourceOutputInfo(dac: .connected, name: "SSL 2+", maxRateHz: 192000))
        XCTAssertEqual(row(o, other)?.note, "asleep or closed · open \(companionName) on the device")
        XCTAssertEqual(row(o, other)?.state, .unreachable("asleep or closed · open \(companionName) on the device"))
    }

    /// A SpanDAC that answers with no DAC on its cable is not ready, with the
    /// reason on the row.
    func testANoDACAnswerIsNotReadyOnTheRow() {
        let pairs = store()
        try! pairs.save(record(ipad, name: "Studio iPad"))
        let o = outputs(pairs: pairs, reply: { _ in self.noDAC })
        o.activated()
        waitUntil { self.row(o, self.ipad)?.state != .checking }
        XCTAssertEqual(row(o, ipad)?.state, .notReady("plug in your DAC"))
        XCTAssertEqual(row(o, ipad)?.output?.dac, .notConnected)
    }

    /// An iPhone or iPad SpanDAC can lose its player too: its row reads not
    /// ready with the same platform-neutral sentence a failed play prints.
    func testAPlayerDisconnectedAnswerIsNotReadyOnTheNetworkRow() {
        let pairs = store()
        try! pairs.save(record(ipad, name: "Studio iPad"))
        let o = outputs(pairs: pairs, reply: { _ in self.playerDisconnected })
        o.activated()
        waitUntil { self.row(o, self.ipad)?.state != .checking }
        let sentence = "\(companionName) lost its connection to Apple Music's player. Relaunch \(companionName) to play again."
        XCTAssertEqual(row(o, ipad)?.state, .notReady(sentence))
        XCTAssertEqual(row(o, ipad)?.ready, false)
        XCTAssertEqual(row(o, ipad)?.note, sentence)
    }

    /// C-FORGOT: a TLS -9864 on a probe means the SpanDAC no longer knows this
    /// Mac. The row says so, and the local pair stays exactly as it was: a TLS
    /// alert is not authenticated, so it never deletes anything.
    func testUnknownIdentityShowsForgottenAndKeepsThePair() throws {
        let pairs = store()
        try pairs.save(record(ipad, name: "Studio iPad"))
        let path = dir + "/spandac/paired.json"
        let before = try Data(contentsOf: URL(fileURLWithPath: path))
        let o = outputsAnswering(pairs: pairs, answer: { _ in throw SourceAppError.link(.refused(-9864)) })
        o.activated()
        waitUntil { self.row(o, self.ipad)?.state == .forgotten }
        XCTAssertEqual(row(o, ipad)?.state, .forgotten)
        XCTAssertEqual(row(o, ipad)?.note, "forgot this Mac  Enter to pair again")
        XCTAssertEqual(row(o, ipad)?.paired, true)
        XCTAssertEqual(row(o, ipad)?.ready, false)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), before, "paired.json is byte-identical")
    }

    func testSecretMismatchShowsNeedsRepair() throws {
        for status: OSStatus in [-9820, -9846] {
            let pairs = SpanDACPairedStore(path: dir + "/spandac-\(-status)/paired.json")
            try pairs.save(record(ipad, name: "Studio iPad"))
            let o = outputsAnswering(pairs: pairs, answer: { _ in throw SourceAppError.link(.refused(status)) })
            o.activated()
            waitUntil { self.row(o, self.ipad)?.state != .checking }
            XCTAssertEqual(row(o, ipad)?.state, .needsRepair("pairing broken  Enter to pair again"), "\(status)")
            XCTAssertEqual(row(o, ipad)?.note, "pairing broken  Enter to pair again")
            XCTAssertEqual(pairs.pairs().map(\.sourceID), [ipad], "the pair is kept")
        }
    }

    /// A Local Network refusal is its own row, not "not seen  open SpanDAC on it";
    /// a plain timeout (asleep, or no answer) keeps its own words.
    func testLocalNetworkDeniedIsItsOwnRowAndATimeoutKeepsItsWords() {
        let pairs = store()
        try! pairs.save(record(ipad, name: "Studio iPad"))
        let denied = outputsAnswering(pairs: pairs, answer: { _ in throw SourceAppError.link(.localNetworkDenied) })
        denied.activated()
        waitUntil { self.row(denied, self.ipad)?.state != .checking }
        XCTAssertEqual(row(denied, ipad)?.state, .localNetworkBlocked)
        XCTAssertEqual(row(denied, ipad)?.note, "blocked  allow Local Network for your terminal in System Settings")
        XCTAssertEqual(row(denied, ipad)?.ready, false)
        XCTAssertEqual(pairs.pairs().map(\.sourceID), [ipad], "the pair is kept")

        let asleep = outputsAnswering(pairs: pairs, answer: { _ in throw SourceAppError.link(.asleep) })
        asleep.activated()
        waitUntil { self.row(asleep, self.ipad)?.state != .checking }
        XCTAssertEqual(row(asleep, ipad)?.state, .unreachable("asleep or closed · open \(companionName) on the device"))
        XCTAssertEqual(SpanDACOutputs.probe(for: .localNetworkDenied), .localNetworkDenied)
        XCTAssertEqual(SpanDACOutputs.probe(for: .asleep), .unreachable("asleep or closed · open \(companionName) on the device"))
    }

    /// A reply that never comes (or a close mid-request) stays "did not
    /// answer": it is not read as forgotten.
    func testNoAnswerIsNotForgotten() {
        let pairs = store()
        try! pairs.save(record(ipad, name: "Studio iPad"))
        let o = outputsAnswering(pairs: pairs, answer: { _ in throw SourceAppError.link(.noAnswer) })
        o.activated()
        waitUntil { self.row(o, self.ipad)?.state != .checking }
        XCTAssertEqual(row(o, ipad)?.state, .unreachable("did not answer in time"))
    }

    /// While the tab is shown (the scene touches every tick), each paired
    /// SpanDAC is asked again once its last answer is 5 s old. With no touch,
    /// no probe, however much time passes.
    func testPairedSpanDACsReprobeWhileTouchedAndStopWhenNot() {
        let pairs = store()
        try! pairs.save(record(ipad, name: "Studio iPad"))
        let clock = TestClock(), log = ProbeLog()
        let o = outputsAnswering(pairs: pairs, clock: { clock.now }, answer: { id in
            log.begin(id); defer { log.end() }
            return self.ready
        })
        o.activated()
        waitUntil { self.row(o, self.ipad)?.state == .ready }
        XCTAssertEqual(log.calls(ipad), 1)

        o.touch()
        clock.advance(4.9); o.touch()
        XCTAssertEqual(log.calls(ipad), 1, "not before 5 s")
        clock.advance(0.1); o.touch()
        waitUntil { log.calls(self.ipad) == 2 }
        XCTAssertEqual(log.calls(ipad), 2)
        waitUntil { !o.isProbing(self.ipad) }

        clock.advance(60)
        usleep(100_000)
        XCTAssertEqual(log.calls(ipad), 2, "no probes while the tab is not touched")
        o.touch()
        waitUntil { log.calls(self.ipad) == 3 }
        XCTAssertEqual(log.calls(ipad), 3)
        XCTAssertEqual(SpanDACOutputs.reprobeInterval, 5)
    }

    /// One probe in flight per SpanDAC: a slow answer is never overlapped by
    /// the next re-probe.
    func testReprobeNeverOverlapsForOneSpanDAC() {
        let pairs = store()
        try! pairs.save(record(ipad, name: "Studio iPad"))
        let clock = TestClock(), log = ProbeLog()
        let gate = DispatchSemaphore(value: 0)
        let o = outputsAnswering(pairs: pairs, clock: { clock.now }, answer: { id in
            log.begin(id); defer { log.end() }
            _ = gate.wait(timeout: .now() + 5)
            return self.ready
        })
        o.activated()
        waitUntil { log.calls(self.ipad) == 1 }
        XCTAssertEqual(log.calls(ipad), 1)
        XCTAssertTrue(o.isProbing(ipad))
        for _ in 0..<5 { clock.advance(10); o.touch() }
        o.activated()   // a fresh ask while one is in flight waits for it
        usleep(100_000)
        XCTAssertEqual(log.calls(ipad), 1, "nothing starts while one is in flight")
        gate.signal()
        waitUntil { log.calls(self.ipad) == 2 }
        XCTAssertEqual(log.calls(ipad), 2, "the fresh ask runs after the first answer")
        gate.signal()
        waitUntil { !o.isProbing(self.ipad) }
        XCTAssertFalse(o.isProbing(ipad))
        XCTAssertEqual(log.maxRunning, 1)
        XCTAssertEqual(row(o, ipad)?.state, .ready)
    }

    // MARK: - Pairing at once

    /// Enter on a SpanDAC that advertises `pair=1` connects at once: no
    /// waiting, no instruction to tap anything first. MusicTUI answers its
    /// own confirmation; the row counts down while the device asks Allow.
    func testAPairableSightingPairsAtOnce() throws {
        let pairs = store()
        let clock = TestClock()
        let browser = FakeSpanDACBrowser(), driver = FakePairingDriver(), posts = Posts()
        let o = outputs(pairs: pairs, browser: browser, driver: driver, posts: posts, clock: { clock.now },
                        reply: { _ in self.ready })
        o.touch()
        browser.emit([sighting(other, name: "Kitchen iPad", pairPort: 51456)])
        o.pair(other)
        XCTAssertEqual(driver.begun.count, 1, "connects at once")
        XCTAssertEqual(driver.begun.first?.port, 51456)
        XCTAssertEqual(driver.begun.first?.serviceName, other)
        XCTAssertEqual(driver.begun.first?.controllerName, "MusicTUI on Test Mac")
        XCTAssertEqual(driver.begun.first?.controllerID, try pairs.controllerID())
        XCTAssertEqual(row(o, other)?.state, .connecting)
        XCTAssertTrue(o.isPairing)

        driver.events?(.code("482 913", sourceName: "Kitchen iPad"))
        XCTAssertEqual(driver.handle.answers, [true], "MusicTUI answers its own confirmation automatically, with no prompt")
        XCTAssertFalse(o.awaitingAnswer, "nothing is asked on this Mac")
        driver.events?(.confirming)
        XCTAssertEqual(posts.texts.last, "Tap Allow on Kitchen iPad.")
        XCTAssertEqual(row(o, other)?.state,
                       .waitingForAllow(deadline: clock.now.addingTimeInterval(SpanDACPairingController.confirmTimeout)))

        XCTAssertNil(driver.save?(pairResult(other, name: "Kitchen iPad")), "the save succeeds")
        driver.events?(.finished(.success(pairResult(other, name: "Kitchen iPad"))))
        XCTAssertEqual(posts.texts.last, "Paired with Kitchen iPad. Checking the connection\u{2026}")
        XCTAssertEqual(pairs.pairs().map(\.sourceID), [other])
        XCTAssertFalse(o.isPairing)
        waitUntil { self.row(o, self.other)?.state == .ready }
        XCTAssertEqual(row(o, other)?.note, "ready", "a new pair is asked how it is at once")
    }

    /// `pairingPort == nil`: the device is not advertising pairing. Enter does
    /// nothing, and nothing tells the person to tap a button.
    func testASightingWithoutPairPortCannotPair() {
        let browser = FakeSpanDACBrowser(), driver = FakePairingDriver(), posts = Posts()
        let o = outputs(pairs: store(), browser: browser, driver: driver, posts: posts)
        o.touch()
        browser.emit([sighting(other, name: "Kitchen iPad")])
        o.pair(other)
        XCTAssertTrue(driver.begun.isEmpty)
        XCTAssertFalse(o.isPairing)
        XCTAssertEqual(posts.all.count, 0)
        XCTAssertEqual(row(o, other)?.state, .notPaired(pairable: false))
        XCTAssertEqual(row(o, other)?.note, "not paired · open \(companionName) on it to pair")
        o.pair(ipad)   // not seen at all
        XCTAssertTrue(driver.begun.isEmpty)
    }

    private final class Fired {
        private let lock = NSLock()
        private var _all: [(String, String)] = []
        var all: [(String, String)] { lock.lock(); defer { lock.unlock() }; return _all }
        func add(_ id: String, _ name: String) { lock.lock(); _all.append((id, name)); lock.unlock() }
    }

    private func pairToSuccess(_ o: SpanDACOutputs, _ browser: FakeSpanDACBrowser, _ driver: FakePairingDriver,
                               name: String = "Kitchen iPad", key: UInt8 = 3) {
        o.touch()
        browser.emit([sighting(other, name: name, pairPort: 51456)])
        o.pair(other)
        driver.events?(.code("482 913", sourceName: name))
        driver.events?(.confirming)
        XCTAssertNil(driver.save?(pairResult(other, name: name, key: key)))
        driver.events?(.finished(.success(pairResult(other, name: name, key: key))))
    }

    /// A pair that answers ready fires `onPairedAndReady` exactly once, from
    /// the scene's own `tick()`, and later ticks or re-probes do not fire it
    /// again.
    func testPairingSuccessThatIsReadyFiresPairedAndReadyOnce() {
        let clock = TestClock(), fired = Fired()
        let browser = FakeSpanDACBrowser(), driver = FakePairingDriver()
        let o = outputs(pairs: store(), browser: browser, driver: driver, clock: { clock.now }, reply: { _ in self.ready })
        o.onPairedAndReady = { fired.add($0, $1) }
        pairToSuccess(o, browser, driver)
        waitUntil { self.row(o, self.other)?.state == .ready }
        _ = o.tick()
        XCTAssertEqual(fired.all.map(\.0), [other])
        XCTAssertEqual(fired.all.map(\.1), ["Kitchen iPad"])
        clock.advance(10); o.touch()
        waitUntil { !o.isProbing(self.other) }
        _ = o.tick(); _ = o.tick()
        XCTAssertEqual(fired.all.count, 1, "exactly once")
    }

    func testPairingSuccessThatIsNotReadyFiresNothing() {
        let clock = TestClock(), fired = Fired()
        var answer = noDAC
        let lock = NSLock()
        let browser = FakeSpanDACBrowser(), driver = FakePairingDriver()
        let o = outputs(pairs: store(), browser: browser, driver: driver, clock: { clock.now },
                        reply: { _ in lock.lock(); defer { lock.unlock() }; return answer })
        o.onPairedAndReady = { fired.add($0, $1) }
        pairToSuccess(o, browser, driver)
        waitUntil { self.row(o, self.other)?.state == .notReady("plug in your DAC") }
        _ = o.tick()
        XCTAssertEqual(row(o, other)?.state, .notReady("plug in your DAC"))
        XCTAssertTrue(fired.all.isEmpty)
        // It turning ready later, by a re-probe, is not a pairing: still nothing.
        lock.lock(); answer = ready; lock.unlock()
        clock.advance(10); o.touch()
        waitUntil { self.row(o, self.other)?.state == .ready }
        _ = o.tick()
        XCTAssertTrue(fired.all.isEmpty)
    }

    func testEscWhileWaitingForAllowFiresNothingAndSavesNothing() {
        let fired = Fired()
        let pairs = store()
        let browser = FakeSpanDACBrowser(), driver = FakePairingDriver(), posts = Posts()
        let o = outputs(pairs: pairs, browser: browser, driver: driver, posts: posts, reply: { _ in self.ready })
        o.onPairedAndReady = { fired.add($0, $1) }
        o.touch()
        browser.emit([sighting(other, name: "Kitchen iPad", pairPort: 51456)])
        o.pair(other)
        driver.events?(.code("482 913", sourceName: "Kitchen iPad"))
        driver.events?(.confirming)
        XCTAssertTrue(o.cancel())
        XCTAssertTrue(driver.handle.cancelled)
        driver.events?(.finished(.failure(.cancelled)))
        _ = o.tick()
        XCTAssertFalse(o.isPairing)
        XCTAssertEqual(pairs.pairs(), [])
        XCTAssertTrue(fired.all.isEmpty)
        XCTAssertEqual(posts.texts.last, "Pairing cancelled; nothing was paired.")
        XCTAssertEqual(row(o, other)?.state, .notPaired(pairable: true))
    }

    /// Enter on a forgotten row pairs again (the discovery list allows a
    /// `sourceID` that is already in `paired.json`), and the new pair replaces
    /// the old one; the row leaves the forgotten state.
    func testPairingAForgottenSpanDACAgainReplacesThePair() throws {
        let pairs = store()
        try pairs.save(record(other, name: "Kitchen iPad"))
        let lock = NSLock()
        var forgotten = true
        let browser = FakeSpanDACBrowser(), driver = FakePairingDriver()
        let o = outputsAnswering(pairs: pairs, browser: browser, driver: driver, answer: { _ in
            lock.lock(); defer { lock.unlock() }
            if forgotten { throw SourceAppError.link(.refused(-9864)) }
            return self.ready
        })
        o.activated()
        waitUntil { self.row(o, self.other)?.state == .forgotten }
        XCTAssertEqual(row(o, other)?.state, .forgotten)

        lock.lock(); forgotten = false; lock.unlock()
        pairToSuccess(o, browser, driver, key: 9)
        XCTAssertEqual(driver.begun.count, 1)
        XCTAssertEqual(pairs.pairs().count, 1)
        XCTAssertEqual(pairs.pairs().first?.pairKey, Data(repeating: 9, count: 32), "the new pair replaced the old")
        waitUntil { self.row(o, self.other)?.state == .ready }
        XCTAssertEqual(row(o, other)?.state, .ready)
    }

    /// C-TXT: `pair=1` is a hint. A device that refuses (busy, too_many,
    /// closed) puts the row in `.notPairableNow` with its words, never back to
    /// pairable, until its TXT record changes or the person presses Enter.
    func testARefusedPairingMapsToNotPairableNowNeverPairable() {
        let cases: [(SpanDACPairFailure, String)] = [
            (.busy, "pairing with another Mac  try again in a moment"),
            (.tooMany, "asked this Mac to wait  try again shortly"),
            (.windowClosed, "not ready to pair  open \(companionName) on it"),
        ]
        for (failure, copy) in cases {
            let browser = FakeSpanDACBrowser(), driver = FakePairingDriver()
            let o = outputs(pairs: store(), browser: browser, driver: driver)
            o.touch()
            let advertised = sighting(other, name: "Kitchen iPad", pairPort: 51456)
            browser.emit([advertised])
            o.pair(other)
            driver.events?(.finished(.failure(failure)))
            XCTAssertEqual(row(o, other)?.state, .notPairableNow(copy), "\(failure)")
            XCTAssertEqual(row(o, other)?.note, copy)
            XCTAssertEqual(row(o, other)?.ready, false)

            browser.emit([advertised])
            XCTAssertEqual(row(o, other)?.state, .notPairableNow(copy), "an unchanged TXT keeps it")

            o.pair(other)
            XCTAssertEqual(driver.begun.count, 2, "Enter tries once more while pair=1 is advertised")
            driver.events?(.finished(.failure(failure)))
            XCTAssertEqual(row(o, other)?.state, .notPairableNow(copy))

            browser.emit([sighting(other, name: "Kitchen iPad")])
            XCTAssertEqual(row(o, other)?.state, .notPaired(pairable: false), "a changed TXT clears it")
        }
    }

    /// The device's person taps Don't Allow, or the key confirmation
    /// mismatches: nothing is saved and each failure is said in its own words.
    func testARejectionOrAMismatchSavesNothingAndSaysSo() {
        let pairs = store()
        let browser = FakeSpanDACBrowser(), driver = FakePairingDriver(), posts = Posts()
        let o = outputs(pairs: pairs, browser: browser, driver: driver, posts: posts)
        o.touch()
        browser.emit([sighting(other, name: "Kitchen iPad", pairPort: 51456)])
        o.pair(other)
        driver.events?(.code("482 913", sourceName: "Kitchen iPad"))
        XCTAssertEqual(driver.handle.answers, [true], "MusicTUI answers its own confirmation automatically")
        driver.events?(.finished(.failure(.notAllowed)))
        XCTAssertEqual(posts.all.last?.0, "The iPhone or iPad didn't allow this Mac; nothing was paired. Wait a minute, then press Enter on its row to try again.")
        XCTAssertEqual(posts.all.last?.1, true)
        XCTAssertEqual(pairs.pairs(), [])
        o.pair(other)
        driver.events?(.finished(.failure(.codesDiffer)))
        XCTAssertEqual(posts.all.last?.0, "The pairing check failed; nothing was paired. Press Enter on the device's row to try again.")
        XCTAssertEqual(posts.all.last?.1, true)
        XCTAssertEqual(pairs.pairs(), [])
        XCTAssertEqual(row(o, other)?.state, .notPaired(pairable: true))
    }

    func testEscCancelsAPairingInProgress() {
        let pairs = store()
        let browser = FakeSpanDACBrowser(), driver = FakePairingDriver(), posts = Posts()
        let o = outputs(pairs: pairs, browser: browser, driver: driver, posts: posts)
        o.touch()
        browser.emit([sighting(other, name: "Kitchen iPad", pairPort: 51456)])
        o.pair(other)
        XCTAssertTrue(o.cancel())
        XCTAssertTrue(driver.handle.cancelled)
    }

    /// No sentence or note this Mac shows names a Pair button or a window.
    func testNoSentenceMentionsAPairButtonOrAWindow() {
        let failures: [SpanDACPairFailure] = [.windowClosed, .busy, .tooMany, .version, .notAllowed, .codesDiffer, .timedOut,
                                              .broken("x"), .disconnected, .notSaved("x"), .cancelled]
        let links: [SpanDACLinkFailure] = [.notPaired, .pairingsUnavailable("x"), .notFound, .asleep,
                                           .refused(-9864), .refused(-9820), .refused(-9846), .refused(-9858),
                                           .refused(-1), .unsafeCipher, .noAnswer, .forgotten, .localNetworkDenied]
        var texts = failures.map(\.sentence) + links.map(\.sentence) + links.map(\.note)
        texts.append(SpanDACPairingController.failure(forSourceAbort: "too_many").sentence)
        let states = [SpanDACOutputs.PairingState(sourceID: other, name: "Kitchen iPad", phase: .connecting),
                      SpanDACOutputs.PairingState(sourceID: other, name: "Kitchen iPad", phase: .confirming(deadline: Date()))]
        texts += states.map(\.note)
        for text in texts {
            let lower = text.lowercased()
            XCTAssertFalse(lower.contains("window"), text)
            XCTAssertFalse(lower.contains("pair with musictui"), text)
            XCTAssertFalse(lower.contains("tap pair"), text)
            XCTAssertFalse(lower.contains("pair button"), text)
        }
        XCTAssertEqual(SpanDACPairFailure.windowClosed.sentence, "\(companionName) is not ready to pair; open it on the device.")
        XCTAssertEqual(SpanDACPairFailure.tooMany.sentence, "\(companionName) asked this Mac to wait before pairing again.")
        XCTAssertEqual(SpanDACPairingController.failure(forSourceAbort: "too_many"), .tooMany)
    }

    // MARK: - Forget

    /// `f`, then y: this Mac's copy goes, and any connection this process has
    /// open to it is cancelled. n keeps it.
    func testForgetAsksThenDeletesAndCancelsOpenConnections() {
        let pairs = store()
        try! pairs.save(record(ipad, name: "Studio iPad"))
        let registry = SpanDACLinkRegistry(), posts = Posts()
        var cancelled = 0
        _ = registry.register(ipad) { cancelled += 1 }
        let o = outputs(pairs: pairs, posts: posts, registry: registry)
        o.activated()
        o.askToForget(ipad)
        XCTAssertTrue(o.awaitingAnswer)
        XCTAssertEqual(posts.texts.last, "Forget Studio iPad? y / n")
        o.answer(false)
        XCTAssertEqual(pairs.pairs().count, 1)
        XCTAssertEqual(cancelled, 0)

        o.askToForget(ipad)
        o.answer(true)
        XCTAssertEqual(pairs.pairs(), [])
        XCTAssertEqual(cancelled, 1)
        XCTAssertEqual(posts.texts.last, "Forgot Studio iPad. Remove this Mac in \(companionName) on Studio iPad too.")
    }

    // MARK: - Discovery runs only while it is wanted

    func testTheBrowserStopsWhenTheTabIsNoLongerTouched() {
        let browser = FakeSpanDACBrowser()
        let o = outputs(pairs: store(), browser: browser)
        o.touch()
        o.touch()
        XCTAssertEqual(browser.starts, 1)
        XCTAssertTrue(browser.running)
        waitUntil(5) { !browser.running }
        XCTAssertFalse(browser.running, "the browser must stop once the Output tab stops touching it")
        o.touch()
        XCTAssertEqual(browser.starts, 2)
    }

    // MARK: - The Output tab scene

    // The scene's side of the SPANDAC section. Row states are set directly on
    // a fake (`FakeSpanDACOutputs`), the way discovery and pairing fill them;
    // pair-then-play is driven by calling `onPairedAndReady` directly. Every
    // switch here starts from a SpanDAC, so the outgoing pause goes through a
    // stub and never reaches Music.app. Every scene here starts after the
    // person switched MusicTUI to SpanDAC (`makeOutputTabScene`'s default), so
    // the SPANDAC section ends with "Stop using SpanDAC for music data".

    private final class Finished {
        private let lock = NSLock()
        private var _count = 0
        var count: Int { lock.lock(); defer { lock.unlock() }; return _count }
        func bump() { lock.lock(); _count += 1; lock.unlock() }
    }

    private func watch(_ s: SpeakersScene) -> Finished {
        let finished = Finished()
        s.selectModeFinishedForTest = { finished.bump() }
        return finished
    }

    private func waitFor(_ finished: Finished, count: Int, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while finished.count < count && Date() < deadline { usleep(10_000) }
        return finished.count >= count
    }

    private func scene(mode: PlaybackMode, outputs: SpanDACOutputsDriving?, status: StatusStore = StatusStore(),
                       speakers: [[String: Any]] = [],
                       macReply: @escaping () throws -> String = { outputTabReadyReply },
                       network: @escaping (String) -> SourceAppClient = { _ in
                           SourceAppClient(path: "/fake", transport: { _, _ in outputTabReadyReply })
                       },
                       clock: @escaping () -> Date = Date.init,
                       backend: AppleScriptBackend = AppleScriptBackend(executable: "/usr/bin/true"),
                       actions: ActionRunner? = nil) -> SpeakersScene {
        let s = makeOutputTabScene(dir: dir, mode: mode, spandac: outputs, speakers: speakers, status: status,
                                   macReply: macReply, network: network, clock: clock,
                                   backend: backend, actions: actions)
        settleOutputTab(s, speakers: speakers.count)
        return s
    }

    private func put(_ s: SpeakersScene, at index: Int) {
        _ = s.handle(.home)
        for _ in 0..<index { _ = s.handle(.down) }
    }

    private func screen(_ s: SpeakersScene, width: Int = 100) -> [String] {
        screenText(s.render(frame: shellLayout(width: width, height: 30), snapshot: outputTabSnapshot()),
                   width: width, height: 30)
    }

    private func modeOnDisk() -> PlaybackMode { PlaybackModeStore(path: dir + "/mode.json").mode() }
    private func modeBytes() -> Data? { FileManager.default.contents(atPath: dir + "/mode.json") }

    private let unknownDAC = SourceOutputInfo(dac: .unknown, name: nil, maxRateHz: nil)
    private let ssl = SourceOutputInfo(dac: .connected, name: "SSL 2+", maxRateHz: 192_000)

    func testSpanDACSectionComesFirstWithTheMacAsRowOne() {
        let fake = FakeSpanDACOutputs([spandacRow(ipad, "Studio iPad", .ready)])
        let s = scene(mode: .source, outputs: fake, speakers: [["name": "Kitchen", "selected": true, "volume": 50]])
        let lines = screen(s)
        func line(_ needle: String) -> Int? { lines.firstIndex { $0.contains(needle) } }
        guard let header = line("MUSICTUI COMPANION"), let mac = line("1  Studio Mac"), let pad = line("2  Studio iPad"),
              let music = lines.firstIndex(where: { $0.contains("MUSICTUI") && !$0.contains("MUSICTUI COMPANION") }), let kitchen = line("Kitchen") else {
            return XCTFail(lines.joined(separator: "\n"))
        }
        XCTAssertLessThan(header, mac)
        XCTAssertLessThan(mac, pad)
        XCTAssertLessThan(pad, music)
        XCTAssertLessThan(music, kitchen)
        XCTAssertTrue(lines[header].contains("lossless to your DAC \u{00B7} pick one and it plays there"))
        XCTAssertEqual(outputTabRows(speakerCount: 1, expanded: false, presetNames: [], spandacIDs: [ipad]).first,
                       .spandacMac)
        // The cursor starts on row 1, this Mac.
        XCTAssertEqual(s.footerHint, "\u{2191}\u{2193} Move   Enter Play here   e EQ")
    }

    func testNetworkRowsAreKeyedBySourceIDNotName() {
        let fake = FakeSpanDACOutputs([spandacRow(ipad, "iPad", .ready), spandacRow(other, "iPad", .ready)])
        let s = scene(mode: .source, outputs: fake)
        XCTAssertEqual(screen(s).filter { $0.contains("  iPad ") }.count, 2, "same-name devices are never merged")

        // The cursor is on the second iPad; the rows swap; Enter still means
        // that one, by sourceID.
        put(s, at: 2)
        fake.set([spandacRow(other, "iPad", .ready), spandacRow(ipad, "iPad", .ready)])
        _ = s.tick(snapshot: outputTabSnapshot())
        let finished = watch(s)
        XCTAssertEqual(s.handle(.enter), .redraw)
        XCTAssertTrue(waitFor(finished, count: 1))
        XCTAssertEqual(modeOnDisk(), .networkSource(other))
    }

    func testNumberKeysAreNotConsumedByTheOutputTab() {
        let fake = FakeSpanDACOutputs([spandacRow(ipad, "Studio iPad", .ready),
                                       spandacRow(other, "Kitchen iPad", .notPaired(pairable: true), paired: false)])
        let s = scene(mode: .source, outputs: fake)
        let before = modeBytes()
        let finished = watch(s)
        for n in 1...9 {
            XCTAssertEqual(resolveGlobalKey(.char(Character(String(n)))), .switchScene(n),
                           "number keys stay tab switching; the row numbers are labels")
            XCTAssertEqual(s.handle(.char(Character(String(n)))), .none)
        }
        usleep(300_000)
        XCTAssertEqual(finished.count, 0)
        XCTAssertEqual(fake.pairCalls, [])
        XCTAssertEqual(modeBytes(), before)
    }

    func testEnterOnAReadyRowSwitchesInOneAction() {
        let status = StatusStore()
        let fake = FakeSpanDACOutputs([spandacRow(ipad, "Studio iPad", .ready)])
        let s = scene(mode: .source, outputs: fake, status: status)
        put(s, at: 1)
        let finished = watch(s)
        XCTAssertEqual(s.handle(.enter), .redraw)
        XCTAssertTrue(waitFor(finished, count: 1))
        XCTAssertEqual(modeOnDisk(), .networkSource(ipad))
        XCTAssertEqual(status.current()?.text, "Output: \(companionName) \u{00B7} Studio iPad")
        usleep(200_000)
        XCTAssertEqual(finished.count, 1, "one Enter, one switch: no separate mode row to choose first")
        XCTAssertEqual(fake.pairCalls, [])

        // Row 1, this Mac, the same way.
        put(s, at: 0)
        XCTAssertEqual(s.handle(.enter), .redraw)
        XCTAssertTrue(waitFor(finished, count: 2))
        XCTAssertEqual(modeOnDisk(), .musicApp, "the Mac row is the MusicTUI output to the DAC")
    }

    func testEnterOnANotReadyRowDoesNothing() {
        let status = StatusStore()
        let fake = FakeSpanDACOutputs()
        let s = scene(mode: .source, outputs: fake, status: status)
        let finished = watch(s)
        let states: [SpanDACRowState] = [
            .checking, .notReady("plug in your DAC"), .unreachable("asleep"), .connecting,
            .notPaired(pairable: false), .localNetworkBlocked,
            .waitingForAllow(deadline: Date().addingTimeInterval(100)), .forgetPrompt,
        ]
        let before = modeBytes()
        for state in states {
            fake.set([spandacRow(ipad, "Studio iPad", state)])
            _ = s.tick(snapshot: outputTabSnapshot())
            put(s, at: 1)
            XCTAssertEqual(s.handle(.enter), .none, "\(state)")
        }
        usleep(300_000)
        XCTAssertEqual(finished.count, 0, "no switch was attempted")
        XCTAssertEqual(fake.pairCalls, [])
        XCTAssertEqual(modeBytes(), before, "mode.json unchanged")
        XCTAssertNil(status.current(), "no toast: the reason is on the row")

        // Row 1 when this Mac's SpanDAC is not running.
        let fake2 = FakeSpanDACOutputs([spandacRow(ipad, "Studio iPad", .ready)])
        let s2 = scene(mode: .networkSource(ipad), outputs: fake2,
                       macReply: { throw SourceAppError.notRunning })
        let finished2 = watch(s2)
        let before2 = modeBytes()
        put(s2, at: 0)
        XCTAssertEqual(s2.handle(.enter), .none)
        usleep(300_000)
        XCTAssertEqual(finished2.count, 0)
        XCTAssertEqual(modeBytes(), before2)
    }

    func testAnUnknownDACRefusesEnterAndTheSwitch() throws {
        // A network row whose status said the DAC is unknown.
        let fake = FakeSpanDACOutputs([spandacRow(ipad, "Studio iPad", .checking, output: unknownDAC)])
        let s = scene(mode: .source, outputs: fake)
        let finished = watch(s)
        let before = modeBytes()
        put(s, at: 1)
        XCTAssertEqual(s.handle(.enter), .none)
        XCTAssertTrue(screen(s).contains { $0.contains("Studio iPad") && $0.contains("checking the DAC") })

        // Row 1: this Mac's status says the DAC is unknown.
        fake.set([spandacRow(other, "Kitchen iPad", .ready)])
        _ = s.tick(snapshot: outputTabSnapshot())
        put(s, at: 1)
        XCTAssertEqual(s.handle(.enter), .redraw)
        XCTAssertTrue(waitFor(finished, count: 1))
        XCTAssertEqual(modeOnDisk(), .networkSource(other))
        let onKitchen = modeBytes()
        s.deliverMacStatusForTest(readiness: .ready, output: unknownDAC)
        _ = s.tick(snapshot: outputTabSnapshot())
        put(s, at: 0)
        XCTAssertEqual(s.handle(.enter), .none)
        XCTAssertTrue(screen(s).contains { $0.contains("Studio Mac") && $0.contains("checking the DAC") })
        usleep(300_000)
        XCTAssertEqual(finished.count, 1, "the unknown DAC was never switched to")
        XCTAssertEqual(modeBytes(), onKitchen)
        XCTAssertNotEqual(before, onKitchen)

        // The switch itself refuses that readiness, for either kind of SpanDAC.
        let routing = RoutingCoordinator(store: PlaybackModeStore(path: dir + "/mode.json"), surface: .tui,
                                         makeSourceFor: { _ in .failing(.notPaired) })
        for target in [PlaybackMode.source, .networkSource(ipad)] {
            XCTAssertThrowsError(try routing.switchMode(
                to: target,
                readiness: { .unavailable("\(companionName) is still checking for a DAC") },
                pauseOutgoing: { _ in XCTFail("nothing may be paused"); return false },
                dropQueue: { _ in XCTFail("nothing may be dropped") }))
        }
        XCTAssertEqual(modeBytes(), onKitchen, "mode.json unchanged")
    }

    func testEnterOnAPairableRowPairsAndSwitchesOnlyAfterPairedAndReady() {
        let status = StatusStore()
        let fake = FakeSpanDACOutputs([spandacRow(other, "Kitchen iPad", .notPaired(pairable: true), paired: false)])
        let s = scene(mode: .source, outputs: fake, status: status)
        let finished = watch(s)
        put(s, at: 1)
        XCTAssertEqual(s.handle(.enter), .redraw)
        XCTAssertEqual(fake.pairCalls, [other])
        usleep(300_000)
        XCTAssertEqual(finished.count, 0, "pairing alone never switches")
        XCTAssertEqual(modeOnDisk(), .source)

        fake.onPairedAndReady?(other, "Kitchen iPad")
        XCTAssertTrue(waitFor(finished, count: 1))
        XCTAssertEqual(modeOnDisk(), .networkSource(other), "exactly that sourceID")
        XCTAssertEqual(status.current()?.text, "Output: \(companionName) \u{00B7} Kitchen iPad")

        // A forgotten or broken pair pairs again the same way, and a device
        // that just refused gets one more try per Enter (pairing itself
        // decides whether the device still invites it).
        for state in [SpanDACRowState.forgotten, .needsRepair("pairing broken"),
                      .notPairableNow("busy"), .notPairableNow("too_many"), .notPairableNow("closed")] {
            fake.set([spandacRow(ipad, "Studio iPad", state)])
            _ = s.tick(snapshot: outputTabSnapshot())
            put(s, at: 1)
            XCTAssertEqual(s.handle(.enter), .redraw, "\(state)")
        }
        XCTAssertEqual(fake.pairCalls, [other] + Array(repeating: ipad, count: 5))
    }

    func testPairedAndReadyDoesNotSwitchIfTheOutputChangedMeanwhile() {
        let status = StatusStore()
        let fake = FakeSpanDACOutputs([spandacRow(other, "Kitchen iPad", .notPaired(pairable: true), paired: false),
                                       spandacRow(ipad, "Studio iPad", .ready)])
        let s = scene(mode: .source, outputs: fake, status: status)
        let finished = watch(s)
        put(s, at: 1)
        XCTAssertEqual(s.handle(.enter), .redraw)
        XCTAssertEqual(fake.pairCalls, [other])

        // Meanwhile the person picks another SpanDAC.
        put(s, at: 2)
        XCTAssertEqual(s.handle(.enter), .redraw)
        XCTAssertTrue(waitFor(finished, count: 1))
        XCTAssertEqual(modeOnDisk(), .networkSource(ipad))

        fake.onPairedAndReady?(other, "Kitchen iPad")
        usleep(200_000)
        XCTAssertEqual(finished.count, 1, "the later choice ended the pairing's own switch")
        XCTAssertEqual(modeOnDisk(), .networkSource(ipad), "the later choice stands")
        XCTAssertEqual(status.current()?.text, "Paired with Kitchen iPad. Press Enter to play there.")

        // A pair this tab did not start never switches either.
        fake.onPairedAndReady?(other, "Kitchen iPad")
        usleep(200_000)
        XCTAssertEqual(modeOnDisk(), .networkSource(ipad))
        XCTAssertEqual(status.current()?.text, "Paired with Kitchen iPad. Press Enter to play there.")
    }

    func testEnterOnASpeakerWhileSpanDACIsSelectedSwitchesToMusicAppOnly() {
        let status = StatusStore()
        let s = scene(mode: .source, outputs: FakeSpanDACOutputs(), status: status,
                      speakers: [["name": "Kitchen", "selected": false, "volume": 40]])
        XCTAssertTrue(screen(s).contains { $0.contains("MUSICTUI") && $0.contains("Enter on a speaker switches back") })
        let finished = watch(s)
        // Row 2: "Stop using SpanDAC for music data" ends the SPANDAC section.
        put(s, at: 2)
        XCTAssertEqual(s.handle(.enter), .redraw)
        XCTAssertTrue(waitFor(finished, count: 1))
        XCTAssertEqual(modeOnDisk(), .musicApp)
        XCTAssertEqual(status.current()?.text, "Output: MusicTUI")
        XCTAssertEqual(s.speakerRowsForTest.map(\.active), [false], "the speaker was not toggled too")
    }

    /// The Mac's sound output stays where SpanDAC put it when MusicTUI is picked
    /// again (seen live 2026-11-03). Nothing restores it yet, so the line says
    /// where the sound is going and how to change it (Anthony 2026-11-06 11:30).
    /// Also when SpanDAC's licence is not serving: the output fact still holds
    /// (Codex 2cb5eca0).
    func testSwitchingBackToMusicTUISaysTheMacsSoundIsStillOnTheDAC() {
        let notServing = #"{"ok":true,"status":{"playback":"idle","authorization":"authorized","contract":3,"capabilities":[],"licence":{"serving":false,"state":"none","text":"Licence text."},"output":{"dac":"connected","name":"SSL 2+","max_rate_hz":192000}}}"#
        for reply in [readyWithDAC, notServing] {
            let status = StatusStore()
            let s = scene(mode: .source, outputs: FakeSpanDACOutputs(), status: status,
                          speakers: [["name": "Kitchen", "selected": false, "volume": 40]],
                          macReply: { reply })
            let finished = watch(s)
            put(s, at: 2)
            XCTAssertEqual(s.handle(.enter), .redraw)
            XCTAssertTrue(waitFor(finished, count: 1))
            XCTAssertEqual(modeOnDisk(), .musicApp)
            XCTAssertEqual(status.current()?.text,
                           "Mac sound still on DAC; check Sound settings (SSL 2+).", reply)
        }
    }

    func testTheMacSoundLineFitsTheFooterAt80Columns() {
        XCTAssertEqual(musicTUIOutputLine(nil), "Output: MusicTUI")
        XCTAssertEqual(musicTUIOutputLine(SourceOutputInfo(dac: .notConnected, name: nil, maxRateHz: nil)), "Output: MusicTUI")
        XCTAssertEqual(musicTUIOutputLine(SourceOutputInfo(dac: .connected, name: nil, maxRateHz: nil)),
                       "Mac sound still on DAC; check Sound settings.")
        // As the footer renders it (cut at width - 4, Shell.swift): the fact
        // and the remedy survive a long device name at 50 columns; the name
        // shows when there is room.
        let ssl = SourceOutputInfo(dac: .connected, name: "SSL 2+", maxRateHz: 192_000)
        let long = SourceOutputInfo(dac: .connected, name: "External USB Audio Device With A Long Name", maxRateHz: nil)
        for width in [50, 60, 80] {
            for out in [ssl, long] {
                XCTAssertTrue(truncText(musicTUIOutputLine(out), to: width - 4)
                                .hasPrefix("Mac sound still on DAC; check Sound settings"), "\(width)")
            }
        }
        XCTAssertEqual(truncText(musicTUIOutputLine(ssl), to: 76), "Mac sound still on DAC; check Sound settings (SSL 2+).")
        XCTAssertGreaterThan(macSoundNoticeSeconds, 3, "it carries an instruction, so it outlasts an ordinary toast")
    }

    func testEnterOnASpeakerInMusicAppTogglesItAsBefore() {
        let s = scene(mode: .musicApp, outputs: FakeSpanDACOutputs(),
                      speakers: [["name": "Kitchen", "selected": false, "volume": 40]])
        XCTAssertFalse(screen(s).contains { $0.contains("switches back") })
        let finished = watch(s)
        let before = modeBytes()
        put(s, at: 2)
        XCTAssertEqual(s.handle(.enter), .redraw)
        XCTAssertEqual(s.speakerRowsForTest.map(\.active), [true])
        usleep(300_000)
        XCTAssertEqual(finished.count, 0, "a speaker toggle is not a switch")
        XCTAssertEqual(modeBytes(), before)
    }

    func testMusicAppIsReachableWithNoSpeakers() {
        let s = scene(mode: .source, outputs: FakeSpanDACOutputs())
        XCTAssertEqual(outputTabRows(speakerCount: 0, expanded: false, presetNames: []),
                       [.spandacMac, .musicApp, .eqPower, .eq])
        XCTAssertTrue(screen(s).contains { $0.contains("MusicTUI") && $0.contains("this Mac") })
        let finished = watch(s)
        put(s, at: 2)
        XCTAssertEqual(s.handle(.enter), .redraw)
        XCTAssertTrue(waitFor(finished, count: 1))
        XCTAssertEqual(modeOnDisk(), .musicApp)
    }

    func testTheOldModeRowsAndPairHintAreGone() {
        let fake = FakeSpanDACOutputs([spandacRow(other, "Kitchen iPad", .notPaired(pairable: true), paired: false)])
        let s = scene(mode: .source, outputs: fake, speakers: [["name": "Kitchen", "selected": true, "volume": 50]])
        for width in [100, 60] {
            let text = screen(s, width: width).joined(separator: "\n")
            XCTAssertFalse(text.contains("\(companionName) on this Mac"), text)
            XCTAssertFalse(text.contains("Select a \(companionName) and press Enter to pair"), text)
            XCTAssertFalse(text.contains("AirPlay Outputs"), text)
            XCTAssertFalse(text.contains("tap Pair"), text)
        }
        let rows = outputTabRows(speakerCount: 1, expanded: false, presetNames: [], spandacIDs: [other])
        XCTAssertEqual(rows.prefix(3), [.spandacMac, .spandac(other), .speaker(0)])
    }

    func testTopLineNamesTheActiveSpeakersOrTheSpanDACPath() {
        let speakers: [[String: Any]] = [
            ["name": "Kitchen", "selected": true, "volume": 50],
            ["name": "Office", "selected": false, "volume": 50],
            ["name": "Living Room", "selected": true, "volume": 50],
        ]
        let music = scene(mode: .musicApp, outputs: FakeSpanDACOutputs(), speakers: speakers)
        XCTAssertEqual(screen(music).first { !$0.isEmpty }?.trimmingCharacters(in: .whitespaces),
                       "Playing through  MusicTUI \u{2192} Kitchen, Living Room")

        let fake = FakeSpanDACOutputs([spandacRow(ipad, "Studio iPad", .ready, output: ssl)])
        let network = scene(mode: .networkSource(ipad), outputs: fake)
        XCTAssertEqual(screen(network).first { !$0.isEmpty }?.trimmingCharacters(in: .whitespaces),
                       "Playing through  \(companionName) \u{2192} Studio iPad \u{2192} SSL 2+ \u{00B7} 192 kHz")

        // No rate known: that part is left out.
        fake.set([spandacRow(ipad, "Studio iPad", .ready,
                             output: SourceOutputInfo(dac: .connected, name: "SSL 2+", maxRateHz: nil))])
        _ = network.tick(snapshot: outputTabSnapshot())
        XCTAssertEqual(screen(network).first { !$0.isEmpty }?.trimmingCharacters(in: .whitespaces),
                       "Playing through  \(companionName) \u{2192} Studio iPad \u{2192} SSL 2+")

        // Not ready: the line says why, and the output stays where it is.
        fake.set([spandacRow(ipad, "Studio iPad", .notReady("plug in your DAC"),
                             output: SourceOutputInfo(dac: .notConnected, name: nil, maxRateHz: nil))])
        _ = network.tick(snapshot: outputTabSnapshot())
        let top = screen(network).first { !$0.isEmpty } ?? ""
        XCTAssertTrue(top.contains("\(companionName) \u{2192} Studio iPad"), top)
        XCTAssertTrue(top.contains("not ready  plug in your DAC"), top)
        XCTAssertEqual(modeOnDisk(), .networkSource(ipad))

        // This Mac's SpanDAC, from its own status.
        let mac = scene(mode: .source, outputs: FakeSpanDACOutputs())
        mac.deliverMacStatusForTest(readiness: .ready, output: ssl)
        _ = mac.tick(snapshot: outputTabSnapshot())
        XCTAssertEqual(screen(mac).first { !$0.isEmpty }?.trimmingCharacters(in: .whitespaces),
                       "Playing through  \(companionName) \u{2192} Studio Mac \u{2192} SSL 2+ \u{00B7} 192 kHz")
    }

    func testNoFallbackWhenTheSelectedSpanDACBecomesUnavailable() {
        let fake = FakeSpanDACOutputs([spandacRow(ipad, "Studio iPad", .ready)])
        let s = scene(mode: .networkSource(ipad), outputs: fake)
        let finished = watch(s)
        let before = modeBytes()
        fake.set([spandacRow(ipad, "Studio iPad", .unreachable("asleep"))])
        for _ in 0..<20 { _ = s.tick(snapshot: outputTabSnapshot()); usleep(20_000) }
        XCTAssertTrue((screen(s).first { !$0.isEmpty } ?? "").contains("not seen"))
        XCTAssertEqual(finished.count, 0, "nothing switched on its own")
        XCTAssertEqual(modeBytes(), before)

        // This Mac's SpanDAC stops answering while selected: the same.
        var clock = Date()
        let lock = NSLock()
        var running = true
        let mac = scene(mode: .source, outputs: FakeSpanDACOutputs(),
                        macReply: {
                            lock.lock(); defer { lock.unlock() }
                            if running { return outputTabReadyReply }
                            throw SourceAppError.notRunning
                        },
                        clock: { clock })
        XCTAssertEqual(mac.bridgeReadinessForTest, .ready)
        let macFinished = watch(mac)
        let macBefore = modeBytes()
        lock.lock(); running = false; lock.unlock()
        clock = clock.addingTimeInterval(SpeakersScene.macReprobeInterval)
        let deadline = Date().addingTimeInterval(3)
        while mac.bridgeReadinessForTest == .ready && Date() < deadline {
            _ = mac.tick(snapshot: outputTabSnapshot()); usleep(10_000)
        }
        XCTAssertEqual(mac.bridgeReadinessForTest, .notRunning)
        XCTAssertEqual(macFinished.count, 0)
        XCTAssertEqual(modeBytes(), macBefore)
        XCTAssertEqual(modeOnDisk(), .source)
    }

    func testFooterFollowsTheRowUnderTheCursor() {
        let fake = FakeSpanDACOutputs([spandacRow(ipad, "Studio iPad", .ready),
                                       spandacRow(other, "Kitchen iPad", .notPaired(pairable: true), paired: false)])
        let s = scene(mode: .source, outputs: fake, speakers: [["name": "Kitchen", "selected": true, "volume": 50]])
        let move = "\u{2191}\u{2193} Move", always = "e EQ"
        put(s, at: 0)
        XCTAssertEqual(s.footerHint, "\(move)   Enter Play here   \(always)")
        put(s, at: 1)
        XCTAssertEqual(s.footerHint, "\(move)   Enter Play here   f Forget   \(always)", "f only when paired")
        put(s, at: 2)
        XCTAssertEqual(s.footerHint, "\(move)   Enter Play here   \(always)")
        put(s, at: 3)
        XCTAssertEqual(s.footerHint, "\(move)   Enter Stop using \(companionShortName)   \(always)")
        put(s, at: 4)
        XCTAssertEqual(s.footerHint, "\(move)   Enter Use MusicTUI   \(always)", "volume is refused on a \(companionName) output, so the hint is not offered")
        fake.isPairing = true
        XCTAssertEqual(s.footerHint, "Esc Cancel pairing")
        fake.isPairing = false
        fake.awaitingAnswer = true
        XCTAssertEqual(s.footerHint, "y Yes  n No  Esc Cancel")

        let music = scene(mode: .musicApp, outputs: FakeSpanDACOutputs(),
                          speakers: [["name": "Kitchen", "selected": true, "volume": 50]])
        put(music, at: 2)
        XCTAssertEqual(music.footerHint, "\(move)   Enter Toggle   \u{2190}\u{2192} Volume   \(always)")
    }

    // MARK: - Per-speaker volume obeys the routing contract

    /// A stand-in for osascript that appends each script (`$2`, after `-e`) to
    /// a file and exits 0. Tests never reach the real interpreter.
    private func recordingBackend() throws -> (AppleScriptBackend, scripts: () -> [String]) {
        let fake = dir + "/osascript"
        let record = dir + "/scripts.txt"
        // Answers "set" as Music does to the Output tab's checked volume write.
        try "#!/bin/sh\nprintf '%s\\n--END--\\n' \"$2\" >> '\(record)'\necho set\n".write(toFile: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake)
        return (AppleScriptBackend(executable: fake), {
            ((try? String(contentsOfFile: record, encoding: .utf8)) ?? "")
                .components(separatedBy: "\n--END--\n").filter { !$0.isEmpty }
        })
    }

    private func kitchenVolume(_ s: SpeakersScene) -> Int? { s.speakerRowsForTest.first { $0.name == "Kitchen" }?.volume }

    private let kitchen: [[String: Any]] = [["name": "Kitchen", "selected": true, "volume": 50]]

    func testArrowsOnASpeakerRowWriteNothingAndRefuseWhileSpanDACIsSelected() throws {
        let (backend, scripts) = try recordingBackend()
        let status = StatusStore()
        let actions = ActionRunner(status: status)
        let s = scene(mode: .source, outputs: FakeSpanDACOutputs(), status: status, speakers: kitchen,
                      backend: backend, actions: actions)
        put(s, at: 2)
        XCTAssertEqual(s.footerHint.contains("Enter Use MusicTUI"), true, "the cursor is on the Kitchen row: \(s.footerHint)")
        for key in [KeyPress.right, .left] {
            _ = s.handle(key)
            actions.waitUntilIdle()
            XCTAssertEqual(scripts(), [], "no AppleScript is sent while \(companionName) is selected (\(key))")
            XCTAssertEqual(kitchenVolume(s), 50, "the bar does not move (\(key))")
            let toast = status.current()
            XCTAssertEqual(toast?.text, "Volume is MusicTUI only; \(companionName) plays at the Mac's output level.")
            XCTAssertEqual(toast?.isError, true)
        }
    }

    func testRightOnASpeakerRowSetsTheVolumeWhileMusicTUIIsSelected() throws {
        let (backend, scripts) = try recordingBackend()
        let status = StatusStore()
        let actions = ActionRunner(status: status)
        let s = scene(mode: .musicApp, outputs: FakeSpanDACOutputs(), status: status, speakers: kitchen,
                      backend: backend, actions: actions)
        put(s, at: 2)
        _ = s.handle(.right)
        actions.waitUntilIdle()
        XCTAssertEqual(kitchenVolume(s), 55)
        let sent = scripts()
        XCTAssertEqual(sent.count, 1, "\(sent)")
        XCTAssertTrue(sent.first?.contains(#"set sound volume of AirPlay device "Kitchen" to 55"#) == true, "\(sent)")
        XCTAssertNil(status.current(), "a normal change posts nothing")
    }

    func testSpeakerRowFooterOffersVolumeOnlyWhereItIsAllowed() {
        let spandac = scene(mode: .source, outputs: FakeSpanDACOutputs(), speakers: kitchen)
        put(spandac, at: 2)
        XCTAssertFalse(spandac.footerHint.contains("Volume"), spandac.footerHint)
        let music = scene(mode: .musicApp, outputs: FakeSpanDACOutputs(), speakers: kitchen)
        put(music, at: 2)
        XCTAssertTrue(music.footerHint.contains("\u{2190}\u{2192} Volume"), music.footerHint)
    }
}
