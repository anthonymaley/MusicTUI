import Foundation

/// Where Radio's `/` search gets its stations from.
///
/// One method, deliberately. Radio's other catalog reads (Live, Personal,
/// `resolve(id:)`) are NOT part of this seam: Anthony scoped the slice to one
/// real search, and widening it here would quietly reroute three more paths.
protocol StationSearching {
    func searchStations(term: String) throws -> [Station]
}

/// The shipping route: Apple's REST catalog with the user's developer token.
/// Unchanged behaviour, reached through the seam instead of directly.
extension RadioCatalog: StationSearching {
    func searchStations(term: String) throws -> [Station] { try search(term: term) }
}

/// What went wrong talking to the source app, in words a person reading the
/// Radio message line can act on.
/// The kind SpanDAC answers `slice.prepareRate` with when it could not make the
/// chosen DAC the Mac's default output (SpanDAC 0d84807). No `rate` object comes with it.
let routeOutputRefusedKind = "route_output_refused"

enum SourceAppError: Error, Equatable {
    case notRunning
    case notAuthorized
    case refused(String)
    case unreadable
    /// The socket exists and the app is presumably alive, but it did not answer
    /// inside the read timeout. Distinct from `unreadable`: nothing arrived at
    /// all, rather than something arriving that could not be parsed.
    case timedOut
    /// The socket is there and cannot be used — wrong permissions, a stale path
    /// owned by another user. Distinct from `notRunning`, because opening the
    /// app will not fix it.
    case socketUnavailable(String)
    /// The source replied ok and did not end up playing. `ok` answers "was the
    /// request accepted"; only the status answers "is it playing" (Anthony,
    /// Blocking, 2026-09-10). A current source app reports a failed play as
    /// `ok:false` with an error (since 2026-09-13 its status never says
    /// `failed`), so this is the defensive check on an ok reply that still is
    /// not playing, kept for any source that says otherwise.
    case didNotStart(String)
    /// Not ready YET, and saying when to ask again. A cold Bridge with no
    /// snapshot of the library answers this in milliseconds rather than making
    /// a caller wait out a drain on the socket timeout. It is a transient, not
    /// a refusal: a caller that treats it as one shows an empty library.
    case warming(String, retryAfter: TimeInterval)
    /// The library changed underneath a paged read. **A restart, not a
    /// refusal** — the caller starts the list again rather than telling the
    /// person their library could not be read.
    ///
    /// It is its own case because that difference drives BEHAVIOUR. It used to
    /// be recovered by matching Bridge's sentence ("the library changed while
    /// you were reading it") inside a `refused` detail, which meant a wording
    /// change on the app side would silently turn a restart into a hard error
    /// and show a person a failure where they should have got their library
    /// back. The sentence is still carried, for display only.
    case staleGeneration(String)
    /// The reply parsed as JSON, said `ok`, and does not satisfy the contract.
    ///
    /// Distinct from `unreadable`, which means nothing usable arrived at all.
    /// This is a peer that answered successfully and sent something a client
    /// must NOT treat as data — a page missing a required field, or carrying a
    /// row it cannot read. It carries what was wrong, because "Bridge sent
    /// something odd" is not something a person can act on.
    case malformedReply(String)
    /// An OLDER Bridge that does not serve this op (D6): the contract is
    /// additive, so an older peer answers `unknown_op` for the five slice-2
    /// reads rather than reading as wholly incompatible. Carries the op name;
    /// the caller decides on the KIND, never the prose, and turns this into its
    /// own "update SpanDAC" sentence per op.
    case unsupported(String)
    /// The play-record cursor the caller sent belongs to a record Bridge no
    /// longer has. A restart, not a refusal: the caller asks again from the
    /// beginning. Carries Bridge's sentence, for display only.
    case ledgerChanged(String)
    /// Bridge is handling too many requests at once. Decoded on the kind so
    /// it never renders as "SpanDAC refused" — the caller did nothing wrong,
    /// and the fix is to wait, not to change the request. No auto-retry
    /// here: the caller decides when to try again.
    case busy
    /// SpanDAC lost its connection to Apple Music's player, so nothing it is
    /// asked to play can sound until SpanDAC is relaunched. Decoded on the
    /// KIND `player_disconnected`; carries the whole sentence to show, which is
    /// SpanDAC's own `detail` when it sent one and `playerDisconnectedSentence`
    /// when it did not (build it with `playerDisconnected(detail:)`).
    ///
    /// **Not retried and never routed elsewhere.** Asking again cannot help and
    /// playing through the MusicTUI path instead would be a silent provider
    /// switch; the person is told, and relaunches SpanDAC.
    case playerDisconnected(String)
    /// A SpanDAC on the network could not be found, reached, agreed with or
    /// read from. Carries the structured reason, so the Output tab can show a
    /// short note and everything else the whole sentence.
    case link(SpanDACLinkFailure)
    /// SpanDAC on THIS Mac, over the paired loopback link, could not be
    /// agreed with or needs pairing (`MacSpanDACLink`). Its own case so the
    /// Mac's sentences never leak into the iPhone/iPad rows and back.
    case macLink(SpanDACLinkFailure)
    /// SpanDAC is installed and not licensed: it answers every op but its status
    /// with this kind. Carries SpanDAC's own sentence, shown verbatim.
    case unlicensed(String)
    /// The Mac route's `slice.prepareRate` could not make the chosen DAC the
    /// Mac's default output, and SpanDAC played nothing. Decoded on the KIND
    /// `route_output_refused`; carries SpanDAC's own `detail` ("Couldn't make
    /// SSL 2+ the Mac's output; nothing was played."), shown verbatim. The
    /// route does not play the song, because playing it would sound on whatever
    /// device the Mac is on now.
    case routeOutputRefused(String)

    /// What a person reads when SpanDAC says `player_disconnected` and sends no
    /// sentence of its own (or an empty one). Platform-neutral: an iPhone or
    /// iPad SpanDAC can lose its player too.
    static let playerDisconnectedSentence =
        "SpanDAC lost its connection to Apple Music's player. Relaunch SpanDAC to play again."

    /// What a person reads when SpanDAC refuses the route's output and sends no
    /// sentence of its own.
    static let routeOutputRefusedSentence = "Couldn't make the DAC the Mac's output; nothing was played."

    /// `route_output_refused`, with SpanDAC's own words when it sent any.
    static func routeOutputRefused(detail: String?) -> SourceAppError {
        guard let detail, !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .routeOutputRefused(routeOutputRefusedSentence)
        }
        return .routeOutputRefused(detail)
    }

    /// `player_disconnected`, with SpanDAC's own words when it sent any.
    static func playerDisconnected(detail: String?) -> SourceAppError {
        let text = detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return .playerDisconnected(text.isEmpty ? playerDisconnectedSentence : text)
    }

    /// Deliberately short: it renders inside Radio's one-line message strip
    /// beside a `✗`, not in a log.
    var message: String {
        switch self {
        // Op-neutral on purpose: `send` decodes this kind for EVERY op, and only
        // the library read knows it is about a library. A surface with something
        // better to say says it from the detail this case still carries.
        case .warming:       return "SpanDAC is not ready yet"
        case .staleGeneration: return "Your library changed while it was being read"
        // The detail is already a whole sentence naming Bridge and the fault.
        case .malformedReply(let d): return d
        case .notRunning:    return "SpanDAC is not running"
        case .notAuthorized: return "SpanDAC has no Apple Music access"
        case .refused(let d): return "SpanDAC refused: \(d)"
        case .unreadable:    return "SpanDAC sent an unreadable reply"
        case .timedOut:      return "SpanDAC did not answer in time"
        case .socketUnavailable(let d): return "SpanDAC's control socket is unusable: \(d)"
        case .didNotStart(let s): return "SpanDAC did not start playback (\(s))"
        // Op-neutral, like `.warming`: a surface that can name the op (the
        // Output tab, `BridgeMusicProvider`) says something more specific from
        // the op it asked for rather than from this generic line.
        case .unsupported: return "SpanDAC doesn't serve that yet — update SpanDAC"
        case .ledgerChanged: return "SpanDAC's play record was replaced"
        case .busy: return "SpanDAC is busy; try again in a moment."
        // The whole sentence, with no "SpanDAC refused:" in front of it: the
        // fix is to relaunch SpanDAC, and the sentence already says so.
        case .playerDisconnected(let sentence): return sentence
        case .link(let failure): return failure.sentence
        case .macLink(let failure): return failure.macSentence
        case .unlicensed(let d): return d
        case .routeOutputRefused(let d): return d
        }
    }

    /// The shared decode rule for the two "simple" wire replies (search,
    /// play): only `unauthorized`, `busy`, `player_disconnected` and
    /// `unlicensed` have a kind of their own, and every other kind is
    /// `refused(detail)`. One function so a kind added
    /// to this rule cannot drift between the two call sites — `busy` was
    /// added to `decodeSearchReply` alone first, then had to be found and
    /// duplicated into `play`, which is exactly the drift this guards
    /// against next time.
    static func fromSimpleFailureKind(_ kind: String?, detail: String?) -> SourceAppError {
        switch kind {
        case "unauthorized":        return .notAuthorized
        case "busy":                return .busy
        case "player_disconnected": return .playerDisconnected(detail: detail)
        case spanDACLicenceRefusalKind: return .unlicensed(detail ?? "no detail")
        default:                    return .refused(detail ?? "no detail")
        }
    }
}

/// TEMPORARY. Radio's `/` search served by the MusicTUISource app over its
/// disposable `slice.*` wire, so the search works with NO developer key.
///
/// **This whole file is slice debt and is scheduled for deletion** alongside the
/// app's `SliceProtocol`, `ControlSocket` and `ControlServer`, when the public
/// contract package exists. It carries no capability negotiation, no revisions,
/// no session handshake and no reconnect logic, and it must not grow them one
/// field at a time: that would produce a second implementation of the real
/// contract, which is the drift the shared package exists to prevent.
///
/// **It fails closed and never falls back.** If the app is absent, unauthorised
/// or refuses, the search reports that and stops. Falling back to REST would be
/// a provider-precedence decision, which Anthony reserved to himself and which
/// is explicitly not being taken here.
struct SourceAppStationSearch: StationSearching {

    /// Matches the app's own `ControlSocket.directoryURL`. Two literals rather
    /// than one shared constant, because the two live in different repositories
    /// and nothing here may depend on the private app being checked out. The
    /// cost is a real drift risk, named rather than hidden: if the app moves its
    /// socket, this reports "not running" until it is updated too.
    static var socketPath: String {
        NSHomeDirectory() + "/Library/Application Support/MusicTUISource/control.sock"
    }

    /// Bounded so a wedged app cannot hang the search thread indefinitely.
    /// A catalogue round trip is normally well under a second; this is a
    /// backstop, not a tuned value, and it is UNMEASURED as a choice.
    static let timeoutSeconds: Int = 10

    /// A sender with a different read/write timeout, for the one op that
    /// legitimately takes longer than a transport command does.
    ///
    /// The timeout is a property of the REQUEST, not of the socket, so it is
    /// bound here into the closure rather than added to the transport
    /// signature: every existing call site keeps `sendOverUnixSocket` and its
    /// 10s unchanged, and only a caller that asks gets something else.
    static func sender(timeoutSeconds: Int) -> (String, String) throws -> String {
        { path, line in try send(path: path, line: line, timeout: TimeInterval(timeoutSeconds)) }
    }

    /// A sender with a FRACTIONAL read/write timeout, for the rate ops: M2 bounds
    /// a sound start to 4.5 s in all, and the whole-second senders above cannot
    /// say 2.5 s, nor shrink toward the cap (a 10 s default could overshoot it).
    static func sender(timeout: TimeInterval) -> (String, String) throws -> String {
        { path, line in try send(path: path, line: line, timeout: timeout) }
    }

    /// The smallest timeout a socket is given: `SO_RCVTIMEO` of zero means
    /// "wait forever", the opposite of a bound that has run out.
    static let minimumSocketTimeout: TimeInterval = 0.05

    /// `seconds` as the socket option's `timeval`, never zero.
    static func socketTimeval(_ seconds: TimeInterval) -> timeval {
        let t = max(seconds, minimumSocketTimeout)
        let whole = t.rounded(.down)
        return timeval(tv_sec: Int(whole), tv_usec: Int32(((t - whole) * 1_000_000).rounded(.down)))
    }

    private let path: String
    private let transport: (String, String) throws -> String

    init(path: String = SourceAppStationSearch.socketPath) {
        self.path = path
        self.transport = SourceAppStationSearch.sendOverUnixSocket
    }

    /// Seam for tests: they exercise request shaping and reply decoding without
    /// a socket, which is the part that can be wrong in a way a person notices.
    init(path: String, transport: @escaping (String, String) throws -> String) {
        self.path = path
        self.transport = transport
    }

    func searchStations(term: String) throws -> [Station] {
        try Self.decodeSearchReply(transport(path, Self.requestLine(term: term, limit: 25)))
    }

    /// The request bytes, exactly as this adapter has always sent them (a
    /// struct through `JSONEncoder`, so `op`, `term`, `limit` in that order).
    /// Shared with `SourceAppControl.searchStations(term:limit:)` (Part 2, P1)
    /// so the provider path cannot drift from the shipped one by a byte.
    static func requestLine(term: String, limit: Int) throws -> String {
        let request = SliceRequestBody(op: "slice.searchStations", term: term, limit: limit)
        guard let body = try? JSONEncoder().encode(request),
              let line = String(data: body, encoding: .utf8) else {
            throw SourceAppError.unreadable
        }
        return line
    }

    /// Everything after the transport, unchanged: the reply's refusals are
    /// decoded by THIS adapter's rule (only `unauthorized` has a kind of its
    /// own; every other kind is `refused(detail)`), which differs from
    /// `SourceAppControl.send`'s. Shared so both paths give a person the same
    /// words for the same reply (Part 2, D2).
    static func decodeSearchReply(_ raw: String) throws -> [Station] {
        guard let data = raw.data(using: .utf8),
              let reply = try? JSONDecoder().decode(SliceStationReply.self, from: data) else {
            throw SourceAppError.unreadable
        }

        guard reply.ok else {
            throw SourceAppError.fromSimpleFailureKind(reply.error?.kind, detail: reply.error?.detail)
        }

        // A missing `stations` key on an ok reply is a contract violation, not
        // an empty result: an honest zero-hit reply carries an empty array.
        guard let stations = reply.stations else { throw SourceAppError.unreadable }

        return stations.map(\.station)
    }

