// tools/music/Tests/MusicTests/ListenSessionTestSupport.swift
//
// A fake MusicTUI Companion that answers `slice.status` and the `listen.*`
// ops exactly as the Phase 2 wire contract says, and fake seams for the
// listening session. Nothing here reaches the real Companion, the real
// output lock, Music.app or ~/.config/music: every path is a temp directory
// and every transport is this fake.
import Foundation
import XCTest
@testable import music

/// MusicTUI Companion's Mac listen engine, faked to the simplified Phase 2
/// score (S1-S2) and modelling the real player as the live stop probe of
/// 2026-12-21 measured it:
/// - ONE session: a start while any session exists is `session_active`,
///   carrying the current listen, nothing changed.
/// - `listen.stop` answers only after the player has been silent for 1.0 s
///   (counted on `simulatedSeconds`, so no test sleeps), ending the session
///   with `state:"stopped"`; a player that keeps playing gets
///   `stop_unconfirmed` at the 5 s bound, session kept.
/// - A natural queue end is `paused`, the session kept.
/// - With no session, a status (or any session op) is `nothing_loaded` with
///   null session ids; with another session, `stale_session` with it.
final class FakeListenCompanion {
    enum Fault: Equatable {
        /// The connect fails.
        case notRunning
        /// The request may have arrived; no answer (a timeout).
        case timedOut
        /// Answers `ok:false` with this kind.
        case error(kind: String, detail: String)
        /// The same, carrying the CURRENT listen object.
        case errorWithListen(kind: String, detail: String)
        /// `ok:true` with a listen object that breaks the contract.
        case malformedOK
        /// This exact reply.
        case raw(String)
    }

    private let lock = NSLock()
    /// Minted once per process start: `restart()` changes it.
    private(set) var instanceID = "inst-1"
    private var instances = 1
    var capabilities: [String] = [listenMacCapability, "slice.status"]
    /// The status's `licence` object as raw JSON; nil leaves it out.
    var licenceJSON: String?
    /// `false`: every listen op answers `unknown_op` (an older Companion).
    var servesListen = true
    var licensed = true
    /// One fault per op, used once, then cleared.
    var faults: [String: Fault] = [:]
    /// A fault put back once after its first use (two in a row).
    var faultsAfterUse: [String: Fault] = [:]
    /// Every op, in order.
    private(set) var requests: [[String: Any]] = []
    /// Time as the fake's player counts it (stop's 1 s of silence, 5 s bound).
    private(set) var simulatedSeconds: Double = 0

    // The engine: at most one session.
    private(set) var sessionID: String?
    private(set) var queueToken: String?
    private(set) var state: ListenStatus.State = .stopped
    private(set) var ids: [String] = []
    private(set) var index = 0
    private(set) var position: Double = 0
    /// The state a start leaves (and answers): `.starting` is a first start
    /// in flight.
    var startAnswersState: ListenStatus.State?
    /// A start that installs our session, then fails to play
    /// (`player_failed` with the current listen, in this state).
    var startFailsAfterMutation = false
    var stateAfterFailedMutation: ListenStatus.State = .paused
    /// The player keeps reading `playing` after stop (never silent): stop is
    /// `stop_unconfirmed` at the 5 s bound.
    var playerKeepsPlayingOnStop = false
    /// Every reply names another instance id.
    var answerAsAnotherInstance = false

    /// Another session's start is in flight at Companion.
    func beginStartElsewhere(session: String, token: String) {
        lock.lock(); sessionID = session; queueToken = token; state = .starting; lock.unlock()
    }
    /// A first start in flight completes.
    func finishStart() { lock.lock(); if state == .starting { state = .playing }; lock.unlock() }
    /// Something resumed the session (a media key).
    func resumeFromOutside() { lock.lock(); state = .playing; lock.unlock() }
    /// The queue ran out: paused, time at 0, the session kept (S2).
    func finishQueue() { lock.lock(); state = .paused; position = 0; lock.unlock() }

    var ops: [String] { lock.lock(); defer { lock.unlock() }; return requests.compactMap { $0["op"] as? String } }
    var listenOps: [String] { ops.filter { $0.hasPrefix("listen.") } }
    var isPlaying: Bool { lock.lock(); defer { lock.unlock() }; return state == .playing }
    var hasSession: Bool { lock.lock(); defer { lock.unlock() }; return sessionID != nil }
    /// The stop requests, by the session ids they named.
    var stoppedIDs: [String] {
        lock.lock(); defer { lock.unlock() }
        return requests.filter { $0["op"] as? String == "listen.stop" }.compactMap { $0["session_id"] as? String }
    }

