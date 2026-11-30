// Pairing MusicTUI with SpanDAC on this Mac, from the Output tab (score M2).
//
// The same `spandac-pair/1` session the iPhone and iPad use, aimed at
// 127.0.0.1 instead of a Bonjour service: Enter on this Mac's row (or `p`
// while the control socket still works) brings SpanDAC forward, because
// SpanDAC opens its pairing gate only while it is the active app; then the
// pairing port 47322 is polled for up to five seconds, and the session runs
// over `SpanDACNetworkPairing(fixedHost: "127.0.0.1")`. SpanDAC's window shows
// Allow / Don't allow (no code on this Mac, ruling 2026-11-29); MusicTUI
// answers its own side at once, exactly as the network flow does, and the row
// says "Click Allow in SpanDAC on this Mac  m:ss left" until the person does.
//
// **One Mac pair.** The pair is saved to `mac-paired.json` (never
// `paired.json`) and REPLACES any earlier Mac pair: the router takes the
// newest by `pairedAt` when several exist, but a record SpanDAC no longer
// knows is not one to keep beside the new one (controller's decision for M2).
// It is saved first and the others forgotten after, so a failed write never
// costs the pair that still works; a failed forget leaves a stale record the
// router already passes over.
//
// **Offered, never forced.** While the socket works with no Mac pair and the
// loopback link listens, the row works exactly as before and the footer adds
// `p Pair`; nothing pairs until the person asks.
//
// Nothing here runs inside the test process unless a test builds it with its
// own fakes: `live` under XCTest names no real file and opens no port.
import Foundation

/// The Mac row's pairing while it runs.
enum MacPairingPhase: Equatable {
    /// SpanDAC brought forward; waiting for its pairing port, or connecting.
    case opening
    /// Both sides derived the code and MusicTUI answered its side; the person
    /// clicks Allow in SpanDAC before `deadline`.
    case waitingForAllow(code: String, deadline: Date)
}

/// How one pairing ended. The scene drains these on its own loop.
enum MacPairingOutcome: Equatable {
    case paired(sourceName: String)
    case failed(SpanDACPairFailure)
    case cancelled
}

final class MacSpanDACPairing {

    /// How long the pairing port is polled after SpanDAC is brought forward
    /// (score: "poll 47322 for up to 5 s").
    static let portWait: TimeInterval = 5
    static let pollInterval: TimeInterval = 0.2
    /// The pairing port answers at once on loopback either way.
    static let portProbeTimeout: TimeInterval = 0.25
    /// The pairing-port probe is itself a connection, and SpanDAC's pairing
    /// responder has ONE pending slot: until it notices the probe closed, the
    /// real pairing can be answered `busy`. So a `busy` before any code is
    /// asked again, at most `busyRetries` times `busyRetryDelay` apart; one
    /// that lasts (SpanDAC really pairing with something else) still says so.
    static let busyRetries = 5
    static let busyRetryDelay: TimeInterval = 0.1

    private let starter: MacSpanDACStarting
    private let driver: SpanDACPairingDriving
    private let store: SpanDACPairedStore
    private let pairingPortOpen: () -> Bool
    private let controllerName: String
    private let now: () -> Date
    private let portWait: TimeInterval
    private let pollInterval: TimeInterval
    private let busyRetryDelay: TimeInterval
    private let queue = DispatchQueue(label: "spandac.mac-pairing")

    private let lock = NSLock()
    private var _phase: MacPairingPhase?            // guarded by lock
    private var handle: SpanDACPairingHandle?       // guarded by lock
    /// Moves on every begin and every cancel: work for an older attempt ends
    /// quietly.
    private var attempt = 0                         // guarded by lock
    /// The code arrived before the handle was kept: answer when it is.
    private var answerOwed = false                  // guarded by lock
    private var outcomes: [MacPairingOutcome] = []  // guarded by lock
    private var _version = 0                        // guarded by lock
    /// Moves on every session begun: events from an earlier session of the
    /// same attempt (one answered busy) are ignored.
    private var session = 0                         // guarded by lock
    private var busyRetriesLeft = 0                 // guarded by lock
    /// A busy answer arrived and a new session is scheduled: no handle is
    /// kept, so Esc ends the attempt at once.
    private var retryPending = false                // guarded by lock