    /// A `stations` collection from a reply `SourceAppControl.send` already
    /// decoded (Part 2's Live and Personal reads). The same row decoder as the
    /// search: every field `WireStation` requires is required here, `url`
    /// included, and one bad row fails the whole read rather than shortening
    /// the list. A missing or non-array collection is unreadable, never empty.
    static func stations(fromWire value: Any?) throws -> [Station] {
        guard let rows = value as? [Any] else { throw SourceAppError.unreadable }
        return try decodeWire([SliceStationReply.WireStation].self, from: rows).map(\.station)
    }

    /// One `station` from `slice.station`: an explicit null is Apple not
    /// carrying it (nil, a normal answer); an absent key or a non-object is a
    /// contract violation.
    static func station(fromWire value: Any?) throws -> Station? {
        switch value {
        case is NSNull:
            return nil
        case let object as [String: Any]:
            return try decodeWire(SliceStationReply.WireStation.self, from: object).station
        default:
            throw SourceAppError.unreadable
        }
    }

    private static func decodeWire<T: Decodable>(_ type: T.Type, from object: Any) throws -> T {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let decoded = try? JSONDecoder().decode(type, from: data) else {
            throw SourceAppError.unreadable
        }
        return decoded
    }

    // MARK: - wire types

    private struct SliceRequestBody: Encodable {
        let op: String
        let term: String
        let limit: Int
    }

    struct SliceStationReply: Decodable {
        struct Failure: Decodable {
            let kind: String
            let detail: String
        }
        struct WireStation: Decodable {
            let id: String
            let name: String
            let url: String
            let isLive: Bool?
            let artworkURL: String?
            enum CodingKeys: String, CodingKey {
                case id, name, url
                case isLive = "is_live"
                case artworkURL = "artwork_url"
            }
            var station: Station {
                Station(id: id, name: name, url: url, isLive: isLive, artworkURL: artworkURL)
            }
        }
        let ok: Bool
        let stations: [WireStation]?
        let error: Failure?
    }

    // MARK: - transport

    /// One request, one newline-terminated reply, then close. Blocking by
    /// design: the only caller already runs on a detached thread, matching the
    /// discipline the REST catalog reads use.
    static func sendOverUnixSocket(path: String, line: String) throws -> String {
        try send(path: path, line: line, timeout: TimeInterval(timeoutSeconds))
    }

    /// The one choke point. The live Mac path goes through the Mac link
    /// router (paired loopback TLS, or this socket as the fallback, section 2
    /// of the pairing-link score); every other path is the plain Unix socket.
    private static func send(path: String, line: String, timeout: TimeInterval) throws -> String {
        if path == socketPath { return try MacSpanDACLink.guarded().send(line: line, timeout: timeout) }
        return try sendOverUnixPath(path, line: line, timeout: timeout)
    }

    /// One request over the Unix socket at `path`, never routed. Only the
    /// router and `send` call it.
    ///
    /// `reportsRefusedConnect` is the Mac link's: a connect refused outright
    /// (ECONNREFUSED: the file is there and nobody listens, which is what a quit
    /// SpanDAC leaves behind) then throws `SpanDACConnectRefused` instead of
    /// `.notRunning`, so the router can tell it from every other failure. It is
    /// only ever thrown at the connect, before any byte of the request is sent.
    /// ENOENT, EACCES, a timeout and everything after the connect keep their
    /// words. Off for every other caller.
    static func sendOverUnixPath(_ path: String, line: String, timeout: TimeInterval,
                                  reportsRefusedConnect: Bool = false) throws -> String {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < capacity else { throw SourceAppError.notRunning }
        withUnsafeMutablePointer(to: &addr.sun_path) { raw in
            raw.withMemoryRebound(to: CChar.self, capacity: capacity) { dst in
                for (i, b) in bytes.enumerated() { dst[i] = CChar(bitPattern: b) }
                dst[bytes.count] = 0
            }
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SourceAppError.notRunning }
        defer { close(fd) }

        var tv = socketTimeval(timeout)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        // A connect failure is classified rather than flattened. The earlier
        // comment here argued that ECONNREFUSED and ENOENT "would add words
        // without adding an action" — true when the only consumer was Radio's
        // one-line search message, false for a readiness indicator, whose entire
        // job is to say WHICH failure this is. EACCES in particular is not fixed
        // by opening the app, so reporting it as "not running" sends a person
        // after the wrong thing.
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connected != 0 {
            switch errno {
            case ECONNREFUSED where reportsRefusedConnect:
                throw SpanDACConnectRefused()
            case ENOENT, ECONNREFUSED:
                throw SourceAppError.notRunning
            case EACCES, EPERM:
                throw SourceAppError.socketUnavailable("permission denied")
            case ETIMEDOUT:
                throw SourceAppError.timedOut
            default:
                throw SourceAppError.socketUnavailable("connect failed (errno \(errno))")
            }
        }

        let payload = Array((line + "\n").utf8)
        var sent = 0
        while sent < payload.count {
            let n = payload[sent...].withUnsafeBufferPointer {
                write(fd, $0.baseAddress, $0.count)
            }
            guard n > 0 else { throw SourceAppError.notRunning }
            sent += n
        }

        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buf, buf.count)
            // A timed-out read and a truncated reply used to be one outcome, so a
            // wedged app and a broken one read identically. SO_RCVTIMEO surfaces
            // as EAGAIN/EWOULDBLOCK.
            if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { throw SourceAppError.timedOut }
            if n <= 0 { break }
            out.append(contentsOf: buf[0..<n])
            if out.last == UInt8(ascii: "\n") { break }
            // The app's own frame ceiling. A reply past it is a broken peer, not
            // a big result, and reading forever is how a client wedges.
            if out.count > 64 * 1024 { throw SourceAppError.unreadable }
        }
        guard let text = String(data: out, encoding: .utf8), !text.isEmpty else {
            throw SourceAppError.unreadable
        }
        return text
    }
}

// MARK: - Playback through the source app
//
// The second half of the bridge, in this file rather than its own because it is
// the SAME disposable debt: it shares the transport and the error vocabulary
// above, and one file is one deletion when the public contract package lands.

/// Sending a chosen track to the source app to play.
///
/// One method, matching `StationSearching`'s discipline. This is not a transport
/// abstraction and must not grow into one.
protocol SourcePlaying {
    func play(catalogID: String) throws
}

/// TEMPORARY. Hands one catalog id to the MusicTUISource app over the
/// disposable `slice.*` wire, so a Discover track plays on the source rather
/// than in Music.app.
///
/// **One track, never a queue.** The wire has no queue operation, so this
/// deliberately cannot express "and then the rest of the album". Discover's
/// footer drops "from here" in this mode for exactly that reason.
///
/// **It fails closed and never falls back.** A refusal is thrown for the caller
/// to show; silently playing in Music.app instead would be the provider
/// precedence decision Anthony reserved to himself.
struct SourceAppPlayback: SourcePlaying {

    private let path: String
    private let transport: (String, String) throws -> String

    init(path: String = SourceAppStationSearch.socketPath) {
        self.path = path
        self.transport = SourceAppStationSearch.sendOverUnixSocket
    }

    /// Seam for tests: request shaping and reply decoding without a socket,
    /// which is the part that can be wrong in a way a person notices.
    init(path: String, transport: @escaping (String, String) throws -> String) {
        self.path = path
        self.transport = transport
    }

    func play(catalogID: String) throws {
        let request = PlayRequestBody(op: "slice.play", id: catalogID)
        guard let body = try? JSONEncoder().encode(request),
              let line = String(data: body, encoding: .utf8) else {
            throw SourceAppError.unreadable
        }

        let raw = try transport(path, line)

        guard let data = raw.data(using: .utf8),
              let reply = try? JSONDecoder().decode(PlayReply.self, from: data) else {
            throw SourceAppError.unreadable
        }

        guard reply.ok else {
            // A refusal with no detail has always been an unreadable reply;
            // only `player_disconnected` may omit it.
            if let failure = reply.error, failure.detail == nil, failure.kind != "player_disconnected" {
                throw SourceAppError.unreadable
            }
            throw SourceAppError.fromSimpleFailureKind(reply.error?.kind, detail: reply.error?.detail)
        }

        // `ok` alone is not the answer. Before 2026-09-13 the app reported a
        // MusicKit error or its own settle timeout as a failed STATE on an ok
        // reply, so a client trusting `ok` printed "Playing" over a play that did
        // not happen. A current app replies `ok:false` with the command's own
        // failure instead, but the status is still checked independently: any
        // ok reply that is not `playing` is rejected, and a missing status is a
        // contract violation rather than a success -- the same rule the station
        // search applies to a missing array.
        guard let playback = reply.status?.playback else { throw SourceAppError.unreadable }
        guard playback == "playing" else { throw SourceAppError.didNotStart(playback) }
    }

    private struct PlayRequestBody: Encodable {
        let op: String
        let id: String
    }

    private struct PlayReply: Decodable {
        struct Failure: Decodable {
            let kind: String
            /// Required for every kind but `player_disconnected`, whose
            /// sentence has a fallback here (see `play`).
            let detail: String?
        }
        struct Status: Decodable {
            let playback: String
        }
        let ok: Bool
        let status: Status?
        let error: Failure?
    }
}

// MARK: - The source app, as one peer

/// Everything MusicTUI sends to the source app, reached through one value so the
/// routing coordinator hands a branch ONE client rather than a loose set.
///
/// TEMPORARY, the same slice debt as the rest of this file. It grows source-shaped
/// methods per surface as the matrix rows are routed. It deliberately holds NO
/// queue or playback state: the app owns the player, its window mutates it
/// independently of any client, and a TUI and a CLI process would each hold a
/// different copy (Codex B3, 2026-09-13).
struct SourceAppClient {
    let playback: SourcePlaying
    let stationSearch: StationSearching
    let control: SourceControlling
    let discover: DiscoverFeedReading

    /// Where this client sends, and the command transport its members share
    /// (not the library reads' longer-timeout one). For a caller that sends
    /// ops no member models (SpanDAC's library add, lookup and playlist ops),
    /// so they travel over this client's own connection, with whatever it
    /// wraps around it, rather than one rebuilt from the path.
    let path: String
    let transport: (String, String) throws -> String
    /// The transport for `slice.libraryAddPlaylist` alone: SpanDAC may take up to
    /// 40 s to answer it, so it waits longer than a command does (W6).
    let catalogPlaylistAddTransport: (String, String) throws -> String

    init(path: String = SourceAppStationSearch.socketPath) {
        self.path = path
        transport = SourceAppStationSearch.sendOverUnixSocket
        catalogPlaylistAddTransport = SourceAppStationSearch.sender(
            timeoutSeconds: spandacCatalogPlaylistAddTimeoutSeconds)
        playback = SourceAppPlayback(path: path)
        stationSearch = SourceAppStationSearch(path: path)
        control = SourceAppControl(path: path)
        discover = BridgeDiscoverFeed(path: path)
    }

    /// Seam for tests, matching the members' own.
    init(path: String, transport: @escaping (String, String) throws -> String) {
        self.path = path
        self.transport = transport
        self.catalogPlaylistAddTransport = transport
        playback = SourceAppPlayback(path: path, transport: transport)
        stationSearch = SourceAppStationSearch(path: path, transport: transport)
        control = SourceAppControl(path: path, transport: transport)
        discover = BridgeDiscoverFeed(path: path, transport: transport)
    }

    /// The same, with the library reads and `slice.queue` on a transport of
    /// their own (a longer timeout), as the Unix client has.
    init(path: String, transport: @escaping (String, String) throws -> String,
         libraryTransport: @escaping (String, String) throws -> String,
         catalogPlaylistAddTransport: ((String, String) throws -> String)? = nil) {
        self.path = path
        self.transport = transport
        self.catalogPlaylistAddTransport = catalogPlaylistAddTransport ?? libraryTransport
        playback = SourceAppPlayback(path: path, transport: transport)
        stationSearch = SourceAppStationSearch(path: path, transport: transport)
        control = SourceAppControl(path: path, transport: transport, libraryTransport: libraryTransport)
        discover = BridgeDiscoverFeed(path: path, transport: transport)
    }

    /// Bridge's readiness for the Output tab. Never throws: a tab that cannot
    /// render its own status is worse than one showing why.
    ///
    /// **Every failure keeps its own words.** This was `(try?  …) ?? .notRunning`,
    /// which turned a permission error, a timeout, a malformed reply and a
    /// missing app into one sentence — and printed "SpanDAC is not running" over a
    /// running Bridge on 2026-09-16. A `try?` here is not a shortcut; it is the
    /// defect.
    func readiness() -> SourceReadiness {
        do {
            return try control.status().readiness
        } catch {
            return SourceReadiness.from(error)
        }
    }
}

/// A Bridge row the matrix routes to the source but nothing has wired yet.
///
/// Deliberately explicit and greppable: during dogfood these are the rows still
/// to come, and a person meets a clear sentence instead of silence or a crash.
/// Every one of these must be gone before v1 is done.
func bridgeNotWiredYet(_ what: String) -> ActionError {
    ActionError(message: "\(what) is not wired to SpanDAC yet")
}

// MARK: - Control: status, transport and queue
//
// The rest of the bridge, in this file for the same reason as the play path: it
// is the same disposable slice debt and one file is one deletion.