    /// Companion crashed and was relaunched: a new instance with no session.
    func restart() {
        lock.lock(); defer { lock.unlock() }
        instances += 1
        instanceID = "inst-\(instances)"
        endSession()
    }

    /// A session MusicTUI didn't start (on the same instance).
    func replaceSessionElsewhere() {
        lock.lock(); defer { lock.unlock() }
        sessionID = "someone-else"; queueToken = "their-token"; state = .playing
    }

    /// The engine paused itself (a media key, say).
    func pauseFromOutside() { lock.lock(); state = .paused; lock.unlock() }

    lazy var transport: (String, String) throws -> String = { [unowned self] _, line in
        try self.answer(line)
    }

    private func endSession() {
        sessionID = nil; queueToken = nil; state = .stopped; ids = []; index = 0; position = 0
    }

    private func answer(_ line: String) throws -> String {
        let body = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] ?? [:]
        let op = body["op"] as? String ?? ""
        lock.lock(); defer { lock.unlock() }
        requests.append(body)
        if let fault = faults.removeValue(forKey: op) {
            if let again = faultsAfterUse.removeValue(forKey: op) { faults[op] = again }
            switch fault {
            case .notRunning: throw SourceAppError.notRunning
            case .timedOut: throw SourceAppError.timedOut
            case .error(let kind, let detail): return Self.error(op, kind, detail)
            case .errorWithListen(let kind, let detail): return Self.error(op, kind, detail, listen: listenObject())
            case .malformedOK: return #"{"ok":true,"op":"\#(op)","listen":{"instance_id":"x","state":"loud"}}"#
            case .raw(let reply): return reply
            }
        }
        if op == "slice.status" {
            let caps = capabilities.map { "\"\($0)\"" }.joined(separator: ",")
            let licence = licenceJSON.map { #","licence":\#($0)"# } ?? ""
            return #"{"ok":true,"op":"slice.status","status":{"playback":"idle","capabilities":[\#(caps)]\#(licence)}}"#
        }
        guard op.hasPrefix("listen."), servesListen else {
            return Self.error(op, "unknown_op", "unknown op \(op)")
        }
        // Pause, stop and status are served unlicensed (so whatever plays can
        // be seen and silenced); everything that plays is refused.
        guard licensed || ["listen.pause", "listen.stop", "listen.status"].contains(op) else {
            return Self.error(op, "unlicensed", "MusicTUI Companion's trial has ended.")
        }
        let session = body["session_id"] as? String ?? ""
        let token = body["queue_token"] as? String ?? ""
        if op == "listen.start" {
            // S1: one session.
            if sessionID != nil {
                return Self.error(op, "session_active",
                                  "Something is already playing on this Mac; go back to your output first.",
                                  listen: listenObject())
            }
            ids = body["ids"] as? [String] ?? []
            index = body["start_index"] as? Int ?? 0
            sessionID = session; queueToken = token; position = 0
            if startFailsAfterMutation {
                state = stateAfterFailedMutation
                return Self.error(op, "player_failed", "The song couldn't be played.", listen: listenObject())
            }
            state = startAnswersState ?? .playing
            return #"{"ok":true,"op":"listen.start","listen":\#(listenObject())}"#
        }
        guard sessionID != nil else {
            // No session at all: null session ids (S2 (b)).
            return Self.error(op, "nothing_loaded", "No listening session.", listen: listenObject())
        }
        guard session == sessionID, token == queueToken else {
            return Self.error(op, "stale_session", "That listening session isn't the current one.", listen: listenObject())
        }
        switch op {
        case "listen.pause": state = .paused
        case "listen.resume": state = .playing
        case "listen.next": index = min(index + 1, max(0, ids.count - 1)); position = 0
        case "listen.previous": index = max(0, index - 1); position = 0
        case "listen.seek": position = body["seconds"] as? Double ?? position
        case "listen.status": break
        case "listen.stop":
            if playerKeepsPlayingOnStop {
                simulatedSeconds += 5
                return Self.error(op, "stop_unconfirmed", "The player didn't go quiet.", listen: listenObject())
            }
            simulatedSeconds += 1.0   // silent for 1 s, then the reply
            // As built: the ended ids, "stopped", the rest null.
            let reply = #"{"instance_id":"\#(instanceID)","session_id":\#(Self.json(sessionID)),"queue_token":\#(Self.json(queueToken)),"state":"stopped","index":null,"position":0,"duration":null,"now":null,"format":null}"#
            endSession()
            return #"{"ok":true,"op":"listen.stop","listen":\#(reply)}"#
        default: return Self.error(op, "unknown_op", "unknown op \(op)")
        }
        return #"{"ok":true,"op":"\#(op)","listen":\#(listenObject())}"#
    }

