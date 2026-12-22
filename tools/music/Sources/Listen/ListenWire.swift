// tools/music/Sources/Listen/ListenWire.swift
//
// The client half of MusicTUI Companion's Mac listen engine (Option B plan
// §2.1, the Phase 2 wire contract). Companion plays catalogue songs on this
// Mac through its own MusicKit player, adding nothing to the library; MusicTUI
// asks it over the Mac's Unix socket with the same request/reply framing as
// the `slice.*` ops:
//
//   listen.start   {ids, start_index, session_id, queue_token} -> {ok, listen:{...}}
//   listen.pause | resume | next | previous | stop | status
//                  {session_id, queue_token}                   -> {ok, listen:{...}}
//   listen.seek    {session_id, queue_token, seconds}          -> {ok, listen:{...}}
//
// The simplified Phase 2 score (round 3, S1-S2): ONE session, no
// replacement. A start while any session exists is refused `session_active`
// with the current `listen`, nothing changed. `listen.stop` answers ok with
// `state:"stopped"` only once Companion heard silence (1 s, bounded at 5 s),
// ending the session; otherwise `stop_unconfirmed`, session kept. A status
// for ids Companion does not have, with no session at all, is
// `nothing_loaded` with null session ids. Every refusal of a start, and a
// transport `player_failed`, carries the current `listen`. `state` may be
// "starting" (a first start in flight).
//
// The reply's `listen` object: {instance_id, session_id, queue_token,
// state: "starting"|"playing"|"paused"|"stopped", index, position, duration,
// now:{id,title,artist}, format: "aac_44100_observed"|null}. `instance_id`
// is minted once per Companion process start.
//
// Refusals the client tells apart by KIND, never by prose:
//   - `unknown_op`: an older Companion. "Update MusicTUI Companion to listen
//     on this Mac."
//   - `stale_session`: the session id or queue token is not the current one;
//     nothing changed. The refusal carries Companion's CURRENT `listen`
//     object (additive), so a restarted Companion (another `instance_id`) is
//     told apart from a newer session on the same one.
//   - `nothing_loaded`: our session's queue has stopped; it carries the
//     current `listen` object too.
//   - `unlicensed`: Companion is not serving; its sentence is shown verbatim.
//
// The capability that says the ops exist is `output.listen_mac`, advertised
// in `slice.status` only on macOS and only while the licence is serving.
//
// Nothing here opens a socket of its own: the transport is the caller's, so a
// test's fake Companion answers every op and no test can reach the real one.
import Foundation

/// The start refusals that carry Companion's `listen` (as built, private
/// 251e146): null ids with "stopped" mean no session exists; anything else is
/// the kept session, which needs a `listen.stop`.
let listenStartRefusalKinds: Set<String> = ["bad_request", "unavailable", "rate_busy", "terminating", "start_timeout",
                                            "start_busy"]

/// How long a listen op may take to answer. A stop answers only after 1.0-5 s
/// of the player's silence, so this must be at least 6 s (as built).
let listenReplyTimeoutSeconds = 10

/// How long `listen.start` may take (C-I4 / G-I3): the engine's 15 s start
/// bound plus up to 5 s of silence wait on its own failure cleanup.
let listenStartTimeoutSeconds = 25

/// The capability a Companion advertises when it serves `listen.*` on this
/// Mac (and only while its licence is serving).
let listenMacCapability = "output.listen_mac"

/// Said when the connected Companion does not serve listening on this Mac
/// (an older Companion answers `unknown_op`, or does not advertise it).
let updateCompanionToListenOnMac = "Update \(companionName) to listen on this Mac."

/// Said when Companion does not offer listening because its licence does not
/// admit it, and it sent no sentence of its own.
let listenNeedsCompanionLicence = "Listening on this Mac without adding needs a \(companionName) licence."

/// The licence states that admit listening on this Mac (the Phase 2 score's
/// paid gate). A trial joins when the licensing spec is built.
let listenAdmittingLicenceStates: Set<String> = ["licensed", "licensed_offline"]

/// Whether Companion offers listening now, and if not, why.
enum ListenAvailability: Equatable {
    case offered
    /// The capability is absent and the licence does not admit it: the
    /// sentence to say (Companion's own when it sent one).
    case needsLicence(String)
    /// The capability is absent and the licence serves, or is not reported:
    /// an older Companion.
    case needsUpdate

    var refusal: String? {
        switch self {
        case .offered: return nil
        case .needsLicence(let why): return why
        case .needsUpdate: return updateCompanionToListenOnMac
        }
    }