/// What Bridge reports about itself. `readiness` answers the Output tab's
/// question (ruling 12.13, DoD 12); the rest is what Now needs later.
struct SourceStatus: Equatable {
    let playback: String
    let title: String?
    let artist: String?
    let readiness: SourceReadiness
    let queuePhase: String?
    let queueRequested: Int?
    let queuePresent: Int?
    /// Why an `invalid` queue stopped, in the app's words.
    var queueReason: String? = nil
    /// How many songs were ready before an `invalid` queue failed. **Not
    /// `queuePresent`:** on invalid the app sends `present` as nil, and this is
    /// the history that remains.
    var queueBuiltBeforeFailure: Int? = nil
    /// Playback position, 0-based within the PRESENT entries. A different
    /// quantity from `queuePresent`, which counts songs ready while building.
    var queueIndex: Int? = nil
    /// What the SpanDAC says is on its output. Nil when the reply carries no
    /// `output` key (a SpanDAC that predates it), which is read as before.
    var output: SourceOutputInfo? = nil
    /// Elapsed and total seconds of the playing song, and its cover art URL.
    /// **Optional on the wire:** absent when SpanDAC does not know, and an
    /// older SpanDAC never sends them, so nil reads exactly as before (no
    /// progress bar, the placeholder cover).
    var positionSeconds: Double? = nil
    var durationSeconds: Double? = nil
    var artworkURL: String? = nil
    /// The playing song's Music.app persistent ID, verbatim as a signed
    /// decimal alias (e.g. "-596357614188841472"; `persistentIDHex(fromAlias:)`
    /// converts it to the hex AppleScript takes), when SpanDAC knows it. Optional on
    /// the wire. The Now tab uses it to pull the cover out of the library when
    /// there is no fetchable `artworkURL`.
    var persistentID: String? = nil
    /// Which of the rows the client sent in its current play request is
    /// playing (`row`, 0-based), and the rows after it in play order
    /// (`next_rows`, the upcoming rows SpanDAC sends, following shuffle when its
    /// queue does, at most 5,000 of them: SpanDAC's own bound, which
    /// `nextRowsSanityCap` matches).
    /// Indexes into the SENT list (`RoutingCoordinator.spanDACPlayedRows`),
    /// not into the present entries. Optional on the wire; a malformed value is
    /// absent, and a negative index is dropped.
    var row: Int? = nil
    var nextRows: [Int]? = nil
    /// SpanDAC's own shuffle and repeat state (`slice.shuffle` / `slice.repeat`
    /// builds), and the raw `capabilities` of the same reply. All optional on
    /// the wire: an older SpanDAC sends none, which reads as no shuffle/repeat
    /// control (see `SourceStatus.offersShuffle` / `offersRepeat`).
    var shuffle: Bool? = nil
    /// "off" | "one" | "all" as the app sends it; anything else is nil.
    var repeatMode: String? = nil
    var capabilities: [String] = []
    /// `slice.status`'s optional `"player":"disconnected"`: SpanDAC has lost its
    /// connection to Apple Music's player and only a relaunch fixes it. Absent
    /// (an older SpanDAC), or any other value, is false: this build knows one
    /// word and ignores the rest. Folded into `readiness`, never into `dataReadiness`.
    var playerDisconnected: Bool = false
    /// `readiness` as it reads with the player left out: authorization, contract
    /// and DAC only. Nil on a status built by hand, which reads as `readiness`.
    /// `dataReadiness` starts from this, so a disconnected player (a sound
    /// problem) can never make SpanDAC unfit to serve music data.
    var readinessIgnoringPlayer: SourceReadiness? = nil
    /// `slice.status`'s optional `queue_token`: the token of the assignment now
    /// standing in SpanDAC's player (Codex 106, finding 6). Opaque, compared for
    /// equality only. Absent from an older SpanDAC, and from a newer one once the
    /// player is unloaded or nothing SpanDAC assigned stands; a blank value is
    /// absent too.
    var queueToken: String? = nil
    /// SpanDAC's licence object. Nil when the reply carries none, which is read
    /// as serving (an older SpanDAC, or one built without licensing).
    var licence: SpanDACLicenceInfo? = nil
    /// Rate follow's state (`SpanDACRateFollow.swift`). Nil from an older
    /// SpanDAC, off the Mac's socket, or when the object is not readable whole.
    var rateFollow: SourceRateFollowStatus? = nil
}

/// The wire ops for SpanDAC's own shuffle and repeat.
let sourceShuffleOp = "slice.shuffle"
let sourceRepeatOp = "slice.repeat"
/// `slice.useDAC` was refused. SpanDAC's own `detail` (nil when it sent none) and,
/// when the refusal reply carries one, the status it left behind.
struct SourceUseDACRefusal: Error {
    let detail: String?
    let status: SourceStatus?
}

/// `slice.useDAC` and the capability SpanDAC lists when it serves it.
let sourceUseDACOp = "slice.useDAC"
let sourceUseDACCapability = "output.use_dac"

extension SourceStatus {
    /// Whether the app lists the op in `capabilities`: the only thing that makes
    /// the Now tab's Shuffle / Repeat cells live. An older build lists neither.
    var offersShuffle: Bool { capabilities.contains(sourceShuffleOp) }
    var offersRepeat: Bool { capabilities.contains(sourceRepeatOp) }
    /// Whether this SpanDAC can switch the Mac to its DAC on request. An older
    /// one cannot, and then the switch happens at the first play.
    var offersUseDAC: Bool { capabilities.contains(sourceUseDACCapability) }
    /// Whether this SpanDAC plays a library album, artist, playlist or the Songs
    /// list whole from a container name and a start row (`slice.playLibrary`).
    /// An older one does not, and the client keeps its page walk and id list.
    var offersPlayLibrary: Bool { capabilities.contains(sourcePlayLibraryCapability) }
}

extension SourceStatus {
    /// SpanDAC on this Mac as a DATA source: answering, authorized, speaking
    /// this build's contract. A missing or still-checking DAC is the OUTPUT's
    /// concern, never a reason to refuse a read or to keep waiting for a
    /// start; `readiness` keeps the DAC for playing there.
    ///
    /// **Coupled, named rather than hidden:** the two DAC reasons are
    /// `SourceAppControl.readiness(from:)`'s own sentences, matched only
    /// together with the DAC state that produces them. That function checks
    /// the contract and access BEFORE the DAC, so either problem still reads
    /// as not ready here.
    ///
    /// **The player is left out structurally**, not by matching its sentence:
    /// this starts from `readinessIgnoringPlayer`, computed from the same
    /// status without the player check. Data and sound are independent
    /// (2026-09-28); a SpanDAC whose player is disconnected still serves data.
    var dataReadiness: SourceReadiness {
        let basis = readinessIgnoringPlayer ?? readiness
        switch (output?.dac, basis) {
        case (.notConnected?, .unavailable("plug in your DAC")),
             (.unknown?, .unavailable("SpanDAC is still checking for a DAC")):
            return .ready
        default:
            return basis
        }
    }
}

/// The reason `SourceAppControl.readiness(from:)` gives when SpanDAC speaks a
/// contract this build does not know. Produced and recognised only here, so
/// the wording and the check cannot drift apart.
func sourceContractMismatchReason(_ contract: Int) -> String {
    "SpanDAC speaks a different version (\(contract)); update one of them"
}

/// Whether a readiness reason is `sourceContractMismatchReason`'s: a SpanDAC
/// that answers but can never serve this build, however long it is given.
func isSourceContractMismatch(_ reason: String) -> Bool {
    reason.hasPrefix("SpanDAC speaks a different version (") && reason.hasSuffix("); update one of them")
}

/// One Library or Playlist row, by the triple the app joins on.
///
/// No id: MusicTUI's persistent id means nothing to the app, and the app's
/// library ids are a different namespace from the catalogue ids `slice.play`
/// takes (probe 4). The triple is the only identity both sides share.
struct SourceLibraryRow: Equatable {
    let title: String
    let artist: String
    let album: String
}

/// Library or Playlist tracks as Bridge rows, or a refusal naming how many
/// could not be described.
///
/// **Whole or nothing.** A row whose album is unknown cannot be resolved, and
/// matching on two fields out of three is the wrong-track defect wearing a
/// smaller hat — so the SET is refused rather than quietly shortened. The app
/// refuses again if any row has no UNIQUE match; this refuses first if any row
/// could not even be described.
///
/// Lifted out of `PlaylistsScene` at step 2, unchanged including its wording, so
/// the Library and Playlist paths cannot drift apart on the rule.
func bridgeRows(from tracks: [TrackListEntry], named name: String) throws -> [SourceLibraryRow] {
    let rows = tracks.compactMap { track -> SourceLibraryRow? in
        guard let album = track.album else { return nil }
        return SourceLibraryRow(title: track.name, artist: track.artist, album: album)
    }
    guard rows.count == tracks.count else {
        throw ActionError(
            message: "\(tracks.count - rows.count) of \(tracks.count) tracks in '\(name)' have no album, so SpanDAC cannot identify them")
    }
    return rows
}

/// A Library collection as Bridge rows: the shuffle order and the start row
/// resolved the same way the Music.app branch resolves them.
///
/// **Why the start row becomes a slice.** `slice.queue` plays `ids[0]` first and
/// takes no start index, so "start at row N" can only mean "send N to the end".
/// That loses the earlier tracks from Up Next, which the Music.app branch keeps
/// — a real difference, and the same one the shipped Playlist path already
/// accepted for Enter. Shuffling ignores the start row, exactly as the
/// Music.app branch does when it resets its index to 1.
///
/// The slice is taken BEFORE the whole-or-nothing album check, so a track the
/// user did not ask to play cannot veto the play.
func bridgeCollectionRows(tracks: [TrackListEntry], shuffle: Bool, startAt: Int,
                          named name: String) throws -> [SourceLibraryRow] {
    if shuffle { return try bridgeRows(from: tracks.shuffled(), named: name) }
    guard !tracks.isEmpty else { return try bridgeRows(from: tracks, named: name) }
    let start = min(max(1, startAt), tracks.count)
    return try bridgeRows(from: Array(tracks[(start - 1)...]), named: name)
}

/// Everything MusicTUI asks Bridge to do beyond playing one catalogue id.
protocol SourceControlling {
    func status() throws -> SourceStatus
    func resume() throws
    func pause() throws
    func next() throws
    func previous() throws
    func stop() throws
    func seek(toSeconds seconds: Double) throws
    /// Relative seek. The TUI's `[` and `]` are ±30s, and `slice.seek` already
    /// takes `offset` as the alternative to `position`.
    func seek(byOffset seconds: Double) throws
    /// SpanDAC's own shuffle and repeat (`slice.shuffle {"on"}`, `slice.repeat
    /// {"mode"}`), sent only when `status().offersShuffle` / `offersRepeat`.
    /// The default throws `.unsupported` like any op an older build lacks.
    func setShuffle(_ on: Bool) throws
    func setRepeat(_ mode: RepeatMode) throws
    /// `slice.useDAC`: SpanDAC makes the Mac's sound output its chosen DAC and
    /// answers with the fresh status (nil when the reply carries none). Sent
    /// only when `status().offersUseDAC`. Refused with `.refused(detail)` when
    /// there is no chosen DAC present (`bad_request`) or the switch could not be
    /// confirmed (`output_unconfirmed`).
    func useDAC() throws -> SourceStatus?
    func queue(rows: [SourceLibraryRow]) throws
    func queue(catalogIDs: [String]) throws
    func playStation(id: String, named name: String) throws
    /// One page of the app's own MusicKit library (contract 3). `cursor` nil
    /// starts at the beginning; the cursor that comes back is opaque and goes
    /// back unread.
    func librarySongs(cursor: String?, limit: Int) throws -> MusicPage
    /// Queue exactly these library rows, by the ids a Bridge page gave us.
    /// Returns `skipped_unavailable` (Addendum U, U-R5): how many of the
    /// requested songs Bridge silently dropped because it could not
    /// establish they are playable, 0 included. 0 on every reply from an
    /// older Bridge that predates the field (D6 holds).
    ///
    /// `startRequired` (Addendum U, Bridge-as-built): `true` when the person
    /// picked a specific row to start from — Enter on a track row — `false`
    /// for a whole-collection play (`p`/`s`). Sent as an explicit
    /// `"start_required": <bool>` on EVERY call, never omitted: Codex's
    /// review (f70150a0) reports Bridge now treats an ABSENT field as a
    /// legacy request and refuses it, so the client can no longer rely on
    /// omission meaning `false` (defaulted `false` only so the one existing
    /// direct call in `BridgeMusicProviderTests`, which predates this field,
    /// keeps compiling — it still sends the key, just with `false`).
    func queue(libraryIDs: [String], startRequired: Bool) throws -> Int
    /// `queue(libraryIDs:startRequired:)`'s exact request, also returning the
    /// `queue_token` its reply carried (nil from a SpanDAC that predates it), so
    /// the rows the client kept for this play can be tied to the assignment it
    /// made (Codex 106, finding 6).
    func queueRetainingToken(libraryIDs: [String], startRequired: Bool) throws -> (skippedUnavailable: Int, queueToken: String?)
    /// The same request with the output's optional `skip_not_in_library: true`
    /// (2026-11-11): songs its library does not hold are left out and counted
    /// (`skippedNotInLibrary`, 0 from an older SpanDAC, which ignores the field
    /// and refuses such a queue whole). Sent ONLY when `skipNotInLibrary` is
    /// true; false is the request every other caller has always sent.
    func queueRetainingToken(libraryIDs: [String], startRequired: Bool, skipNotInLibrary: Bool) throws
        -> (skippedUnavailable: Int, queueToken: String?, skippedNotInLibrary: Int)
    /// The same request with the output's second optional opt-in,
    /// `skip_repeated: true` (2026-11-12): a repeated id or an exactly equal
    /// title is asked for once, the first surviving copy kept, and counted
    /// (`skippedRepeated`, 0 from an older SpanDAC, which ignores the field and
    /// refuses such a queue). Sent ONLY when `skipRepeated` is true.
    func queueRetainingToken(libraryIDs: [String], startRequired: Bool, skipNotInLibrary: Bool,
                             skipRepeated: Bool) throws
        -> (skippedUnavailable: Int, queueToken: String?, skippedNotInLibrary: Int, skippedRepeated: Int)
    /// `slice.playLibrary`: play one library container whole, named by kind, id
    /// and start row, with no id list and no page walk. Sent only when
    /// `capabilities()` lists `play.library`.
    func playLibrary(kind: LibraryPlayKind, id: String?, start: LibraryPlayStart?, listRev: String?,
                     shuffle: Bool) throws -> SpanDACPlayResult
    /// The same, saying whether the client wants a playlist's songs that are not
    /// in the library SKIPPED (`skip_not_in_library`, 2026-11-07). Sent as
    /// `true` only for a playlist and only when true, never as an explicit
    /// `false`: absent is the older request, and SpanDAC then refuses such a
    /// playlist whole, as it always did. Only a client that shows the notice asks.
    func playLibrary(kind: LibraryPlayKind, id: String?, start: LibraryPlayStart?, listRev: String?,
                     shuffle: Bool, skipNotInLibrary: Bool) throws -> SpanDACPlayResult
    /// `slice.listRev`: a container's complete-list revision without its rows.
    func listRev(kind: LibraryPlayKind, id: String?) throws -> SpanDACListRev
    /// `slice.listRev` for a client that skips playlist songs that are not in
    /// the library: the revision must describe the list it reads and plays.
    func listRev(kind: LibraryPlayKind, id: String?, skipNotInLibrary: Bool) throws -> SpanDACListRev
    /// `slice.queueJump`: jump the player to one row of the queue being shown,
    /// named by its `queue_token` and 0-based `row`. Sent only when
    /// `capabilities()` lists `queue.jump`.
    func queueJump(token: String, row: Int) throws -> SpanDACQueueJumpResult
    /// `slice.libraryRefresh`: ask SpanDAC to rebuild its library snapshot now.
    /// Sent only when `capabilities()` lists `library.refresh`.
    func libraryRefresh() throws -> SpanDACLibraryRefreshOutcome
    /// `slice.status`'s rebuild facts: the SpanDAC process answering
    /// (`library_instance`) and how the latest rebuild ended (`library_refresh`).
    func libraryRefreshStatus() throws -> SpanDACLibraryRefreshStatus
    /// `slice.status` read once for covers: supported only when `capabilities`
    /// contains `slice.libraryArtwork` AND `library_instance` is a non-blank string.
    func libraryArtworkReadiness() throws -> LibraryArtworkReadiness
    /// `slice.libraryArtwork`, first chunk, over the library transport.
    func libraryArtwork(kind: LibraryArtworkKind, id: String, generation: Int, libraryInstance: String,
                        px: Int) throws -> LibraryArtworkReply
    /// `slice.libraryArtwork`, a later chunk by the opaque cursor, over the library transport.
    func libraryArtworkChunk(cursor: String) throws -> LibraryArtworkReply
    // NOTE: `SourceAppControl`'s own declaration below defaults `startRequired`
    // to `false`; a protocol requirement's default only applies to callers
    // holding a `SourceControlling`-typed value, so `BridgeMusicProviderTests`'
    // one direct, concrete-typed call needs the concrete default, not this one.
    /// One page of the app's own MusicKit albums (D1, contract 3 additive).
    func libraryAlbums(cursor: String?, limit: Int) throws -> MusicPage
    /// One page of the app's own MusicKit artists (D1).
    func libraryArtists(cursor: String?, limit: Int) throws -> MusicPage
    /// One album's tracks: complete, or refused — never paged, never partial (D2).
    func libraryAlbumTracks(albumID: String) throws -> MusicList
    /// One artist's albums (D2), for the drill-in.
    func libraryArtistAlbums(artistID: String) throws -> MusicList
    /// One artist's songs (D2): what an artist PLAYS.
    func libraryArtistSongs(artistID: String) throws -> MusicList
    /// One page of the app's own MusicKit playlists (D1, contract 3 additive).
    func libraryPlaylists(cursor: String?, limit: Int) throws -> MusicPage
    /// One page of one playlist's tracks: paged, stateless and fingerprinted
    /// (D4) — every page re-validates the WHOLE playlist against the
    /// snapshot, so a refusal always arrives on the first page, and a
    /// generation or membership change mid-walk restarts the read rather
    /// than stitching two observations together.
    ///
    /// `forQueue` (F4/C4): true only for the client's fresh whole-playlist
    /// play walk. Sent on the wire as `"for_queue": true`, and omitted
    /// entirely — never sent as an explicit `false` — otherwise, so an older
    /// Bridge (whose synthesized `Decodable` drops unknown keys) sees exactly
    /// the request it always has.
    func libraryPlaylistTracks(playlistID: String, cursor: String?, limit: Int, forQueue: Bool) throws -> MusicPage
    /// The same, for a client that wants songs that are not in the library
    /// SKIPPED and counted (`skip_not_in_library`, sent only when true).
    func libraryPlaylistTracks(playlistID: String, cursor: String?, limit: Int, forQueue: Bool,
                               skipNotInLibrary: Bool) throws -> MusicPage