    private func listenObject(state forced: ListenStatus.State? = nil, token: String? = nil) -> String {
        let id = ids.indices.contains(index) ? ids[index] : ""
        let instance = answerAsAnotherInstance ? instanceID + "-relaunched" : instanceID
        return #"{"instance_id":"\#(instance)","session_id":\#(Self.json(sessionID)),"queue_token":\#(Self.json(token ?? queueToken)),"state":"\#((forced ?? state).rawValue)","index":\#(index),"position":\#(position),"duration":200,"now":{"id":"\#(id)","title":"Song \#(id)","artist":"Artist"},"format":"aac_44100_observed"}"#
    }

    /// A JSON string, or null (a Companion with no session sends null).
    private static func json(_ value: String?) -> String { value.map { "\"\($0)\"" } ?? "null" }

    private static func error(_ op: String, _ kind: String, _ detail: String, listen: String? = nil) -> String {
        let current = listen.map { #","listen":\#($0)"# } ?? ""
        return #"{"ok":false,"op":"\#(op)","error":{"kind":"\#(kind)","detail":"\#(detail)"}\#(current)}"#
    }
}

/// The session's outside world, recorded.
final class FakeListenWorld {
    private let lock = NSLock()
    private(set) var events: [String] = []
    var outputIsMusicTUI = true
    var pauseConfirms: Bool = true
    var pauseThrows = false
    var route = ListenSavedRoute(outputMode: "music_app", macDACRoute: false, airPlayNames: ["Kitchen", "Office"],
                                 dacUID: nil, dacName: nil, routingEpoch: 0, displayName: "Kitchen + Office")
    var restoreAnswer: ListenRouteRestore = .verified
    /// Independent evidence that no Companion process exists (B4).
    var companionAbsent = false
    private(set) var rateFence = 0
    private var ids = 0
    /// Whether MusicTUI's own player is playing, as the fake sees it.
    private(set) var musicTUIPlaying = true

    func note(_ e: String) { lock.lock(); events.append(e); lock.unlock() }

    /// Something resumed MusicTUI's own player during the session.
    func resumeMusicTUI() { lock.lock(); musicTUIPlaying = true; lock.unlock() }
    var pauses: Int { lock.lock(); defer { lock.unlock() }; return events.filter { $0 == "pause" }.count }

    func seams(writer: String) -> ListenSessionSeams {
        ListenSessionSeams(
            outputIsMusicTUI: { [self] in self.outputIsMusicTUI },
            confirmMusicTUIPaused: { [self] in
                self.note("pause")
                if self.pauseThrows { throw MusicAppPauseUnconfirmed(reason: "test") }
                if self.pauseConfirms { self.musicTUIPlaying = false }
                return self.pauseConfirms
            },
            readRoute: { [self] in self.note("readRoute"); return self.route },
            restoreRoute: { [self] saved in self.note("restore:\(saved.displayName)"); return self.restoreAnswer },
            suspendRateFollow: { [self] in self.note("suspendRate") },
            resumeRateFollow: { [self] _ in self.note("resumeRate") },
            takeRateFence: { [self] in
                self.lock.lock(); defer { self.lock.unlock() }
                self.rateFence += 1
                return self.rateFence
            },
            companionAbsent: { [self] in self.companionAbsent },
            newID: { [self] in
                self.lock.lock(); defer { self.lock.unlock() }
                self.ids += 1
                return "id-\(self.ids)"
            },
            writer: writer)
    }
}

/// One temp configuration directory: mode.json, output.lock and the record.
struct ListenRig {
    let dir: String
    let modes: PlaybackModeStore
    let lock: OutputLock
    let store: ListenSessionStore
    let companion: FakeListenCompanion
    let world: FakeListenWorld

    init(companion: FakeListenCompanion = FakeListenCompanion(), world: FakeListenWorld = FakeListenWorld()) {
        dir = NSTemporaryDirectory() + "listen-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        modes = PlaybackModeStore(path: dir + "/mode.json")
        lock = OutputLock(path: modes.lockPath)
        store = ListenSessionStore(beside: modes)
        self.companion = companion
        self.world = world
    }

    /// A controller for one process (`writer`), sharing this rig's files,
    /// Companion and world with every other controller made from it.
    func controller(_ writer: String = "tui 1", ordering: ListenOrdering? = nil) -> ListenSessionController {
        let companion = self.companion
        return ListenSessionController(store: store, ordering: ordering ?? OutputLockListenOrdering(lock: lock),
                                       engine: { ListenWireClient(path: "/nonexistent/fake-companion.sock",
                                                                  transport: companion.transport) },
                                       seams: world.seams(writer: writer))
    }

    var record: ListenSessionRecord? { store.read().heldRecord }
}