    /// From one `slice.status` body: its capabilities and its `licence`
    /// object (`SpanDACLicenceInfo`, the same parse the Output tab uses).
    static func from(status: [String: Any]) -> ListenAvailability {
        let caps = status["capabilities"] as? [String] ?? []
        if caps.contains(listenMacCapability) { return .offered }
        guard let licence = SpanDACLicenceInfo(status: status) else { return .needsUpdate }
        guard !licence.serving || !listenAdmittingLicenceStates.contains(licence.state) else { return .needsUpdate }
        // A not-serving licence carries Companion's own sentence; a serving
        // one that does not admit listening (a trial) carries at most a
        // reminder, so the plain sentence says it.
        if !licence.serving, !licence.text.isEmpty, licence.text != SpanDACLicenceInfo.unreadableText {
            return .needsLicence(licence.text)
        }
        return .needsLicence(listenNeedsCompanionLicence)
    }
}

/// The `format` value the contract defines: what the engine was observed to
/// play on the tested macOS (AAC 44.1), never a claim that it always does.
let listenFormatAACObserved = "aac_44100_observed"

/// The transport ops that act on the current session.
enum ListenTransportOp: String, CaseIterable, Equatable {
    case pause, resume, next, previous, stop, status

    var wireName: String { "listen.\(rawValue)" }
}

/// The song the engine reports as current.
struct ListenNowItem: Equatable {
    let id: String?
    let title: String?
    let artist: String?
}

/// One `listen` object from a reply.
struct ListenStatus: Equatable {
    enum State: String, Equatable { case starting, playing, paused, stopped }

    let instanceID: String
    let sessionID: String
    let queueToken: String
    let state: State
    let index: Int?
    let position: Double?
    let duration: Double?
    let now: ListenNowItem?
    let format: String?

    /// Whether this status is about the session and queue a record names.
    func matches(sessionID: String, queueToken: String) -> Bool {
        self.sessionID == sessionID && self.queueToken == queueToken
    }

    /// Both identity fields were explicit nulls (only a refusal's lenient
    /// read produces them; a missing field is malformed).
    var noSession: Bool { sessionID.isEmpty && queueToken.isEmpty }
}

/// How a listen op did not succeed.
enum ListenWireError: Error, Equatable {
    /// An older Companion: `unknown_op`, or the capability is not advertised.
    case notOffered
    /// `stale_session`: the session id or queue token sent is not the current
    /// one. Companion changed nothing. `current`: Companion's own session as
    /// the refusal carried it; nil from a Companion that sends none.
    case staleSession(String, current: ListenStatus? = nil)
    /// `nothing_loaded`: nothing is playing in the session (its queue
    /// stopped). `current` as above.
    case nothingLoaded(String, current: ListenStatus? = nil)
    /// `player_failed` (A1): the player failed after the old queue was
    /// touched. `current` is Companion's session now; never assume the old
    /// one survived.
    case playerFailed(String, current: ListenStatus? = nil)
    /// A start refused with `bad_request`, `unavailable` or `rate_busy`
    /// (admitted DAC rate work did not finish in time). Every start refusal
    /// carries the current `listen` (A1): before the queue was touched it is
    /// the OLD session unchanged; after, the NEW ids, stopped (or the
    /// player's real state when the stop wasn't confirmed).
    case startRefused(kind: String, detail: String, current: ListenStatus? = nil)
    /// `stop_unconfirmed` (A2): the player did not confirm it stopped;
    /// `current` is in the player's state. Return keeps the fence.
    case stopUnconfirmed(String, current: ListenStatus? = nil)
    /// `session_active` (S1): a session exists at Companion; nothing changed.
    case sessionActive(String, current: ListenStatus? = nil)
    /// `unlicensed`, with Companion's own sentence.
    case unlicensed(String)
    /// Companion is not running: the connect failed, so it cannot have read
    /// the request, and no Companion process is there to be playing.
    case notRunning
    /// Companion could not be reached or did not answer in a usable way (a
    /// timeout, a socket it cannot use, an unreadable reply). For a request
    /// that may have arrived, the outcome is unknown.
    case unreachable(String)
    /// Any other refusal, in Companion's words.
    case refused(String)
    /// The reply said ok and does not satisfy the contract.
    case malformed(String)