    // Slice 3, Part 2, P1: the members the provider surfaces read through
    // (`ProviderSurfaces.swift`, D1). Each has a default below throwing
    // `.unsupported(<its wire op>)`, so every conformer written before Part 2
    // keeps compiling and reads exactly like an older Bridge's `unknown_op`.

    /// Discover's rails (`slice.recommendations`), decoded by
    /// `BridgeDiscoverFeed`'s rules.
    func recommendations(limit: Int) throws -> [DiscoverRail]
    /// A Discover container's tracks (`slice.containerTracks` with its kind);
    /// a station or a song has none and spends no request.
    func containerTracks(for item: DiscoverItem) throws -> [DiscoverItem]
    /// Station search, with the shipped adapter's request bytes and refusal
    /// decoding (`SourceAppStationSearch`).
    func searchStations(term: String, limit: Int) throws -> [Station]
    /// `slice.liveStations` (D5).
    func liveStations() throws -> [Station]
    /// `slice.personalStations` (D5).
    func personalStations() throws -> [Station]
    /// `slice.station` (D5): nil when Apple does not carry the station.
    func station(id: String) throws -> Station?
    /// `slice.search` (D5): songs and albums, unpaged.
    func searchCatalogue(term: String, limit: Int) throws -> [CatalogueRecord]
    /// Discover's catalogue search: one `slice.status` for the capabilities,
    /// then one `slice.search`, with `"artists": true` only when the status
    /// lists both `search.artist` and `slice.artistAlbums`.
    func browseCatalogue(term: String, limit: Int) throws -> CatalogueSearchResults
    /// `slice.artistAlbums {"id","limit"}`: album records and `more`.
    func artistAlbums(artistID: String, limit: Int) throws -> ArtistAlbums
    /// `slice.recentTracks` (D5).
    func recentTracks(limit: Int) throws -> [HistoryItem]
    /// `slice.heavyRotation` (D5).
    func heavyRotation(limit: Int) throws -> [HistoryItem]
    /// The same `slice.queue {"ids"}` request `queue(catalogIDs:)` sends,
    /// returning `skipped_unavailable` (0 from a Bridge that predates it).
    /// `queue(catalogIDs:)` itself is untouched.
    func queueReportingSkips(catalogIDs: [String]) throws -> Int
    /// The same request again, also returning the reply's `queue_token`, for
    /// the caller that keeps the rows it sent (the DJ's artist mix).
    func queueRetainingToken(catalogIDs: [String]) throws -> (skippedUnavailable: Int, queueToken: String?)

    // Discover's self-named sections under SpanDAC data
    // (`BridgeDiscoverSections.swift`). Each is sent only when `capabilities()`
    // names its op.

    /// `slice.status`'s raw `capabilities`; empty when the status carries none.
    func capabilities() throws -> [String]
    /// `slice.recentlyAdded` (no request fields).
    func recentlyAdded() throws -> [DiscoverItem]
    /// `slice.recentStations {"limit"}`.
    func recentStations(limit: Int) throws -> [DiscoverItem]
    /// `slice.charts` (no request fields).
    func charts() throws -> DiscoverSectionCharts
    /// `slice.genres` (no request fields). Genre browse, step 2.
    func genres() throws -> [DiscoverGenre]
    /// `slice.charts {"genre"}`: one genre's three charts.
    func charts(genre: String) throws -> DiscoverSectionCharts
}

/// Defaults for the Part 2 members: an older conformer reads as an older
/// Bridge, naming the op it does not serve, never as an empty answer.
extension SourceControlling {
    /// A conformer written before the token reports none, which reads as an
    /// older SpanDAC: today's title-checked rows.
    func queueRetainingToken(libraryIDs: [String], startRequired: Bool) throws -> (skippedUnavailable: Int, queueToken: String?) {
        (try queue(libraryIDs: libraryIDs, startRequired: startRequired), nil)
    }
    /// A conformer written before the opt-in has nowhere to put the flag: the
    /// request is the older one and it reports no count.
    func queueRetainingToken(libraryIDs: [String], startRequired: Bool, skipNotInLibrary: Bool) throws
        -> (skippedUnavailable: Int, queueToken: String?, skippedNotInLibrary: Int) {
        let sent = try queueRetainingToken(libraryIDs: libraryIDs, startRequired: startRequired)
        return (sent.skippedUnavailable, sent.queueToken, 0)
    }
    /// A conformer written before this opt-in has nowhere to put the flag.
    func queueRetainingToken(libraryIDs: [String], startRequired: Bool, skipNotInLibrary: Bool,
                             skipRepeated: Bool) throws
        -> (skippedUnavailable: Int, queueToken: String?, skippedNotInLibrary: Int, skippedRepeated: Int) {
        let sent = try queueRetainingToken(libraryIDs: libraryIDs, startRequired: startRequired,
                                           skipNotInLibrary: skipNotInLibrary)
        return (sent.skippedUnavailable, sent.queueToken, sent.skippedNotInLibrary, 0)
    }
    func playLibrary(kind: LibraryPlayKind, id: String?, start: LibraryPlayStart?, listRev: String?,
                     shuffle: Bool) throws -> SpanDACPlayResult {
        throw SourceAppError.unsupported(sourcePlayLibraryOp)
    }
    func listRev(kind: LibraryPlayKind, id: String?) throws -> SpanDACListRev {
        throw SourceAppError.unsupported(sourceListRevOp)
    }
    /// A conformer written before the opt-in answers as it always did: the flag
    /// has nowhere to go, so the request is the older one.
    func playLibrary(kind: LibraryPlayKind, id: String?, start: LibraryPlayStart?, listRev: String?,
                     shuffle: Bool, skipNotInLibrary: Bool) throws -> SpanDACPlayResult {
        try playLibrary(kind: kind, id: id, start: start, listRev: listRev, shuffle: shuffle)
    }
    func listRev(kind: LibraryPlayKind, id: String?, skipNotInLibrary: Bool) throws -> SpanDACListRev {
        try listRev(kind: kind, id: id)
    }
    func libraryPlaylistTracks(playlistID: String, cursor: String?, limit: Int, forQueue: Bool,
                               skipNotInLibrary: Bool) throws -> MusicPage {
        try libraryPlaylistTracks(playlistID: playlistID, cursor: cursor, limit: limit, forQueue: forQueue)
    }
    func queueJump(token: String, row: Int) throws -> SpanDACQueueJumpResult {
        throw SourceAppError.unsupported(sourceQueueJumpOp)
    }
    func libraryRefresh() throws -> SpanDACLibraryRefreshOutcome {
        throw SourceAppError.unsupported(sourceLibraryRefreshOp)
    }
    func libraryRefreshStatus() throws -> SpanDACLibraryRefreshStatus { .none }
    func libraryArtworkReadiness() throws -> LibraryArtworkReadiness {
        throw SourceAppError.unsupported(sourceLibraryArtworkOp)
    }
    func libraryArtwork(kind: LibraryArtworkKind, id: String, generation: Int, libraryInstance: String,
                        px: Int) throws -> LibraryArtworkReply {
        throw SourceAppError.unsupported(sourceLibraryArtworkOp)
    }
    func libraryArtworkChunk(cursor: String) throws -> LibraryArtworkReply {
        throw SourceAppError.unsupported(sourceLibraryArtworkOp)
    }
    func recommendations(limit: Int) throws -> [DiscoverRail] {
        throw SourceAppError.unsupported("slice.recommendations")
    }
    func containerTracks(for item: DiscoverItem) throws -> [DiscoverItem] {
        throw SourceAppError.unsupported("slice.containerTracks")
    }
    func searchStations(term: String, limit: Int) throws -> [Station] {
        throw SourceAppError.unsupported("slice.searchStations")
    }
    func liveStations() throws -> [Station] { throw SourceAppError.unsupported("slice.liveStations") }
    func personalStations() throws -> [Station] { throw SourceAppError.unsupported("slice.personalStations") }
    func station(id: String) throws -> Station? { throw SourceAppError.unsupported("slice.station") }
    func searchCatalogue(term: String, limit: Int) throws -> [CatalogueRecord] {
        throw SourceAppError.unsupported("slice.search")
    }
    func browseCatalogue(term: String, limit: Int) throws -> CatalogueSearchResults {
        throw SourceAppError.unsupported("slice.search")
    }
    func artistAlbums(artistID: String, limit: Int) throws -> ArtistAlbums {
        throw SourceAppError.unsupported(catalogueArtistAlbumsOp)
    }
    func recentTracks(limit: Int) throws -> [HistoryItem] { throw SourceAppError.unsupported("slice.recentTracks") }
    func heavyRotation(limit: Int) throws -> [HistoryItem] { throw SourceAppError.unsupported("slice.heavyRotation") }
    func queueReportingSkips(catalogIDs: [String]) throws -> Int { throw SourceAppError.unsupported("slice.queue") }
    func queueRetainingToken(catalogIDs: [String]) throws -> (skippedUnavailable: Int, queueToken: String?) {
        throw SourceAppError.unsupported("slice.queue")
    }
    func capabilities() throws -> [String] { throw SourceAppError.unsupported("slice.status") }
    func setShuffle(_ on: Bool) throws { throw SourceAppError.unsupported(sourceShuffleOp) }
    func setRepeat(_ mode: RepeatMode) throws { throw SourceAppError.unsupported(sourceRepeatOp) }
    func useDAC() throws -> SourceStatus? { throw SourceAppError.unsupported(sourceUseDACOp) }
    func recentlyAdded() throws -> [DiscoverItem] {
        throw SourceAppError.unsupported(BridgeDiscoverSections.recentlyAddedOp)
    }
    func recentStations(limit: Int) throws -> [DiscoverItem] {
        throw SourceAppError.unsupported(BridgeDiscoverSections.recentStationsOp)
    }
    func charts() throws -> DiscoverSectionCharts { throw SourceAppError.unsupported(BridgeDiscoverSections.chartsOp) }
    func genres() throws -> [DiscoverGenre] { throw SourceAppError.unsupported(BridgeDiscoverSections.genresOp) }
    func charts(genre: String) throws -> DiscoverSectionCharts {
        throw SourceAppError.unsupported(BridgeDiscoverSections.chartsGenreCapability)
    }
}

struct SourceAppControl: SourceControlling {