    init(starter: MacSpanDACStarting, driver: SpanDACPairingDriving, store: SpanDACPairedStore,
         pairingPortOpen: @escaping () -> Bool, controllerName: String = SpanDACOutputs.thisMacName(),
         now: @escaping () -> Date = Date.init, portWait: TimeInterval = MacSpanDACPairing.portWait,
         pollInterval: TimeInterval = MacSpanDACPairing.pollInterval,
         busyRetryDelay: TimeInterval = MacSpanDACPairing.busyRetryDelay) {
        self.starter = starter
        self.driver = driver
        self.store = store
        self.pairingPortOpen = pairingPortOpen
        self.controllerName = controllerName
        self.now = now
        self.portWait = portWait
        self.pollInterval = pollInterval
        self.busyRetryDelay = busyRetryDelay
    }

    // MARK: - What the scene reads

    var phase: MacPairingPhase? { lock.lock(); defer { lock.unlock() }; return _phase }
    var isPairing: Bool { phase != nil }
    /// Moves whenever the phase changes or an outcome lands.
    var version: Int { lock.lock(); defer { lock.unlock() }; return _version }
    var storePathForTest: String { store.path }

    /// Every outcome since the last call, oldest first.
    func takeOutcomes() -> [MacPairingOutcome] {
        lock.lock(); defer { lock.unlock() }
        let taken = outcomes
        outcomes = []
        return taken
    }

    // MARK: - The person's keys

    /// Enter (or `p`): brings SpanDAC forward once, waits for its pairing
    /// port, then pairs. False while a pairing already runs.
    @discardableResult
    func begin() -> Bool {
        lock.lock()
        guard _phase == nil else { lock.unlock(); return false }
        _phase = .opening
        attempt += 1
        answerOwed = false
        busyRetriesLeft = Self.busyRetries
        retryPending = false
        _version += 1
        let mine = attempt
        lock.unlock()
        queue.async { self.run(mine) }
        return true
    }

    /// Esc. Ends a wait for the port at once; a running session ends when it
    /// reports the cancel. Nothing is saved. False when nothing was pairing.
    @discardableResult
    func cancel() -> Bool {
        lock.lock()
        guard _phase != nil else { lock.unlock(); return false }
        guard let handle else {
            attempt += 1
            _phase = nil
            outcomes.append(.cancelled)
            _version += 1
            lock.unlock()
            return true
        }
        lock.unlock()
        handle.cancel()
        return true
    }

    // MARK: - The session

    private func isCurrent(_ mine: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return attempt == mine && _phase != nil
    }

    private func run(_ mine: Int) {
        starter.bringForward()
        let deadline = Date().addingTimeInterval(portWait)
        var open = pairingPortOpen()
        while !open, isCurrent(mine), Date() < deadline {
            Thread.sleep(forTimeInterval: pollInterval)
            open = pairingPortOpen()
        }
        guard isCurrent(mine) else { return }
        guard open else { return finish(mine, .failure(.windowClosed)) }

        let controllerID: String
        do {
            controllerID = try store.controllerID()
        } catch {
            return finish(mine, .failure(.notSaved((error as? SpanDACPairedStoreError)?.message ?? "\(error)")))
        }
        startSession(mine, controllerID: controllerID)
    }

    /// One `spandac-pair/1` session for attempt `mine`.
    private func startSession(_ mine: Int, controllerID: String) {
        lock.lock()
        guard attempt == mine, _phase != nil else { lock.unlock(); return }
        session += 1
        let serial = session
        retryPending = false
        answerOwed = false
        lock.unlock()
        let store = self.store
        let now = self.now
        let begun = driver.begin(serviceName: MacSpanDACLink.serviceName, port: MacSpanDACLink.pairingPort,
                                 controllerID: controllerID, controllerName: controllerName,
                                 save: { result in Self.save(result, in: store, at: now()) },
                                 events: { [weak self] event in
                                     self?.received(event, mine, serial: serial, controllerID: controllerID)
                                 })
        lock.lock()
        // Not kept when the attempt ended, or when this session was already
        // answered busy and another is scheduled.
        let current = attempt == mine && _phase != nil && session == serial && !retryPending
        let ended = attempt != mine || _phase == nil
        var answerNow = false
        if current {
            handle = begun
            answerNow = answerOwed
            answerOwed = false
        }
        lock.unlock()
        if ended { begun.cancel() }
        if answerNow { begun.answer(matches: true) }
    }