    var message: String {
        switch self {
        case .notOffered: return updateCompanionToListenOnMac
        case .staleSession(let detail, _):
            return detail.isEmpty ? "\(companionName) is playing something else now." : detail
        case .nothingLoaded(let detail, _):
            return detail.isEmpty ? "Nothing is playing on this Mac." : detail
        case .playerFailed(let detail, _):
            return detail.isEmpty ? "\(companionName)'s player failed." : detail
        case .startRefused(let kind, let detail, _):
            if !detail.isEmpty { return detail }
            return kind == "rate_busy" ? "\(companionName) is still changing the DAC's rate; try again." : "\(companionName) refused."
        case .stopUnconfirmed(let detail, _):
            return detail.isEmpty ? "\(companionName) couldn't confirm it stopped." : detail
        case .sessionActive:
            return listenOutputTabRefusal
        case .unlicensed(let detail): return detail
        case .notRunning: return "\(companionName) is not running."
        case .unreachable(let detail): return "\(companionName) not reachable (\(detail))."
        case .refused(let detail): return "\(companionName) refused: \(detail)"
        case .malformed(let detail): return detail
        }
    }
}

extension ListenWireError {
    /// S2 (b), the ONE predicate for "Companion has no session" (C-B2 /
    /// G-I2): a well-formed `nothing_loaded` refusal whose `listen` parsed,
    /// with both identity fields explicitly null and state "stopped". A
    /// missing or malformed `listen`, or a missing field, is not proof.
    var provesNoSession: Bool {
        guard case .nothingLoaded(_, let current?) = self else { return false }
        return current.noSession && current.state == .stopped
    }

    /// An explicitly pre-mutation start refusal: its `listen` parsed with
    /// null ids and "stopped" (nothing was touched, no session exists). A
    /// `start_timeout` never is, whatever it carries.
    var isPreMutationStartRefusal: Bool {
        let current: ListenStatus?
        switch self {
        case .startRefused(let kind, _, let c):
            guard kind != "start_timeout" else { return false }
            current = c
        case .playerFailed(_, let c), .staleSession(_, let c), .nothingLoaded(_, let c): current = c
        default: return false
        }
        guard let current else { return false }
        return current.noSession && current.state == .stopped
    }
}

extension ListenWireError: LocalizedError {
    var errorDescription: String? { message }
}

/// The engine, as MusicTUI sees it. The real one is `ListenWireClient`; tests
/// pass a fake Companion's transport to it, or a fake of this.
protocol ListenEngine {
    /// `slice.status`'s capabilities. Throws when the status cannot be read.
    func capabilities() throws -> [String]
    /// Whether listening is offered, and if not whether a licence or an
    /// update is what is missing. Throws when the status cannot be read.
    func availability() throws -> ListenAvailability
    func start(ids: [String], startIndex: Int, sessionID: String, queueToken: String) throws -> ListenStatus
    func send(_ op: ListenTransportOp, sessionID: String, queueToken: String) throws -> ListenStatus
    func seek(toSeconds seconds: Double, sessionID: String, queueToken: String) throws -> ListenStatus
}

/// `listen.*` over a `(path, line) -> reply` transport.
struct ListenWireClient: ListenEngine {
    let path: String
    let transport: (String, String) throws -> String
    /// `listen.start` alone (C-I4 / G-I3): its own, longer wait.
    let startTransport: (String, String) throws -> String

    init(path: String, transport: @escaping (String, String) throws -> String,
         startTransport: ((String, String) throws -> String)? = nil) {
        self.path = path
        self.transport = transport
        self.startTransport = startTransport ?? transport
    }

    /// Companion on this Mac, over its Unix socket.
    static func mac() -> ListenWireClient {
        ListenWireClient(path: SourceAppStationSearch.socketPath,
                         transport: SourceAppStationSearch.sender(timeoutSeconds: listenReplyTimeoutSeconds),
                         startTransport: SourceAppStationSearch.sender(timeoutSeconds: listenStartTimeoutSeconds))
    }

    func capabilities() throws -> [String] {
        try statusBody()["capabilities"] as? [String] ?? []
    }

    func availability() throws -> ListenAvailability {
        ListenAvailability.from(status: try statusBody())
    }

    private func statusBody() throws -> [String: Any] {
        let reply = try exchange(["op": "slice.status"])
        guard let status = reply["status"] as? [String: Any] else {
            throw ListenWireError.malformed("\(companionName)'s status reply has no status.")
        }
        return status
    }

    func start(ids: [String], startIndex: Int, sessionID: String, queueToken: String) throws -> ListenStatus {
        try listen(exchange(["op": "listen.start", "ids": ids, "start_index": startIndex,
                             "session_id": sessionID, "queue_token": queueToken], over: startTransport))
    }

    func send(_ op: ListenTransportOp, sessionID: String, queueToken: String) throws -> ListenStatus {
        try listen(exchange(["op": op.wireName, "session_id": sessionID, "queue_token": queueToken]))
    }

    func seek(toSeconds seconds: Double, sessionID: String, queueToken: String) throws -> ListenStatus {
        try listen(exchange(["op": "listen.seek", "session_id": sessionID, "queue_token": queueToken,
                             "seconds": seconds]))
    }