    /// The frame the app will read. A request over this is refused HERE, with a
    /// reason naming the operation, rather than being sent to be rejected as an
    /// unparseable frame with no op attached.
    static let maximumRequestBytes = 64 * 1024

    /// How long a LIBRARY read may take, and nothing else.
    ///
    /// Measured 2026-09-23: Bridge drains its MusicKit library in ~6.4s and
    /// caches it. With the cache expired, the first page paid for that drain
    /// inline and blew the shared 10s timeout, and a person opening the Library
    /// tab saw "SpanDAC did not answer in time" over an empty list. SpanDAC now
    /// serves the last snapshot immediately and refreshes behind it, so this is
    /// a SAFETY MARGIN rather than the fix — a cold start with no snapshot at
    /// all answers `warming` in milliseconds and is retried on its own hint,
    /// not waited out on this timeout. The transport ops keep 10s, where it is
    /// generous.
    static let libraryReadTimeoutSeconds: Int = 30

    private let path: String
    private let transport: (String, String) throws -> String
    /// The same transport with a longer timeout, for the library reads and for
    /// every `slice.queue`: starting a queue can wait on the player preparing
    /// its first song, and Bridge retries that once after a cold start, which
    /// together outlast the transport commands' 10s.
    let libraryTransport: (String, String) throws -> String
    /// The rate ops' transport at a stated timeout (`rateRequest(_:timeout:)`).
    /// M2 bounds a sound start to 4.5 s in all, so a rate op cannot wait on the
    /// command transport's 10 s. nil (a network SpanDAC, a test's fake
    /// transport): every rate op uses `transport` and the timeout is the
    /// transport's own.
    var rateSender: ((TimeInterval) -> (String, String) throws -> String)? = nil

    /// The Mac's own SpanDAC over its Unix socket for the rate ops, each with
    /// the timeout the transition asks for. It never starts SpanDAC.
    static func macRate(path: String = SourceAppStationSearch.socketPath) -> SourceAppControl {
        var control = SourceAppControl(path: path, transport: SourceAppStationSearch.sender(timeout: SourceRateFollow.prepareReplyWait))
        control.rateSender = { SourceAppStationSearch.sender(timeout: $0) }
        return control
    }

    init(path: String = SourceAppStationSearch.socketPath) {
        self.path = path
        self.transport = SourceAppStationSearch.sendOverUnixSocket
        self.libraryTransport = SourceAppStationSearch.sender(
            timeoutSeconds: SourceAppControl.libraryReadTimeoutSeconds)
    }

    init(path: String, transport: @escaping (String, String) throws -> String) {
        self.path = path
        self.transport = transport
        self.libraryTransport = transport
    }

    /// Seam for the one test that has to tell the two transports apart: which
    /// op goes down which socket is the part that can be wrong in a way a
    /// person notices.
    init(path: String, transport: @escaping (String, String) throws -> String,
         libraryTransport: @escaping (String, String) throws -> String) {
        self.path = path
        self.transport = transport
        self.libraryTransport = libraryTransport
    }

    func status() throws -> SourceStatus {
        let reply = try send(["op": "slice.status"])
        guard let status = reply["status"] as? [String: Any],
              let decoded = Self.decodeStatus(status, readingWith: self) else {
            throw SourceAppError.unreadable
        }
        return decoded
    }

    /// `slice.useDAC`: no uid, no other field. The reply's fresh `status`,
    /// decoded as `status()` would, or nil when it carries none.
    func useDAC() throws -> SourceStatus? {
        var refusedReply: [String: Any]?
        let reply: [String: Any]
        do {
            reply = try send(["op": sourceUseDACOp], over: transport, onRefusedReply: { refusedReply = $0 })
        } catch SourceAppError.refused(let detail) {
            // A refusal of this op keeps the status it carries (the generic send
            // throws on `ok:false` and would drop the body). `no detail` is the
            // generic decoder's stand-in for an absent one.
            throw SourceUseDACRefusal(
                detail: detail == "no detail" ? nil : detail,
                status: (refusedReply?["status"] as? [String: Any])
                    .flatMap { Self.decodeStatus($0, readingWith: self) })
        }
        guard let status = reply["status"] as? [String: Any] else { return nil }
        return Self.decodeStatus(status, readingWith: self)
    }