    private func received(_ event: SpanDACPairingEvent, _ mine: Int, serial: Int, controllerID: String) {
        lock.lock()
        let stale = session != serial
        lock.unlock()
        guard !stale else { return }
        switch event {
        case .code(let code, _):
            lock.lock()
            guard attempt == mine, _phase != nil else { lock.unlock(); return }
            _phase = .waitingForAllow(code: code, deadline: now().addingTimeInterval(SpanDACPairingController.confirmTimeout))
            _version += 1
            let session = handle
            if session == nil { answerOwed = true }
            lock.unlock()
            // The key confirmation is unchanged; MusicTUI answers "matches"
            // at once, with no prompt, as the network flow does. Only the
            // person at SpanDAC's window decides.
            session?.answer(matches: true)
        case .confirming:
            lock.lock()
            if attempt == mine, case .waitingForAllow(let code, _)? = _phase {
                _phase = .waitingForAllow(code: code,
                                          deadline: now().addingTimeInterval(SpanDACPairingController.confirmTimeout))
                _version += 1
            }
            lock.unlock()
        case .finished(.failure(.busy)):
            lock.lock()
            let retry = attempt == mine && _phase == .opening && busyRetriesLeft > 0
            if retry {
                busyRetriesLeft -= 1
                retryPending = true
                handle = nil
                answerOwed = false
            }
            lock.unlock()
            guard retry else { return finish(mine, .failure(.busy)) }
            queue.asyncAfter(deadline: .now() + busyRetryDelay) { [weak self] in
                self?.startSession(mine, controllerID: controllerID)
            }
        case .finished(let result):
            finish(mine, result)
        }
    }

    private func finish(_ mine: Int, _ result: Result<SpanDACPairResult, SpanDACPairFailure>) {
        lock.lock(); defer { lock.unlock() }
        guard attempt == mine, _phase != nil else { return }
        _phase = nil
        handle = nil
        answerOwed = false
        retryPending = false
        switch result {
        case .success(let pair): outcomes.append(.paired(sourceName: pair.sourceName))
        case .failure(.cancelled): outcomes.append(.cancelled)
        case .failure(let failure): outcomes.append(.failed(failure))
        }
        _version += 1
    }

    /// Writes the new Mac pair and forgets every other one. Nil on success,
    /// else why (the session then aborts and SpanDAC keeps nothing).
    static func save(_ result: SpanDACPairResult, in store: SpanDACPairedStore, at date: Date) -> String? {
        let record = SpanDACPairRecord(sourceID: result.sourceID, sourceName: result.sourceName,
                                       pskID: result.pskID, pairKey: result.pairKey,
                                       serviceName: MacSpanDACLink.serviceName, pairedAt: date)
        do {
            try store.save(record)
        } catch {
            return (error as? SpanDACPairedStoreError)?.message ?? "\(error)"
        }
        // The new pair is on disk; the old ones go. A forget that fails leaves
        // a record the router's newest-wins rule already passes over.
        for other in store.pairs() where other.sourceID != record.sourceID {
            _ = try? store.forget(sourceID: other.sourceID)
        }
        return nil
    }

    // MARK: - Live