    // MARK: - Framing

    private func exchange(_ body: [String: Any],
                          over send: ((String, String) throws -> String)? = nil) throws -> [String: Any] {
        guard let data = try? JSONSerialization.data(withJSONObject: body),
              let line = String(data: data, encoding: .utf8) else {
            throw ListenWireError.refused("couldn't write the request")
        }
        let raw: String
        do {
            raw = try (send ?? transport)(path, line)
        } catch let error as SourceAppError {
            switch error {
            case .notRunning: throw ListenWireError.notRunning
            default: throw ListenWireError.unreachable(error.message)
            }
        } catch {
            throw ListenWireError.unreachable(error.localizedDescription)
        }
        guard let replyData = raw.data(using: .utf8),
              let reply = try? JSONSerialization.jsonObject(with: replyData) as? [String: Any],
              let ok = reply["ok"] as? Bool else {
            throw ListenWireError.unreachable("\(companionName) sent an unreadable reply")
        }
        guard ok else {
            let error = reply["error"] as? [String: Any]
            let detail = (error?["detail"] as? String) ?? ""
            switch error?["kind"] as? String {
            case "unknown_op": throw ListenWireError.notOffered
            case "stale_session": throw ListenWireError.staleSession(detail, current: Self.refusalListen(reply))
            case "nothing_loaded": throw ListenWireError.nothingLoaded(detail, current: Self.refusalListen(reply))
            case "player_failed": throw ListenWireError.playerFailed(detail, current: Self.refusalListen(reply))
            case "stop_unconfirmed": throw ListenWireError.stopUnconfirmed(detail, current: Self.refusalListen(reply))
            case "session_active": throw ListenWireError.sessionActive(detail, current: Self.refusalListen(reply))
            case let kind? where listenStartRefusalKinds.contains(kind) && reply["listen"] != nil:
                throw ListenWireError.startRefused(kind: kind, detail: detail, current: Self.refusalListen(reply))
            case spanDACLicenceRefusalKind:
                throw ListenWireError.unlicensed(detail.isEmpty ? "\(companionName) is not licensed." : detail)
            default: throw ListenWireError.refused(detail.isEmpty ? "no detail" : detail)
            }
        }
        return reply
    }

    /// The current `listen` object a session refusal carries, when it carries
    /// one that holds to the contract; nil otherwise (it only informs).
    /// A Companion with no session (a fresh start) sends `session_id` and
    /// `queue_token` as null there: read as empty, which matches no record.
    static func refusalListen(_ reply: [String: Any]) -> ListenStatus? {
        guard let raw = reply["listen"] else { return nil }
        return try? decodeListen(raw, sessionMayBeNull: true)
    }

    /// The reply's `listen` object, held to the contract.
    func listen(_ reply: [String: Any]) throws -> ListenStatus {
        try Self.decodeListen(reply["listen"])
    }

    static func decodeListen(_ raw: Any?, sessionMayBeNull: Bool = false) throws -> ListenStatus {
        func bad(_ why: String) -> ListenWireError {
            .malformed("\(companionName)'s listen reply \(why).")
        }
        guard let object = raw as? [String: Any] else { throw bad("has no listen object") }
        func text(_ key: String) throws -> String {
            guard let value = object[key] as? String, !value.isEmpty else { throw bad("has no \(key)") }
            return value
        }
        let instance = try text("instance_id")
        func sessionText(_ key: String) throws -> String {
            // C-B2: only an EXPLICIT null reads as no session; a missing
            // field is malformed (the refusal then carries no listen).
            if sessionMayBeNull, object[key] is NSNull { return "" }
            return try text(key)
        }
        let session = try sessionText("session_id")
        let token = try sessionText("queue_token")
        guard let stateText = object["state"] as? String, let state = ListenStatus.State(rawValue: stateText) else {
            throw bad("has a state that is not starting, playing, paused or stopped")
        }
        func number(_ key: String) -> Double? {
            guard let value = object[key], CFGetTypeID(value as CFTypeRef) != CFBooleanGetTypeID(),
                  let n = value as? Double, n.isFinite, n >= 0 else { return nil }
            return n
        }
        let index: Int?
        if let n = number("index"), n == n.rounded(), n < Double(Int32.max) { index = Int(n) } else { index = nil }
        var now: ListenNowItem?
        if let item = object["now"] as? [String: Any] {
            now = ListenNowItem(id: item["id"] as? String, title: item["title"] as? String,
                                artist: item["artist"] as? String)
        }
        return ListenStatus(instanceID: instance, sessionID: session, queueToken: token, state: state,
                            index: index, position: number("position"), duration: number("duration"),
                            now: now, format: object["format"] as? String)
    }
}