    static func decodeStatus(_ status: [String: Any], readingWith control: SourceAppControl) -> SourceStatus? {
        guard let playback = status["playback"] as? String else { return nil }
        let queue = status["queue"] as? [String: Any]
        return SourceStatus(playback: playback,
                            title: status["title"] as? String,
                            artist: status["artist"] as? String,
                            readiness: control.readiness(from: status),
                            queuePhase: queue?["phase"] as? String,
                            queueRequested: queue?["requested"] as? Int,
                            queuePresent: queue?["present"] as? Int,
                            queueReason: queue?["reason"] as? String,
                            queueBuiltBeforeFailure: queue?["built_before_failure"] as? Int,
                            queueIndex: queue?["index"] as? Int,
                            output: Self.outputInfo(from: status),
                            positionSeconds: Self.seconds(status["position_s"]),
                            durationSeconds: Self.seconds(status["duration_s"]),
                            artworkURL: (status["artwork_url"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                            persistentID: (status["persistent_id"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                            row: Self.index(status["row"]),
                            nextRows: (status["next_rows"] as? [Any]).map { $0.compactMap(Self.index).prefix(Self.nextRowsSanityCap).map { $0 } },
                            shuffle: Self.bool(status["shuffle"]),
                            repeatMode: (status["repeat"] as? String).flatMap { RepeatMode(rawValue: $0) }?.rawValue,
                            capabilities: status["capabilities"] as? [String] ?? [],
                            playerDisconnected: Self.playerIsDisconnected(status),
                            readinessIgnoringPlayer: control.readiness(from: status, includingPlayer: false),
                            queueToken: Self.queueToken(status["queue_token"]),
                            licence: SpanDACLicenceInfo(status: status),
                            rateFollow: SourceRateFollowStatus(status: status))
    }

    /// True only for the exact word `disconnected`; absent, null, any other
    /// string or any other type is "fine" (an older SpanDAC never sends it).
    static func playerIsDisconnected(_ status: [String: Any]) -> Bool {
        (status["player"] as? String) == "disconnected"
    }

    /// Not a product limit of this client: it keeps every row SpanDAC sends, and
    /// SpanDAC itself stops at 5,000 (`statusNextRowsMaximum`, which also keeps a
    /// whole-Songs status inside one 64 KiB reply frame). This equals that
    /// number, so a full reply is read whole, and it stops a malformed reply
    /// from allocating without bound.
    static let nextRowsSanityCap = 5000

    /// A real JSON boolean, or nil. `1` and `0` are numbers, not booleans.
    static func bool(_ raw: Any?) -> Bool? {
        guard let n = raw as? NSNumber, CFGetTypeID(n as CFTypeRef) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }

    /// A non-negative whole number, or nil. A boolean is not an index, and
    /// neither is 1.5.
    static func index(_ raw: Any?) -> Int? {
        guard let n = raw as? NSNumber, CFGetTypeID(n as CFTypeRef) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        guard d.isFinite, d >= 0, d == d.rounded(), d <= Double(Int32.max) else { return nil }
        return Int(d)
    }

    /// A non-negative, finite number of seconds, or nil. A malformed value is
    /// read as unknown rather than failing the whole status reply.
    static func seconds(_ raw: Any?) -> Double? {
        guard let n = raw as? NSNumber else { return nil }
        let d = n.doubleValue
        return d.isFinite && d >= 0 ? d : nil
    }

    /// Contract 3. The reply's rows carry MusicKit LIBRARY ids, which is the
    /// whole point: a row played by its own id needs no `(title, artist, album)`
    /// join, so the 338 rows that join could not resolve stop being a category.
    func librarySongs(cursor: String?, limit: Int = 100) throws -> MusicPage {
        try libraryPage(op: "slice.librarySongs", opName: "library", limit: limit, cursor: cursor,
                        rows: .anyKnownKind)
    }

    /// D1: MusicKit's own album entities, not song rows grouped by title —
    /// see the boundary decision in the slice-2 score.
    func libraryAlbums(cursor: String?, limit: Int = 100) throws -> MusicPage {
        try libraryPage(op: "slice.libraryAlbums", opName: "album", limit: limit, cursor: cursor,
                        rows: .exactly(.album), readsLibraryInstance: true)
    }

    /// D1.
    func libraryArtists(cursor: String?, limit: Int = 100) throws -> MusicPage {
        try libraryPage(op: "slice.libraryArtists", opName: "artist", limit: limit, cursor: cursor,
                        rows: .exactly(.artist))
    }

    /// D2: an album's tracks, complete or refused, never paged and never
    /// partial. A dropped track would silently shorten the album, so a row of
    /// the wrong or an unknown kind fails the whole read rather than being
    /// skipped (unlike the paged Songs list, where an unrecognised row kind is
    /// merely something this build does not serve yet).
    func libraryAlbumTracks(albumID: String) throws -> MusicList {
        try libraryContainer(op: "slice.libraryAlbumTracks", opName: "album tracks",
                             id: albumID, rows: .exactly(.song))
    }

    /// D2.
    func libraryArtistAlbums(artistID: String) throws -> MusicList {
        try libraryContainer(op: "slice.libraryArtistAlbums", opName: "artist albums",
                             id: artistID, rows: .exactly(.album), readsLibraryInstance: true)
    }

    /// D2: every song of the artist; Bridge refuses over its queue bound
    /// (F5: since counting availability before refusing, this can now return
    /// more than 100 rows — the client applies no row bound of its own).
    func libraryArtistSongs(artistID: String) throws -> MusicList {
        try libraryContainer(op: "slice.libraryArtistSongs", opName: "artist songs",
                             id: artistID, rows: .exactly(.song))
    }

    /// D1: MusicKit's own playlist entities, alphabetical (SourceCore's own
    /// order, not Music.app's).
    func libraryPlaylists(cursor: String?, limit: Int = 100) throws -> MusicPage {
        try libraryPage(op: "slice.libraryPlaylists", opName: "playlist", limit: limit, cursor: cursor,
                        rows: .exactly(.playlist), readsLibraryInstance: true)
    }

    /// D4: paged and STATELESS — Bridge re-reads and re-validates the whole
    /// playlist on every page, so a `stale_generation` can arrive on any page,
    /// not only the first. Rows are byte-for-byte the `slice.librarySongs`
    /// row shape, in the playlist's own order, with repeats kept; a row of
    /// any other kind is `malformedReply`, never dropped, for the same
    /// fail-closed reason as the container reads.
    ///
    /// `forQueue` (F4/C4): sent as `"for_queue": true` only when true — never
    /// an explicit `false` — so an older Bridge that predates the field sees
    /// today's request unchanged.
    func libraryPlaylistTracks(playlistID: String, cursor: String?, limit: Int = 500,
                               forQueue: Bool = false) throws -> MusicPage {
        try libraryPlaylistTracks(playlistID: playlistID, cursor: cursor, limit: limit, forQueue: forQueue,
                                  skipNotInLibrary: false)
    }

    /// `skipNotInLibrary` (2026-11-07): sent as `"skip_not_in_library": true`
    /// only when true — never an explicit `false` — so SpanDAC sees the request
    /// it always has unless the caller shows the notice for what it skips.
    func libraryPlaylistTracks(playlistID: String, cursor: String?, limit: Int, forQueue: Bool,
                               skipNotInLibrary: Bool) throws -> MusicPage {
        try libraryPage(op: "slice.libraryPlaylistTracks", opName: "playlist tracks", limit: limit,
                        cursor: cursor, id: playlistID, rows: .exactly(.song),
                        readsSkippedVideos: true, forQueue: forQueue, skipNotInLibrary: skipNotInLibrary)
    }

    /// Which row kinds a paged list or a container read accepts, and what it
    /// does with anything else.
    ///
    /// **`.anyKnownKind` is Songs alone**, unchanged from before this slice: any
    /// row this build recognises is accepted whatever its kind, and only a kind
    /// this build has never heard of is dropped (the Discover precedent).
    ///
    /// **`.exactly(kind)` is every op D1/D2 add.** A row of any OTHER kind —
    /// recognised or not — is `malformedReply`, never dropped: a dropped album,
    /// artist or track would silently shorten a list or an album with nothing
    /// to say why, which the fail-closed rule for the library path exists to
    /// prevent.
    private enum LibraryRowPolicy {
        case anyKnownKind
        case exactly(MusicRow.Kind)
    }

    /// C-HANDOFF (score: data route and output, step 7): a library SONG row
    /// may carry `alias`, the persistent ID SpanDAC reported, verbatim. Read
    /// only from a song and only as text; absent, or on any other kind of row,
    /// it is nil, and a play that needs it refuses rather than guesses.
    private static func withAlias(_ row: MusicRow, from item: [String: Any]) -> MusicRow {
        guard row.kind == .song else { return row }
        var carried = row
        carried.alias = item["alias"] as? String
        // Groundwork, read by nothing yet: `catalog_id` is optional and only
        // usable as a non-empty ASCII digit string; anything else is absent.
        if let catalogID = item["catalog_id"] as? String,
           !catalogID.isEmpty, catalogID.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) {
            carried.catalogID = catalogID
        }
        return carried
    }

    /// One row, decoded under `policy`, or the reason the whole read fails.
    private func libraryRow(_ item: [String: Any], opName: String,
                            policy: LibraryRowPolicy) throws -> MusicRow? {
        switch (policy, readMusicRow(item)) {
        case (.anyKnownKind, .row(let row)):
            return Self.withAlias(row, from: item)
        case (.anyKnownKind, .unknownKind):
            return nil
        case (.exactly(let kind), .row(let row)) where row.kind == kind:
            return Self.withAlias(row, from: item)
        case (.exactly, .row(let row)):
            throw SourceAppError.malformedReply(
                "SpanDAC's \(opName) list contains a row of kind \(row.kind.rawValue)")
        case (.exactly, .unknownKind(let kind)):
            throw SourceAppError.malformedReply("SpanDAC's \(opName) list contains a row of kind \(kind)")
        case (_, .malformed(let what)):
            throw SourceAppError.malformedReply("SpanDAC's \(opName) page contains \(what)")
        }
    }

    /// FAIL CLOSED, shared by every paged library list (`slice.librarySongs`,
    /// `slice.libraryAlbums`, `slice.libraryArtists`). Every field the contract
    /// requires is required here, and a page that does not satisfy it is
    /// refused rather than read as a SHORTER LIBRARY. That is the whole risk on
    /// this op: a truncated or half-written page is indistinguishable from a
    /// genuine last page unless the client insists on the contract, and a
    /// person would be shown a library missing rows with nothing to tell them
    /// so. It matters more the moment these frames cross a network to an iPad.
    private func libraryPage(op: String, opName: String, limit: Int, cursor: String?,
                             id: String? = nil, rows policy: LibraryRowPolicy,
                             readsSkippedVideos: Bool = false, forQueue: Bool = false,
                             skipNotInLibrary: Bool = false,
                             readsLibraryInstance: Bool = false) throws -> MusicPage {
        var body: [String: Any] = ["op": op, "limit": limit]
        if let cursor { body["cursor"] = cursor }
        if let id { body["id"] = id }
        // Additive (F4/C4): sent only when true, never an explicit `false` —
        // an older Bridge's synthesized `Decodable` drops an unknown key, so
        // omitting it entirely keeps today's request byte-for-byte for every
        // OTHER caller of this shared helper.
        if forQueue { body["for_queue"] = true }
        if skipNotInLibrary { body["skip_not_in_library"] = true }
        let reply = try send(body, over: libraryTransport)

        guard let items = reply["items"] as? [[String: Any]] else {
            throw SourceAppError.malformedReply("SpanDAC's \(opName) page is missing items")
        }
        guard let generation = reply["generation"] as? Int else {
            throw SourceAppError.malformedReply("SpanDAC's \(opName) page is missing generation")
        }
        guard let total = reply["total"] as? Int else {
            throw SourceAppError.malformedReply("SpanDAC's \(opName) page is missing total")
        }
        // A MISSING key and an explicit null are different claims: null says
        // "this is the last page", absent says nothing at all. Read as one they
        // were the same thing, so a page that lost its cursor ended the walk
        // and the rest of the library silently did not exist. `JSONSerialization`
        // gives `NSNull` for an explicit null and nothing for an absent key,
        // which is exactly the distinction needed.
        guard let cursorValue = reply["next_cursor"] else {
            throw SourceAppError.malformedReply("SpanDAC's \(opName) page is missing next_cursor")
        }
        let nextCursor: String?
        switch cursorValue {
        case is NSNull:            nextCursor = nil          // terminal, and says so
        case let text as String:   nextCursor = text
        default:
            throw SourceAppError.malformedReply(
                "SpanDAC's \(opName) page has a next_cursor that is neither text nor null")
        }

        var rows: [MusicRow] = []
        for item in items {
            if let row = try libraryRow(item, opName: opName, policy: policy) { rows.append(row) }
        }
        // C-HANDOFF's self-check: whether SpanDAC reports song identities at all.
        LibraryAliasSelfCheck.shared.observe(rows)

        // C1a (D9/D11): ONLY `slice.libraryPlaylistTracks` carries this field,
        // and only that op requires it. An absent or negative count is a
        // malformed reply rather than a silent 0, because a missing count
        // would hide a skip from the person — the whole reason Revision 3
        // exists is that a skip must always be STATED.
        var skippedVideos = 0
        if readsSkippedVideos {
            guard let raw = reply["skipped_videos"] else {
                throw SourceAppError.malformedReply("SpanDAC's \(opName) page is missing skipped_videos")
            }
            guard let skipped = raw as? Int, skipped >= 0 else {
                throw SourceAppError.malformedReply(
                    "SpanDAC's \(opName) page has a skipped_videos that is not a count")
            }
            skippedVideos = skipped
        }
        // Additive and OPTIONAL (2026-11-07): sent only when more than 0, and
        // never by an older SpanDAC, so absent is 0. A value that is not a
        // positive count is a malformed reply, as `skipped_videos` is.
        var skippedNotInLibrary = 0
        if readsSkippedVideos, let raw = reply["skipped_not_in_library"] {
            guard let skipped = raw as? Int, skipped >= 0 else {
                throw SourceAppError.malformedReply(
                    "SpanDAC's \(opName) page has a skipped_not_in_library that is not a count")
            }
            skippedNotInLibrary = skipped
        }

        // Additive, and only on the two lists whose rows can ask for a cover:
        // absent is nil (an older SpanDAC), a value that is not text or is blank
        // is a malformed reply, because a cover requested under a guessed
        // instance would be answered for the wrong process.
        let libraryInstance = readsLibraryInstance ? try Self.libraryInstance(reply, opName: opName, noun: "page") : nil

        // `clamped` is deliberately not read: a page carries the rows it
        // carries, and the walk follows `next_cursor`, never the limit it sent,
        // so a clamped page needs no special case. `stale` and `refreshing`
        // describe the SNAPSHOT this page came from — information about
        // freshness, not a failure, and never a reason to refuse a page. They
        // are the one pair NOT required here: absent means "not stated", they
        // drive no behaviour, and a wrong default cannot produce a wrong
        // library.
        return MusicPage(rows: rows,
                         nextCursor: nextCursor,
                         total: total,
                         generation: generation,
                         stale: reply["stale"] as? Bool ?? false,
                         refreshing: reply["refreshing"] as? Bool ?? false,
                         skippedVideos: skippedVideos,
                         skippedNotInLibrary: skippedNotInLibrary,
                         listRev: Self.listRev(reply["list_rev"]),
                         libraryInstance: libraryInstance)
    }

    /// Shared by the three container reads. Complete or refused — `generation`
    /// and `items` are required, and there is no `total` or `next_cursor` to
    /// read (section 2: container replies carry neither).
    /// `library_instance` of a reply: absent is nil (an older SpanDAC), a value
    /// that is not text or is blank is a malformed reply, because a cover requested
    /// under a guessed instance would be answered for the wrong process.
    private static func libraryInstance(_ reply: [String: Any], opName: String, noun: String) throws -> String? {
        guard let raw = reply["library_instance"] else { return nil }
        guard let text = raw as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SourceAppError.malformedReply(
                "SpanDAC's \(opName) \(noun) has a library_instance that is not readable")
        }
        return text
    }

    private func libraryContainer(op: String, opName: String, id: String,
                                  rows policy: LibraryRowPolicy,
                                  readsLibraryInstance: Bool = false) throws -> MusicList {
        let reply = try send(["op": op, "id": id], over: libraryTransport)

        guard let generation = reply["generation"] as? Int else {
            throw SourceAppError.malformedReply("SpanDAC's \(opName) reply is missing generation")
        }
        guard let items = reply["items"] as? [[String: Any]] else {
            throw SourceAppError.malformedReply("SpanDAC's \(opName) reply is missing items")
        }
        var rows: [MusicRow] = []
        for item in items {
            if let row = try libraryRow(item, opName: opName, policy: policy) { rows.append(row) }
        }
        LibraryAliasSelfCheck.shared.observe(rows)
        // Only an artist's albums can ask for a cover (see `libraryPage`).
        let libraryInstance = readsLibraryInstance ? try Self.libraryInstance(reply, opName: opName, noun: "reply") : nil
        return MusicList(rows: rows, generation: generation,
                         stale: reply["stale"] as? Bool ?? false,
                         refreshing: reply["refreshing"] as? Bool ?? false,
                         listRev: Self.listRev(reply["list_rev"]),
                         libraryInstance: libraryInstance)
    }

    /// Contract 3. **The point of the whole seam:** a row Bridge served is
    /// played back by the id Bridge gave it, so nothing is matched on
    /// `(title, artist, album)` and the 338 rows that join could not resolve
    /// stop being a category. An id the app no longer holds refuses the WHOLE
    /// queue rather than shortening it.
    ///
    /// Addendum U (U-R5/U-R6): decodes `skipped_unavailable` from a
    /// SUCCESSFUL reply — absent (an older Bridge) reads 0, exactly like a
    /// field this build has never required; present but not a non-negative
    /// Int STRICTLY LESS than the number of ids sent is malformed, the same
    /// "unreadable" discipline every other required-on-success field in this
    /// file follows.
    ///
    /// **Booleans are rejected, not silently accepted as 0/1.** `JSONSerialization`
    /// bridges a JSON `true`/`false` to an `NSNumber` that `as? Int` happily
    /// unwraps (Codex's review, f2ac2693) — `CFGetTypeID` is the reliable way
    /// to tell a genuine CFBoolean apart from a CFNumber that merely bridges
    /// to one; `as? Int` alone cannot.
    ///
    /// **The count is bounded by what was sent.** A successful, non-empty
    /// queue keeps at least one song (an all-unavailable request refuses
    /// instead — U-R4), so `skipped_unavailable` equal to or greater than
    /// `libraryIDs.count` is not a count Bridge could honestly have sent.
    ///
    /// `startRequired` defaults to `false` so the one direct call in
    /// `BridgeMusicProviderTests` — a transport-wiring test unconcerned with
    /// Addendum U — keeps compiling; the default still sends the key, it
    /// just sends `false`.
    ///
    /// `start_required` is sent EXPLICITLY on every call, never omitted:
    /// Codex's review (f70150a0) reports Bridge now treats an ABSENT field as
    /// a legacy request and refuses it, so omission-means-false no longer
    /// holds.
    func queue(libraryIDs: [String], startRequired: Bool = false) throws -> Int {
        try queueRetainingToken(libraryIDs: libraryIDs, startRequired: startRequired).skippedUnavailable
    }

    /// The one implementation of the library-id queue request; `queue(libraryIDs:)`
    /// is this without the token.
    func queueRetainingToken(libraryIDs: [String], startRequired: Bool = false) throws
        -> (skippedUnavailable: Int, queueToken: String?) {
        let sent = try queueRetainingToken(libraryIDs: libraryIDs, startRequired: startRequired, skipNotInLibrary: false)
        return (sent.skippedUnavailable, sent.queueToken)
    }

    /// The three-argument form: `skip_not_in_library` alone, never `skip_repeated`.
    func queueRetainingToken(libraryIDs: [String], startRequired: Bool, skipNotInLibrary: Bool) throws
        -> (skippedUnavailable: Int, queueToken: String?, skippedNotInLibrary: Int) {
        let sent = try queueRetainingToken(libraryIDs: libraryIDs, startRequired: startRequired,
                                           skipNotInLibrary: skipNotInLibrary, skipRepeated: false)
        return (sent.skippedUnavailable, sent.queueToken, sent.skippedNotInLibrary)
    }

    /// `skipNotInLibrary` true sends `"skip_not_in_library": true` and reads
    /// `skipped_not_in_library` (absent is 0); `skipRepeated` true sends
    /// `"skip_repeated": true` and reads `skipped_repeated` (absent is 0). Both are
    /// bare opt-ins: false sends no key at all, so every other caller's bytes are
    /// exactly what they were.
    func queueRetainingToken(libraryIDs: [String], startRequired: Bool, skipNotInLibrary: Bool,
                             skipRepeated: Bool) throws
        -> (skippedUnavailable: Int, queueToken: String?, skippedNotInLibrary: Int, skippedRepeated: Int) {
        let body = Self.libraryQueueBody(libraryIDs: libraryIDs, startRequired: startRequired,
                                         skipNotInLibrary: skipNotInLibrary, skipRepeated: skipRepeated)
        let reply = try send(body, over: libraryTransport)
        let unavailable = try Self.skippedUnavailable(in: reply, sent: libraryIDs.count)
        let notInLibrary = try Self.skippedNotInLibrary(in: reply, sent: libraryIDs.count)
        let repeated = try Self.skippedRepeated(in: reply, sent: libraryIDs.count)
        // A successful queue keeps at least one song, so the three counts together
        // are below the ids sent; equal or more is not a reply SpanDAC could have
        // honestly made (and would read as zero or negative tracks).
        guard unavailable + notInLibrary + repeated < libraryIDs.count else {
            throw SourceAppError.malformedReply("SpanDAC's queue reply has skip counts that leave no song")
        }
        return (unavailable, Self.queueToken(reply["queue_token"]), notInLibrary, repeated)
    }

    /// The library-id queue request, exactly as `queueRetainingToken` sends it.
    static func libraryQueueBody(libraryIDs: [String], startRequired: Bool,
                                 skipNotInLibrary: Bool = false, skipRepeated: Bool = false) -> [String: Any] {
        var body: [String: Any] = ["op": "slice.queue", "library_ids": libraryIDs, "start_required": startRequired]
        if skipNotInLibrary { body["skip_not_in_library"] = true }
        if skipRepeated { body["skip_repeated"] = true }
        return body
    }

    /// The size in bytes of that request's line, measured by the same
    /// serialization `send` measures against `maximumRequestBytes`, so a caller
    /// can refuse a queue too large to send before it sends anything. A body
    /// that cannot be serialized at all counts as too large (`Int.max`).
    static func libraryQueueRequestBytes(libraryIDs: [String], startRequired: Bool) -> Int {
        let body = libraryQueueBody(libraryIDs: libraryIDs, startRequired: startRequired)
        return (try? JSONSerialization.data(withJSONObject: body))?.count ?? Int.max
    }

    /// Part 2, P1: `queue(catalogIDs:)`'s exact request, with the skip count
    /// read by the same rule the library queue reads it.
    func queueReportingSkips(catalogIDs: [String]) throws -> Int {
        try queueRetainingToken(catalogIDs: catalogIDs).skippedUnavailable
    }

    /// The one implementation of the catalogue-id queue request;
    /// `queueReportingSkips(catalogIDs:)` is this without the token.
    func queueRetainingToken(catalogIDs: [String]) throws -> (skippedUnavailable: Int, queueToken: String?) {
        let reply = try send(Self.catalogueQueueBody(catalogIDs), over: libraryTransport)
        return (try Self.skippedUnavailable(in: reply, sent: catalogIDs.count),
                Self.queueToken(reply["queue_token"]))
    }

    /// `skipped_unavailable` from a successful queue reply: absent (an older
    /// Bridge) is 0; anything but a non-negative integer smaller than the
    /// number of ids sent is malformed (see `queue(libraryIDs:)`).
    private static func skippedUnavailable(in reply: [String: Any], sent: Int) throws -> Int {
        guard let raw = reply["skipped_unavailable"] else { return 0 }
        guard CFGetTypeID(raw as CFTypeRef) != CFBooleanGetTypeID(),
              let skipped = raw as? Int, skipped >= 0, skipped < sent else {
            throw SourceAppError.malformedReply("SpanDAC's queue reply has a skipped_unavailable that is not a count")
        }
        return skipped
    }

    /// `skipped_not_in_library` from a successful queue reply: absent (an older
    /// SpanDAC, or nothing left out) is 0; anything but a non-negative integer
    /// smaller than the number of ids sent is malformed, by the same rule as
    /// `skipped_unavailable` (a queue that keeps nothing is refused instead).
    private static func skippedNotInLibrary(in reply: [String: Any], sent: Int) throws -> Int {
        guard let raw = reply["skipped_not_in_library"] else { return 0 }
        guard CFGetTypeID(raw as CFTypeRef) != CFBooleanGetTypeID(),
              let skipped = raw as? Int, skipped >= 0, skipped < sent else {
            throw SourceAppError.malformedReply("SpanDAC's queue reply has a skipped_not_in_library that is not a count")
        }
        return skipped
    }

    /// `skipped_repeated` from a successful queue reply, read by the same rule:
    /// absent (an older SpanDAC, or nothing dropped) is 0, and anything but a
    /// non-negative integer smaller than the ids sent is malformed.
    private static func skippedRepeated(in reply: [String: Any], sent: Int) throws -> Int {
        guard let raw = reply["skipped_repeated"] else { return 0 }
        guard CFGetTypeID(raw as CFTypeRef) != CFBooleanGetTypeID(),
              let skipped = raw as? Int, skipped >= 0, skipped < sent else {
            throw SourceAppError.malformedReply("SpanDAC's queue reply has a skipped_repeated that is not a count")
        }
        return skipped
    }

    private static func catalogueQueueBody(_ catalogIDs: [String]) -> [String: Any] {
        ["op": "slice.queue", "ids": catalogIDs]
    }

    func resume() throws   { _ = try send(["op": "slice.play"]) }
    func pause() throws    { _ = try send(["op": "slice.pause"]) }
    func next() throws     { _ = try send(["op": "slice.next"]) }
    func previous() throws { _ = try send(["op": "slice.previous"]) }
    func stop() throws     { _ = try send(["op": "slice.stop"]) }

    func seek(toSeconds seconds: Double) throws {
        _ = try send(["op": "slice.seek", "position": seconds])
    }

    func seek(byOffset seconds: Double) throws {
        _ = try send(["op": "slice.seek", "offset": seconds])
    }

    func setShuffle(_ on: Bool) throws {
        _ = try send(["op": sourceShuffleOp, "on": on])
    }

    func setRepeat(_ mode: RepeatMode) throws {
        _ = try send(["op": sourceRepeatOp, "mode": mode.rawValue])
    }

    /// Hands the selected rows over for the app to resolve and play.
    ///
    /// **It never splits.** A queue is one request: chunking it would silently
    /// change what plays, which is the same class of defect as auto-picking an
    /// ambiguous row. Over budget is a refusal (Anthony, 2026-09-16 16:07).
    func queue(rows: [SourceLibraryRow]) throws {
        let body: [String: Any] = [
            "op": "slice.queue",
            "rows": rows.map { ["title": $0.title, "artist": $0.artist, "album": $0.album] },
        ]
        _ = try send(body, over: libraryTransport)
    }

    /// Hands an ordered list of catalogue songs over for the app to resolve and
    /// play. The ALTERNATIVE to `rows`, never both: the app's decoder takes
    /// exactly one of `ids` or `rows` and fails the whole request otherwise.
    ///
    /// **It never splits**, for the same reason `queue(rows:)` does not, and the
    /// bounds are deliberately not duplicated here: the app owns the 100-song
    /// limit, the repeated-title rule and the unresolvable-id count, and a
    /// second copy of those numbers on this side would drift from the ones
    /// actually enforced.
    func queue(catalogIDs: [String]) throws {
        _ = try send(Self.catalogueQueueBody(catalogIDs), over: libraryTransport)
    }

    /// Play ONE station natively on Bridge.
    ///
    /// Its own op, not a widening of `slice.play`: that op's contract is one
    /// catalogue SONG, and a station is a different item kind - endless, with no
    /// queue, confirmed by a rule of its own because it plays tracks rather than
    /// itself.
    ///
    /// **`name` travels for the refusal, not for playback.** A station Apple's
    /// catalogue does not carry (BBC Radio 1 is the known case) cannot have its
    /// name learned by the app, and that is precisely the station whose refusal
    /// has to name it. Ruling 17: refused, never fallen back.
    func playStation(id: String, named name: String) throws {
        _ = try send(["op": "slice.playStation", "id": id, "name": name])
    }

    // MARK: - Part 2, P1: the surfaces' reads

    /// `BridgeDiscoverFeed`'s request and decoder, now reachable through
    /// `SourceControlling` so a provider can hold ONE control value. The feed
    /// itself calls this, so there is one implementation, not two.
    func recommendations(limit: Int) throws -> [DiscoverRail] {
        try BridgeDiscoverFeed.rails(fromReply: send(["op": "slice.recommendations", "limit": limit]))
    }

    func containerTracks(for item: DiscoverItem) throws -> [DiscoverItem] {
        guard let kind = BridgeDiscoverFeed.containerKind(of: item) else { return [] }
        return try BridgeDiscoverFeed.tracks(fromReply: send(["op": "slice.containerTracks", "id": item.id,
                                                              "kind": kind]))
    }

    /// Deliberately NOT through `send`: the shipped station search decodes
    /// refusals by its own rule (a `warming` or `unknown_op` reads as
    /// `refused(detail)`), and D2 requires the provider path to throw the very
    /// same values. Same bytes, same transport, same decoder.
    func searchStations(term: String, limit: Int) throws -> [Station] {
        try SourceAppStationSearch.decodeSearchReply(
            transport(path, SourceAppStationSearch.requestLine(term: term, limit: limit)))
    }

    /// D5. A missing `stations` on an ok reply, or a station missing `url`,
    /// fails the whole read.
    func liveStations() throws -> [Station] {
        try SourceAppStationSearch.stations(fromWire: send(["op": "slice.liveStations"])["stations"])
    }

    /// D5.
    func personalStations() throws -> [Station] {
        try SourceAppStationSearch.stations(fromWire: send(["op": "slice.personalStations"])["stations"])
    }

    /// D5. `"station": null` is an answer (nil); an absent key is not.
    func station(id: String) throws -> Station? {
        try SourceAppStationSearch.station(fromWire: send(["op": "slice.station", "id": id])["station"])
    }

    /// D5. `records` [{`kind` song|album, `id`, `title`, `subtitle`, `album`?}].
    /// A kind this build does not model is dropped, never guessed at (the
    /// Discover precedent); a row missing a required field fails the read.
    func searchCatalogue(term: String, limit: Int) throws -> [CatalogueRecord] {
        let reply = try send(["op": "slice.search", "term": term, "limit": limit])
        guard let rows = reply["records"] as? [[String: Any]] else { throw SourceAppError.unreadable }
        return try rows.compactMap { row in
            guard let kindName = row["kind"] as? String else { throw SourceAppError.unreadable }
            let kind: CatalogueRecord.Kind
            switch kindName {
            case "song":  kind = .song
            case "album": kind = .album
            default:      return nil
            }
            guard let id = row["id"] as? String,
                  let title = row["title"] as? String,
                  let subtitle = row["subtitle"] as? String else { throw SourceAppError.unreadable }
            return CatalogueRecord(kind: kind, catalogueID: id, title: title, artist: subtitle,
                                   album: try Self.optionalText(row, "album"))
        }
    }

    /// Discover's catalogue search. Without both capabilities the search
    /// request is exactly `searchCatalogue`'s (same keys, same values); with
    /// them it adds `"artists": true`. A status that cannot be read is not an
    /// older SpanDAC: Albums and Songs still search, and the note says the
    /// check failed. An artist record the request did not ask for is dropped.
    func browseCatalogue(term: String, limit: Int) throws -> CatalogueSearchResults {
        let support = artistSearchSupport()
        var body: [String: Any] = ["op": "slice.search", "term": term, "limit": limit]
        if support == .offered { body["artists"] = true }
        let hits = try Self.catalogueHits(fromReply: send(body))
        let served = support == .offered
        let note: String? = switch support {
        case .offered:    nil
        case .notOffered: CatalogueSearchResults.artistsNeedNewerSpanDAC
        case .unknown:    CatalogueSearchResults.artistsCouldNotCheck
        }
        return CatalogueSearchResults(
            artists: served ? hits.filter { $0.kind == .artist } : [],
            albums: hits.filter { $0.kind == .album },
            songs: hits.filter { $0.kind == .song },
            artistsServed: served,
            artistsNote: note)
    }

    /// `records` of `kind: album` (any other kind dropped) and a JSON-boolean
    /// `more`. A missing `more` fails the read: a first page must never be
    /// presented as the whole list.
    func artistAlbums(artistID: String, limit: Int) throws -> ArtistAlbums {
        let reply = try send(["op": catalogueArtistAlbumsOp, "id": artistID, "limit": limit])
        guard let more = Self.bool(reply["more"]) else { throw SourceAppError.unreadable }
        return ArtistAlbums(albums: try Self.catalogueHits(fromReply: reply).filter { $0.kind == .album },
                            more: more)
    }

    private enum ArtistSearchSupport { case offered, notOffered, unknown }

    /// The same `slice.status` read and key path `capabilities()` uses, but
    /// telling "no capabilities key" (an older contract: `.notOffered`) apart
    /// from a status that failed or is malformed (`.unknown`), which
    /// `capabilities()` folds together.
    private func artistSearchSupport() -> ArtistSearchSupport {
        guard let reply = try? send(["op": "slice.status"]),
              let status = reply["status"] as? [String: Any] else { return .unknown }
        guard let raw = status["capabilities"] else { return .notOffered }
        guard let capabilities = raw as? [String] else { return .unknown }
        return capabilities.contains(catalogueSearchArtistCapability)
            && capabilities.contains(catalogueArtistAlbumsOp) ? .offered : .notOffered
    }

    /// `records` [{`kind` artist|album|song, `id`, `title`, `subtitle`, `album`?}].
    /// `subtitle` is required for an album or a song and optional for an
    /// artist; an unknown kind is dropped; a missing required field fails the
    /// whole read.
    private static func catalogueHits(fromReply reply: [String: Any]) throws -> [CatalogueHit] {
        guard let rows = reply["records"] as? [[String: Any]] else { throw SourceAppError.unreadable }
        return try rows.compactMap { row in
            guard let kindName = row["kind"] as? String else { throw SourceAppError.unreadable }
            let kind: CatalogueHit.Kind
            switch kindName {
            case "artist": kind = .artist
            case "album":  kind = .album
            case "song":   kind = .song
            default:       return nil
            }
            guard let id = row["id"] as? String,
                  let title = row["title"] as? String else { throw SourceAppError.unreadable }
            let subtitle = try optionalText(row, "subtitle")
            if kind != .artist, subtitle == nil { throw SourceAppError.unreadable }
            return CatalogueHit(kind: kind, id: id, title: title, subtitle: subtitle,
                                album: try optionalText(row, "album"))
        }
    }

    /// D5.
    func recentTracks(limit: Int) throws -> [HistoryItem] {
        try Self.historyItems(fromReply: send(["op": "slice.recentTracks", "limit": limit]))
    }

    /// The raw `capabilities` of `slice.status`, as `offersCatalogPlaylist`
    /// reads them. A status with no `capabilities` (an older contract) has none.
    func capabilities() throws -> [String] {
        let reply = try send(["op": "slice.status"])
        return (reply["status"] as? [String: Any])?["capabilities"] as? [String] ?? []
    }

    func recentlyAdded() throws -> [DiscoverItem] {
        try BridgeDiscoverSections.recentlyAdded(fromReply: send(["op": BridgeDiscoverSections.recentlyAddedOp]))
    }

    func recentStations(limit: Int) throws -> [DiscoverItem] {
        try BridgeDiscoverSections.recentStations(
            fromReply: send(["op": BridgeDiscoverSections.recentStationsOp, "limit": limit]))
    }

    func charts() throws -> DiscoverSectionCharts {
        try BridgeDiscoverSections.charts(fromReply: send(["op": BridgeDiscoverSections.chartsOp]))
    }

    func genres() throws -> [DiscoverGenre] {
        try BridgeDiscoverSections.genres(fromReply: send(["op": BridgeDiscoverSections.genresOp]))
    }

    func charts(genre: String) throws -> DiscoverSectionCharts {
        try BridgeDiscoverSections.charts(
            fromReply: send(["op": BridgeDiscoverSections.chartsOp, "genre": genre]), genre: genre)
    }

    /// D5.
    func heavyRotation(limit: Int) throws -> [HistoryItem] {
        try Self.historyItems(fromReply: send(["op": "slice.heavyRotation", "limit": limit]))
    }

    /// `items` [{`type`, `id`, `name`, `artist`?, `album`?, `catalog_id`?}], in
    /// Apple's order, nothing filtered, nothing reordered.
    private static func historyItems(fromReply reply: [String: Any]) throws -> [HistoryItem] {
        guard let rows = reply["items"] as? [[String: Any]] else { throw SourceAppError.unreadable }
        return try rows.map { row in
            guard let type = row["type"] as? String,
                  let id = row["id"] as? String,
                  let name = row["name"] as? String else { throw SourceAppError.unreadable }
            return HistoryItem(type: type, id: id, name: name,
                               artist: try optionalText(row, "artist"),
                               album: try optionalText(row, "album"),
                               catalogueID: try optionalText(row, "catalog_id"))
        }
    }

    /// An optional text field: absent or null is nil; present as anything but
    /// text is a contract violation, not a silently missing value.
    private static func optionalText(_ row: [String: Any], _ key: String) throws -> String? {
        switch row[key] {
        case nil, is NSNull:        return nil
        case let text as String:    return text
        default:                    throw SourceAppError.unreadable
        }
    }

    // MARK: - private

    /// Ready only when the app says it is authorised AND speaks a contract this
    /// build knows AND, when it reports its output, a DAC is connected there.
    /// Anything else carries the reason a person reads on Output.
    ///
    /// **Absent and unknown are different.** No `output` key is an older
    /// SpanDAC and is read exactly as before. An explicit `unknown` is a newer
    /// one that has not read its DAC yet: not ready, so the routing transaction
    /// and the CLI refuse it too. SpanDAC is DAC-only, and an unknown output
    /// must never fall through to a speaker.
    func readiness(from status: [String: Any], includingPlayer: Bool = true) -> SourceReadiness {
        if let contract = status["contract"] as? Int, contract != sourceContractVersion {
            return .unavailable(sourceContractMismatchReason(contract))
        }
        // After the contract (a peer that speaks another contract may not mean
        // `licence` by it) and BEFORE authorization: an unlicensed SpanDAC
        // has nothing else worth reporting, so its licence is the first thing to say.
        if let licence = SpanDACLicenceInfo(status: status), !licence.serving {
            return .unavailable(spanDACNotLicensedLine(licence.text))
        }
        switch status["authorization"] as? String {
        case "authorized":     break
        case "not_determined": return .unavailable("SpanDAC has not been granted Apple Music access yet")
        case "denied":         return .unavailable("SpanDAC was denied Apple Music access")
        case "restricted":     return .unavailable("Apple Music access is restricted on this Mac")
        default:               return .unavailable("SpanDAC could not read its Apple Music access")
        }
        let output = Self.outputInfo(from: status)
        switch output?.dac {
        case nil, .connected?:
            // Last, so a reason a person can act on first (no Apple Music
            // access, no DAC) is the one the row says. The Output tab shows
            // this as the row's reason, the same sentence a failed play prints.
            return includingPlayer && Self.playerIsDisconnected(status)
                ? .unavailable(SourceAppError.playerDisconnectedSentence) : .ready
        case .notConnected? where output?.switchable == true:
            // The chosen DAC is plugged in and merely not the sound output
            // (Anthony 2026-10-05 17:23): choosing it makes it the output, so it
            // is as ready as a connected one, player check included. Only an
            // explicit `switchable: true` gets here; absent, false or unreadable
            // is genuinely no DAC, below.
            return includingPlayer && Self.playerIsDisconnected(status)
                ? .unavailable(SourceAppError.playerDisconnectedSentence) : .ready
        case .notConnected?:   return .unavailable("plug in your DAC")
        case .unknown?:        return .unavailable("SpanDAC is still checking for a DAC")
        }
    }

    /// The optional `output` object of `slice.status`: `dac` is `connected`,
    /// `not_connected` or `unknown`; `name` and `max_rate_hz` only beside a
    /// connected DAC, or beside `not_connected` with `switchable: true` (a DAC
    /// plugged in but not the Mac's output). `switchable` is read only as a real
    /// JSON `true`, only beside `not_connected`: anything else is false. No key
    /// (or null) is nil. A key this build cannot read is `unknown`, never
    /// connected.
    static func outputInfo(from status: [String: Any]) -> SourceOutputInfo? {
        guard let raw = status["output"], !(raw is NSNull) else { return nil }
        guard let output = raw as? [String: Any] else {
            return SourceOutputInfo(dac: .unknown, name: nil, maxRateHz: nil)
        }
        switch output["dac"] as? String {
        case "connected":
            return SourceOutputInfo(dac: .connected, name: output["name"] as? String,
                                    maxRateHz: output["max_rate_hz"] as? Int)
        case "not_connected":
            guard bool(output["switchable"]) == true else {
                return SourceOutputInfo(dac: .notConnected, name: nil, maxRateHz: nil)
            }
            return SourceOutputInfo(dac: .notConnected, name: output["name"] as? String,
                                    maxRateHz: output["max_rate_hz"] as? Int, switchable: true)
        default:
            return SourceOutputInfo(dac: .unknown, name: nil, maxRateHz: nil)
        }
    }

    // Internal, not private: `BridgeDiscoverFeed` sends through it rather than
    // carrying a third copy of the frame limit and the refusal decoding.
    func send(_ body: [String: Any]) throws -> [String: Any] {
        try send(body, over: transport)
    }

    /// `onRefusedReply` sees the whole reply of an `ok:false` answer before it is
    /// turned into an error, for the one op whose refusal carries a status.
    func send(_ body: [String: Any],
              over transport: (String, String) throws -> String,
              onRefusedReply: (([String: Any]) -> Void)? = nil) throws -> [String: Any] {
        guard let data = try? JSONSerialization.data(withJSONObject: body),
              let line = String(data: data, encoding: .utf8) else {
            throw SourceAppError.unreadable
        }
        let op = body["op"] as? String ?? "slice"
        guard line.utf8.count <= Self.maximumRequestBytes else {
            throw SourceAppError.refused(
                "\(op) is too large to send (\(line.utf8.count) bytes, limit \(Self.maximumRequestBytes))")
        }

        let raw = try transport(path, line)
        guard let replyData = raw.data(using: .utf8),
              let reply = try? JSONSerialization.jsonObject(with: replyData) as? [String: Any],
              let ok = reply["ok"] as? Bool else {
            throw SourceAppError.unreadable
        }
        guard ok else {
            onRefusedReply?(reply)
            let error = reply["error"] as? [String: Any]
            let detail = error?["detail"] as? String ?? "no detail"
            switch error?["kind"] as? String {
            case "unauthorized":
                throw SourceAppError.notAuthorized
            case "busy":
                // Bridge is overloaded, not refusing the request itself — this
                // is the decoder every paged library read and control op goes
                // through, so it is the one most likely to see "busy" under
                // real load. Decoded on the kind so it never renders as
                // "SpanDAC refused" (Anthony/controller, 2026-09-25).
                throw SourceAppError.busy
            case "warming":
                // The ONE refusal that carries a number, so it cannot survive as
                // a detail string. `retry_after` is the app's own hint; a reply
                // that omits it still means "ask again", so a default stands in
                // rather than turning a transient into a hard failure.
                throw SourceAppError.warming(detail,
                                             retryAfter: (error?["retry_after"] as? Double) ?? 1.0)
            case "stale_generation":
                // Decoded on the KIND. The detail travels for display; nothing
                // decides anything by reading it.
                throw SourceAppError.staleGeneration(detail)
            case "ledger_changed":
                // The finished-plays cursor belongs to a play record that has
                // been replaced. A restart from the beginning, decided on the
                // kind; the detail is for display only.
                throw SourceAppError.ledgerChanged(detail)
            case spanDACLicenceRefusalKind:
                // Decoded on the KIND; the detail is SpanDAC's own sentence.
                throw SourceAppError.unlicensed(detail)
            case "unknown_op":
                // An OLDER Bridge that predates this op (D6, additive contract).
                // Carries the op name, not the prose, so the caller can say
                // which capability is missing rather than "SpanDAC refused".
                throw SourceAppError.unsupported(op)
            case routeOutputRefusedKind:
                // Decoded on the KIND; the detail is SpanDAC's own sentence,
                // shown verbatim. `routeOutputRefused(detail:)` stands a plain
                // sentence in only when SpanDAC sent none.
                throw SourceAppError.routeOutputRefused(detail: error?["detail"] as? String)
            case "player_disconnected":
                // Decoded on the kind, and NOT retried: `mutate` re-sends only
                // a `warming`, so this reaches the person as the one sentence.
                // `error?["detail"]` rather than `detail`, whose "no detail"
                // stands in for a missing one and must not be shown.
                throw SourceAppError.playerDisconnected(detail: error?["detail"] as? String)
            case "unavailable":
                // Addendum U (U-R4): "None of those songs are available to
                // SpanDAC." and "'<title>' isn't available to SpanDAC." —
                // decoded on the kind explicitly (not left to fall into
                // `default` unnoticed) so the mapping is intentional and its
                // own test pins it, even though the outcome is the same as
                // `default`'s: the detail shown verbatim, never reduced to a
                // generic failure.
                throw SourceAppError.refused(detail)
            // `too_large`, `not_in_library` and `library_changed` (D2/D4) are
            // not decoded on their kind: each already carries the sentence a
            // person should read verbatim (section 2), and none of them
            // changes what the client does next the way `warming`,
            // `stale_generation` and `unknown_op` do.
            default:
                throw SourceAppError.refused(detail)
            }
        }
        return reply
    }
}

// MARK: - Finished plays
//
// The same disposable slice debt as the rest of this file, and the same fail
// closed discipline as the library pages: a page that breaks the contract is
// refused whole, never read as fewer plays. A play read wrongly here is a play
// counted twice, or never, in the Music.app library.

extension SourceAppControl: CompletedPlaysReading {

    /// One page of library songs Bridge played to the end, oldest first.
    ///
    /// `ledgerID` nil is sent as an explicit JSON null: "I have no cursor yet".
    /// The bounds on `after` and `limit` are Bridge's to enforce and are not
    /// duplicated here; an out-of-range request comes back as a refusal.
    func completedPlays(ledgerID: String?, after: Int, limit: Int) throws -> CompletedPlaysPage {
        let body: [String: Any] = [
            "op": "slice.completedPlays",
            "ledger_id": ledgerID.map { $0 as Any } ?? NSNull(),
            "after": after,
            "limit": limit,
        ]
        let reply = try send(body)
        return try Self.completedPlaysPage(from: reply, ledgerID: ledgerID, after: after, limit: limit)
    }

    /// Reads and checks one page against what was asked for. Every key is
    /// required, and the page must be exactly the plays after the cursor, in
    /// order, with a consistent cursor and `more`.
    static func completedPlaysPage(from reply: [String: Any], ledgerID requested: String?,
                                   after: Int, limit: Int) throws -> CompletedPlaysPage {
        func bad(_ what: String) -> SourceAppError {
            .malformedReply("SpanDAC's play record page \(what)")
        }

        guard let ledger = reply["ledger_id"] as? String else { throw bad("is missing ledger_id") }
        guard let latest = strictInt(reply["latest_seq"]), latest >= 0 else {
            throw bad("is missing latest_seq")
        }
        guard let nextAfter = strictInt(reply["next_after"]) else { throw bad("is missing next_after") }
        guard let more = strictBool(reply["more"]) else { throw bad("is missing more") }
        guard let items = reply["plays"] as? [[String: Any]] else { throw bad("is missing plays") }

        // A reply for a different record than the cursor names would apply the
        // cursor to plays it does not describe. A replaced record is refused as
        // such; an ok reply for another one is a broken peer.
        if let requested, requested != ledger {
            throw bad("belongs to a different play record than the one asked for")
        }
        guard items.count <= limit else { throw bad("holds more plays than were asked for") }

        var plays: [CompletedPlayRecord] = []
        plays.reserveCapacity(items.count)
        for (index, item) in items.enumerated() {
            let play = try completedPlay(item, bad: bad)
            // Exactly the plays after the cursor: contiguous, no gaps, no
            // repeats, none already consumed.
            guard play.seq == after + 1 + index else {
                throw bad("has play \(play.seq) where \(after + 1 + index) belongs")
            }
            plays.append(play)
        }

        guard nextAfter == (plays.last?.seq ?? after) else {
            throw bad("has a next_after that is not its last play")
        }
        guard nextAfter <= latest else { throw bad("has a next_after past its latest_seq") }
        guard more == (nextAfter < latest) else { throw bad("has a more that disagrees with its cursor") }
        guard !(more && plays.isEmpty) else { throw bad("is empty while saying there is more") }

        return CompletedPlaysPage(ledgerID: ledger, latestSeq: latest, nextAfter: nextAfter,
                                  more: more, plays: plays)
    }

    /// One play record. `alias` must be present as text or an explicit null;
    /// an absent key is not the same claim as "no alias". `library_id` is text
    /// when SpanDAC identified the song, and null, absent or empty when it could
    /// not: all three read as "unidentified" (nil), because the only safe
    /// reading of a missing identity is no identity. Any other type is a broken
    /// peer. `duration_s` and `position_s` are evidence for Bridge's own
    /// decision and are not read.
    private static func completedPlay(_ item: [String: Any],
                                       bad: (String) -> SourceAppError) throws -> CompletedPlayRecord {
        guard let seq = strictInt(item["seq"]), seq >= 1 else { throw bad("has a play with no seq") }
        func text(_ key: String) throws -> String {
            guard let value = item[key] as? String else { throw bad("has play \(seq) with no \(key)") }
            return value
        }
        let alias: String?
        switch item["alias"] {
        case is NSNull:            alias = nil
        case let value as String:  alias = value
        case nil:                  throw bad("has play \(seq) with no alias")
        default:                   throw bad("has play \(seq) with an alias that is neither text nor null")
        }
        let libraryID: String?
        switch item["library_id"] {
        case nil, is NSNull:       libraryID = nil
        case let value as String:  libraryID = value.isEmpty ? nil : value
        default:                   throw bad("has play \(seq) with a library_id that is neither text nor null")
        }
        let stamp = try text("completed_at")
        guard let completedAt = completedAtFormatter.date(from: stamp) else {
            throw bad("has play \(seq) with an unreadable completed_at")
        }
        return CompletedPlayRecord(seq: seq, playID: try text("play_id"), alias: alias,
                                   libraryID: libraryID,
                                   title: try text("title"), artist: try text("artist"),
                                   completedAt: completedAt, end: try text("end"))
    }

    /// ISO-8601 UTC with fractional seconds, as the feed writes it.
    private static let completedAtFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// A JSON integer, never a JSON boolean: `JSONSerialization` bridges both to
    /// `NSNumber`, and `as? Int` alone would read `true` as 1.
    private static func strictInt(_ value: Any?) -> Int? {
        guard let value, CFGetTypeID(value as CFTypeRef) != CFBooleanGetTypeID() else { return nil }
        return value as? Int
    }

    /// A JSON boolean, never a number that happens to be 0 or 1.
    private static func strictBool(_ value: Any?) -> Bool? {
        guard let value, CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() else { return nil }
        return value as? Bool
    }
}

/// The `slice.*` contract this build speaks. Must match the app's
/// `sliceContractVersion`; a mismatch is reported, never worked around.
///
/// 2: `slice.containerTracks` carries `kind`. A contract-1 app ignores it and
/// answers a playlist as a missing album, so that pairing must read as
/// incompatible rather than ready (Codex B1, 2026-09-19).
///
/// 3: paged library reads (`slice.librarySongs`) and a `capabilities` array in
/// status, for "two modes, two libraries" (2026-09-23). A contract-2 app cannot
/// serve a Bridge-mode Library at all, so that pairing must read as incompatible
/// rather than fall back to AppleScript rows — which is the join this version
/// exists to delete.
let sourceContractVersion = 3