    /// The real driver on loopback, the real Mac pairs file and the real
    /// pairing port. Under XCTest: a store under the temporary directory that
    /// is never written, a port that never opens and no wait, so nothing is
    /// read, written or connected.
    static func live(starter: MacSpanDACStarting,
                     underTest: Bool = MacSpanDACLink.isUnderXCTest) -> MacSpanDACPairing {
        if underTest {
            return MacSpanDACPairing(starter: starter, driver: RefusingMacPairingDriver(),
                                     store: SpanDACPairedStore(path: NSTemporaryDirectory()
                                         + "music-tests-never-written/mac-paired.json",
                                                               damagedRecords: .setAside),
                                     pairingPortOpen: { false }, controllerName: "MusicTUI",
                                     portWait: 0, pollInterval: 0)
        }
        return MacSpanDACPairing(starter: starter,
                                 driver: SpanDACNetworkPairing(fixedHost: MacSpanDACLink.host),
                                 store: MacSpanDACLink.pairedStore,
                                 pairingPortOpen: {
                                     MacSpanDACLink.tcpAccepts(host: MacSpanDACLink.host,
                                                               port: MacSpanDACLink.pairingPort,
                                                               timeout: portProbeTimeout)
                                 })
    }

    /// Whether `p Pair` may be offered now: no Mac pair, the socket file
    /// there and the loopback link listening. False inside the test process
    /// with nothing read or connected. Blocking (one loopback connect); called
    /// off the main loop, beside the Mac row's status read.
    static func liveOffersPairing(underTest: Bool = MacSpanDACLink.isUnderXCTest) -> Bool {
        guard !underTest else { return false }
        return offersPairing(
            pairs: MacSpanDACLink.pairs(in: MacSpanDACLink.pairedStore),
            socketExists: FileManager.default.fileExists(atPath: SourceAppStationSearch.socketPath),
            listening: {
                MacSpanDACLink.tcpAccepts(host: MacSpanDACLink.host, port: MacSpanDACLink.pairedPort,
                                          timeout: MacSpanDACLink.probeTimeout)
            })
    }

    /// The offer's rule, pure. An unusable pairs file never offers: pairing
    /// would write over a file that failed its safety check.
    static func offersPairing(pairs: Result<[SpanDACPairRecord], SpanDACLinkFailure>, socketExists: Bool,
                              listening: () -> Bool) -> Bool {
        guard case .success(let list) = pairs, list.isEmpty, socketExists else { return false }
        return listening()
    }
}

/// What the live composition drives inside the test process: it is never
/// reached (the port never opens), and if it were it would refuse.
private struct RefusingMacPairingDriver: SpanDACPairingDriving {
    private final class Inert: SpanDACPairingHandle {
        func answer(matches: Bool) {}
        func cancel() {}
    }
    func begin(serviceName: String, port: UInt16, controllerID: String, controllerName: String,
               save: @escaping (SpanDACPairResult) -> String?,
               events: @escaping (SpanDACPairingEvent) -> Void) -> SpanDACPairingHandle {
        events(.finished(.failure(.broken("not in tests"))))
        return Inert()
    }
}

// MARK: - Words

extension SpanDACPairFailure {
    /// The status-line sentence for a pairing with SpanDAC on THIS Mac. The
    /// network sentences (`sentence`) say "on the device" and "from SpanDAC",
    /// which are wrong here.
    var macPairSentence: String {
        switch self {
        case .windowClosed:
            return "SpanDAC on this Mac did not open pairing; nothing was paired. Press Enter to bring it forward and try again."
        case .busy: return "SpanDAC on this Mac is pairing with something else; try again in a moment."
        case .tooMany: return "SpanDAC on this Mac asked MusicTUI to wait before pairing again."
        case .codesDiffer: return "SpanDAC on this Mac did not allow pairing; nothing was paired."
        case .timedOut: return "Pairing timed out; nothing was paired. Press Enter on this Mac's row to try again."
        case .version, .broken, .disconnected, .notSaved, .cancelled: return sentence
        }
    }

    /// What this Mac's row says after a pairing failed.
    var macPairRowText: String {
        switch self {
        case .windowClosed: return "not ready to pair  Enter to try again"
        case .busy: return "pairing with something else  Enter to try again"
        case .tooMany: return "asked MusicTUI to wait  try again shortly"
        case .codesDiffer: return "not allowed  Enter to try again"
        case .timedOut: return "pairing timed out  Enter to try again"
        case .version: return "different pairing version  update MusicTUI or SpanDAC"
        case .notSaved: return "couldn't save the pairing  Enter to try again"
        case .broken, .disconnected: return "pairing failed  Enter to try again"
        case .cancelled: return "needs pairing  Enter to pair"
        }
    }
}
