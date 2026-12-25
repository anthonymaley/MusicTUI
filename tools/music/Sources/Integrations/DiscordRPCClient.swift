// tools/music/Sources/Integrations/DiscordRPCClient.swift
import Foundation
#if canImport(Darwin)
import Darwin
#endif

let maxDiscordIPCPayloadBytes = 64 * 1024

/// Discord Rich Presence IPC opcodes (binary frame header).
enum DiscordIPCOpcode: UInt32, Equatable {
    case handshake = 0
    case frame = 1
    case close = 2
    case ping = 3
    case pong = 4
}

/// One framed Discord IPC packet (`[opcode: LE u32][length: LE u32][utf8 json]`).
struct DiscordIPCPacket: Equatable {
    let opcode: DiscordIPCOpcode
    let payload: Data

    func encode() -> Data? {
        guard payload.count <= maxDiscordIPCPayloadBytes else { return nil }
        var out = Data(capacity: 8 + payload.count)
        var opLE = opcode.rawValue.littleEndian
        var lenLE = UInt32(payload.count).littleEndian
        withUnsafeBytes(of: &opLE) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &lenLE) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    static func decode(from data: Data) -> DiscordIPCPacket? {
        guard data.count >= 8 else { return nil }
        let rawOp = data.withUnsafeBytes { ptr -> UInt32 in
            var v: UInt32 = 0
            memcpy(&v, ptr.baseAddress!, 4)
            return UInt32(littleEndian: v)
        }
        let rawLen = data.withUnsafeBytes { ptr -> UInt32 in
            var v: UInt32 = 0
            memcpy(&v, ptr.baseAddress!.advanced(by: 4), 4)
            return UInt32(littleEndian: v)
        }
        guard let opcode = DiscordIPCOpcode(rawValue: rawOp) else { return nil }
        let length = Int(rawLen)
        guard length >= 0, length <= maxDiscordIPCPayloadBytes, data.count >= 8 + length else { return nil }
        return DiscordIPCPacket(opcode: opcode, payload: data.subdata(in: 8..<(8 + length)))
    }
}

func discordIPCSocketPaths(env: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
    var dirs: [String] = []
    for key in ["XDG_RUNTIME_DIR", "TMPDIR", "TMP", "TEMP"] {
        if let raw = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let clean = raw.hasSuffix("/") && raw.count > 1 ? String(raw.dropLast()) : raw
            if !dirs.contains(clean) { dirs.append(clean) }
        }
    }
    if !dirs.contains("/tmp") { dirs.append("/tmp") }

    var paths: [String] = []
    for dir in dirs {
        for i in 0...9 {
            paths.append("\(dir)/discord-ipc-\(i)")
        }
    }
    return paths
}

private func discordField(_ raw: String) -> String? {
    let clean = sanitizeLyricsText(raw).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty else { return nil }
    let clipped = String(clean.prefix(128))
    return clipped.count == 1 ? clipped + " " : clipped
}

func buildDiscordHandshakePayload(clientID: String) -> Data? {
    guard ScrobbleConfig.isValidDiscordClientID(clientID) else { return nil }
    let obj: [String: Any] = ["v": 1, "client_id": clientID]
    return try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
}

func isDiscordHandshakeReady(_ payload: Data) -> Bool {
    guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
        return false
    }
    return (obj["evt"] as? String) == "READY"
}

enum DiscordCommandReplyCheck: Equatable {
    case matchedSuccess
    case matchedError
    case unrelatedEvent
    case invalidJSON
}

func checkDiscordCommandReply(_ payload: Data, expectedNonce: String) -> DiscordCommandReplyCheck {
    guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
        return .invalidJSON
    }
    guard let nonce = obj["nonce"] as? String, nonce == expectedNonce else {
        return .unrelatedEvent
    }
    if (obj["evt"] as? String) == "ERROR" {
        return .matchedError
    }
    return .matchedSuccess
}

func buildDiscordSetActivityPayload(pid: Int32,
                                    track: String?,
                                    artist: String?,
                                    album: String?,
                                    startTimestamp: Int?,
                                    endTimestamp: Int?,
                                    nonce: String = UUID().uuidString) -> Data? {
    var args: [String: Any] = ["pid": Int(pid)]
    if let rawTrack = track, let details = discordField(rawTrack) {
        var activity: [String: Any] = [
            "type": 2, // Listening
            "details": details,
        ]
        if let rawArtist = artist, let state = discordField("by \(rawArtist)") {
            activity["state"] = state
        }
        if let rawAlbum = album, let largeText = discordField(rawAlbum) {
            activity["assets"] = ["large_text": largeText]
        }
        if let start = startTimestamp, let end = endTimestamp, end > start {
            activity["timestamps"] = ["start": start, "end": end]
        }
        args["activity"] = activity
    }
    let frame: [String: Any] = [
        "cmd": "SET_ACTIVITY",
        "args": args,
        "nonce": nonce,
    ]
    return try? JSONSerialization.data(withJSONObject: frame, options: [.sortedKeys])
}

// MARK: - Transport Abstraction & Hardened Darwin Unix Socket Client

protocol DiscordIPCTransport: AnyObject {
    var isConnected: Bool { get }
    /// Non-blocking liveness probe & idle control-frame service (detects peer close/HUP
    /// and answers idle PINGs during steady playback).
    func checkHealth() -> Bool
    @discardableResult func connect(clientID: String) -> Bool
    @discardableResult func sendCommand(payload: Data, expectedNonce: String) -> Bool
    func disconnect()
}

final class UnixDiscordIPCTransport: DiscordIPCTransport {
    private let socketPathsProvider: () -> [String]
    private let operationTimeoutSeconds: TimeInterval
    private let discoveryTimeoutSeconds: TimeInterval
    private var fd: Int32 = -1

    init(socketPathsProvider: @escaping () -> [String] = { discordIPCSocketPaths() },
         operationTimeoutSeconds: TimeInterval = 1.0,
         discoveryTimeoutSeconds: TimeInterval = 1.5) {
        self.socketPathsProvider = socketPathsProvider
        self.operationTimeoutSeconds = operationTimeoutSeconds
        self.discoveryTimeoutSeconds = discoveryTimeoutSeconds
    }

    deinit {
        disconnect()
    }

    var isConnected: Bool { fd >= 0 }

    private static func monotonicNow() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    /// Non-blocking peer health check via `poll(..., 0)`: detects remote peer EOF/HUP/ERR
    /// and services idle PING / CLOSE frames so a Discord restart mid-track is noticed immediately (I1).
    func checkHealth() -> Bool {
        guard fd >= 0 else { return false }
        var handled = 0
        while handled < 8 {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, 0)
            if rc < 0 {
                if errno == EINTR { continue }
                disconnect()
                return false
            }
            if rc == 0 {
                return true // Idle and healthy.
            }
            if (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
                disconnect()
                return false
            }
            if (pfd.revents & Int16(POLLIN)) != 0 {
                // Peek 1 byte first to distinguish clean EOF from a real frame.
                var byte: UInt8 = 0
                let peeked = Darwin.recv(fd, &byte, 1, MSG_PEEK)
                if peeked <= 0 {
                    if peeked < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
                        return true
                    }
                    disconnect()
                    return false
                }
                let deadline = Self.monotonicNow() + 0.25
                guard let frame = readFrame(fd: fd, deadline: deadline) else {
                    disconnect()
                    return false
                }
                handled += 1
                switch frame.opcode {
                case .close:
                    disconnect()
                    return false
                case .ping:
                    if let pong = DiscordIPCPacket(opcode: .pong, payload: frame.payload).encode() {
                        if !writeAll(fd: fd, data: pong, deadline: deadline) {
                            disconnect()
                            return false
                        }
                    }
                case .frame, .pong, .handshake:
                    continue
                }
            }
        }
        return fd >= 0
    }

    @discardableResult
    func connect(clientID: String) -> Bool {
        disconnect()
        guard let handshakePayload = buildDiscordHandshakePayload(clientID: clientID),
              let handshakeFrame = DiscordIPCPacket(opcode: .handshake, payload: handshakePayload).encode() else {
            return false
        }

        let discoveryDeadline = Self.monotonicNow() + discoveryTimeoutSeconds
        for path in socketPathsProvider() {
            let remaining = discoveryDeadline - Self.monotonicNow()
            if remaining <= 0 { break }
            let opDeadline = min(discoveryDeadline, Self.monotonicNow() + operationTimeoutSeconds)

            guard let sock = openUnixSocket(path: path, deadline: opDeadline) else { continue }
            guard writeAll(fd: sock, data: handshakeFrame, deadline: opDeadline) else {
                Darwin.close(sock)
                continue
            }
            if waitForHandshakeReady(fd: sock, deadline: opDeadline) {
                self.fd = sock
                return true
            }
            Darwin.close(sock)
        }
        return false
    }

    @discardableResult
    func sendCommand(payload: Data, expectedNonce: String) -> Bool {
        guard fd >= 0, let encoded = DiscordIPCPacket(opcode: .frame, payload: payload).encode() else {
            return false
        }
        let deadline = Self.monotonicNow() + operationTimeoutSeconds
        guard writeAll(fd: fd, data: encoded, deadline: deadline) else {
            disconnect()
            return false
        }
        var framesRead = 0
        while framesRead < 16 {
            guard let reply = readFrame(fd: fd, deadline: deadline) else {
                disconnect()
                return false
            }
            framesRead += 1
            switch reply.opcode {
            case .close:
                disconnect()
                return false
            case .ping:
                if let pong = DiscordIPCPacket(opcode: .pong, payload: reply.payload).encode() {
                    if !writeAll(fd: fd, data: pong, deadline: deadline) {
                        disconnect()
                        return false
                    }
                }
            case .pong, .handshake:
                continue
            case .frame:
                switch checkDiscordCommandReply(reply.payload, expectedNonce: expectedNonce) {
                case .matchedSuccess:
                    return true
                case .matchedError:
                    return false
                case .unrelatedEvent:
                    continue
                case .invalidJSON:
                    disconnect()
                    return false
                }
            }
        }
        disconnect()
        return false
    }

    func disconnect() {
        guard fd >= 0 else { return }
        let deadline = Self.monotonicNow() + 0.25
        if let closeBytes = DiscordIPCPacket(opcode: .close, payload: Data("{}".utf8)).encode() {
            _ = writeAll(fd: fd, data: closeBytes, deadline: deadline)
        }
        Darwin.close(fd)
        fd = -1
    }

    private func waitForHandshakeReady(fd sock: Int32, deadline: TimeInterval) -> Bool {
        var framesRead = 0
        while framesRead < 8 {
            guard let reply = readFrame(fd: sock, deadline: deadline) else { return false }
            framesRead += 1
            switch reply.opcode {
            case .frame:
                return isDiscordHandshakeReady(reply.payload)
            case .ping:
                if let pong = DiscordIPCPacket(opcode: .pong, payload: reply.payload).encode() {
                    if !writeAll(fd: sock, data: pong, deadline: deadline) { return false }
                }
            case .close, .handshake, .pong:
                return false
            }
        }
        return false
    }

    private func openUnixSocket(path: String, deadline: TimeInterval) -> Int32? {
        var st = stat()
        guard lstat(path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFSOCK,
              st.st_uid == geteuid() else {
            return nil
        }

        var addr = sockaddr_un()
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8 = Array(path.utf8)
        guard !utf8.isEmpty, utf8.count < maxPathLen else { return nil }

        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }

        var noSigPipe: Int32 = 1
        guard setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size)) == 0,
              fcntl(sock, F_SETFD, FD_CLOEXEC) == 0 else {
            Darwin.close(sock)
            return nil
        }
        let flags = fcntl(sock, F_GETFL, 0)
        guard flags >= 0, fcntl(sock, F_SETFL, flags | O_NONBLOCK) == 0 else {
            Darwin.close(sock)
            return nil
        }

        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, byte) in utf8.enumerated() { buf[i] = byte }
        }
        let addrLen = socklen_t(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + utf8.count + 1)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(sock, sa, addrLen)
            }
        }
        if rc != 0 {
            if errno == EINPROGRESS {
                guard waitPoll(fd: sock, events: Int16(POLLOUT), deadline: deadline) else {
                    Darwin.close(sock)
                    return nil
                }
                var soErr: Int32 = 0
                var soLen = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(sock, SOL_SOCKET, SO_ERROR, &soErr, &soLen) == 0, soErr == 0 else {
                    Darwin.close(sock)
                    return nil
                }
            } else {
                Darwin.close(sock)
                return nil
            }
        }

        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard getpeereid(sock, &peerUID, &peerGID) == 0, peerUID == geteuid() else {
            Darwin.close(sock)
            return nil
        }
        return sock
    }

    private func waitPoll(fd sock: Int32, events: Int16, deadline: TimeInterval) -> Bool {
        while true {
            let remaining = deadline - Self.monotonicNow()
            if remaining <= 0 { return false }
            let ms = Int32(max(1, min(Double(Int32.max), ceil(remaining * 1000.0))))
            var pfd = pollfd(fd: sock, events: events, revents: 0)
            let rc = Darwin.poll(&pfd, 1, ms)
            if rc < 0 {
                if errno == EINTR { continue }
                return false
            }
            if rc == 0 { return false }
            if (pfd.revents & Int16(POLLERR | POLLNVAL)) != 0 { return false }
            return true
        }
    }

    private func writeAll(fd sock: Int32, data: Data, deadline: TimeInterval) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(sock, base.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        guard waitPoll(fd: sock, events: Int16(POLLOUT), deadline: deadline) else { return false }
                        continue
                    }
                    return false
                }
                if n == 0 { return false }
                offset += n
            }
            return true
        }
    }

    private func readExact(fd sock: Int32, count: Int, deadline: TimeInterval) -> Data? {
        guard count >= 0, count <= maxDiscordIPCPayloadBytes + 8 else { return nil }
        if count == 0 { return Data() }
        var buf = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let n = buf.withUnsafeMutableBytes { ptr -> Int in
                Darwin.read(sock, ptr.baseAddress!.advanced(by: offset), count - offset)
            }
            if n < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    guard waitPoll(fd: sock, events: Int16(POLLIN), deadline: deadline) else { return nil }
                    continue
                }
                return nil
            }
            if n == 0 { return nil }
            offset += n
        }
        return Data(buf)
    }

    private func readFrame(fd sock: Int32, deadline: TimeInterval) -> DiscordIPCPacket? {
        guard let header = readExact(fd: sock, count: 8, deadline: deadline) else { return nil }
        let rawOp = header.withUnsafeBytes { ptr -> UInt32 in
            var v: UInt32 = 0; memcpy(&v, ptr.baseAddress!, 4); return UInt32(littleEndian: v)
        }
        let rawLen = header.withUnsafeBytes { ptr -> UInt32 in
            var v: UInt32 = 0; memcpy(&v, ptr.baseAddress!.advanced(by: 4), 4); return UInt32(littleEndian: v)
        }
        guard let op = DiscordIPCOpcode(rawValue: rawOp),
              rawLen <= UInt32(maxDiscordIPCPayloadBytes) else { return nil }
        guard let payload = readExact(fd: sock, count: Int(rawLen), deadline: deadline) else { return nil }
        return DiscordIPCPacket(opcode: op, payload: payload)
    }
}

// MARK: - Stateful Discord Rich Presence Worker (Health-Checked, Safe Replacement & Clear)

final class DiscordRPCWorker {
    private struct PresenceKey: Equatable {
        let track: String
        let artist: String
        let album: String
        let duration: Int
        let hasTimestamps: Bool
    }

    private var config: ScrobbleConfig
    private let transport: DiscordIPCTransport
    private let pid: Int32
    private let now: () -> Date
    private let reconnectBackoffSeconds: TimeInterval
    private let commandErrorBackoffSeconds: TimeInterval

    /// Last presence actually acknowledged by Discord on the CURRENT connection.
    private var acknowledgedPresence: PresenceKey? = nil
    private var acknowledgedStartTimestamp: Int? = nil
    private var lastConnectAttempt: Date? = nil
    private var lastFailedKey: PresenceKey? = nil
    private var lastCommandFailureAt: Date? = nil

    init(config: ScrobbleConfig,
         transport: DiscordIPCTransport = UnixDiscordIPCTransport(),
         pid: Int32 = getpid(),
         reconnectBackoffSeconds: TimeInterval = 30,
         commandErrorBackoffSeconds: TimeInterval = 5,
         now: @escaping () -> Date = { Date() }) {
        self.config = config
        self.transport = transport
        self.pid = pid
        self.reconnectBackoffSeconds = reconnectBackoffSeconds
        self.commandErrorBackoffSeconds = commandErrorBackoffSeconds
        self.now = now
    }

    func updateConfig(_ next: ScrobbleConfig) {
        let disabledOrChanged = !next.isDiscordReady || next.discordClientID != config.discordClientID
        if disabledOrChanged {
            clearPresenceAndDisconnect()
        }
        config = next
        lastConnectAttempt = nil
        lastFailedKey = nil
        lastCommandFailureAt = nil
    }

    func observe(_ outcome: PollOutcome, at time: Date? = nil, isStillValid: (() -> Bool)? = nil) {
        guard config.isDiscordReady else { return }
        guard isStillValid?() ?? true else { return }
        let stamp = time ?? now()
        switch outcome {
        case .unavailable:
            return
        case .stopped, .notPermitted:
            clearPresence()
        case .active(let np):
            guard np.state.lowercased() == "playing" else {
                clearPresence()
                return
            }
            let track = np.track.trimmingCharacters(in: .whitespacesAndNewlines)
            let artist = np.artist.trimmingCharacters(in: .whitespacesAndNewlines)
            let album = np.album.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !track.isEmpty else {
                clearPresence()
                return
            }

            // Verify live socket health BEFORE deduplicating so a real peer disconnect
            // mid-track immediately reconnects and re-sends presence (I1).
            guard ensureConnected(at: stamp) else { return }

            // Revalidate AFTER potentially slow connect()/handshake so live opt-out or
            // shutdown can never publish track metadata after revocation (B1).
            guard isStillValid?() ?? true else { return }

            let startTS: Int?
            let endTS: Int?
            if np.duration > 0, let pos = np.effectivePositionSeconds {
                let clampedPos = max(0, min(Double(np.duration), pos))
                let s = Int(floor(stamp.timeIntervalSince1970 - clampedPos))
                startTS = s
                endTS = s + np.duration
            } else {
                startTS = nil
                endTS = nil
            }

            let key = PresenceKey(track: track, artist: artist, album: album,
                                  duration: np.duration, hasTimestamps: startTS != nil)
            if key == acknowledgedPresence {
                if let prevStart = acknowledgedStartTimestamp, let curStart = startTS {
                    if abs(curStart - prevStart) <= 3 { return }
                } else {
                    return
                }
            }
            // Throttle repeated retries of the exact same rejected command on a live connection (I2).
            if key == lastFailedKey,
               let failedAt = lastCommandFailureAt,
               stamp.timeIntervalSince(failedAt) < commandErrorBackoffSeconds {
                return
            }

            let nonce = UUID().uuidString
            guard let payload = buildDiscordSetActivityPayload(
                pid: pid,
                track: track,
                artist: artist.isEmpty ? nil : artist,
                album: album.isEmpty ? nil : album,
                startTimestamp: startTS,
                endTimestamp: endTS,
                nonce: nonce
            ) else { return }

            // Final check right before transmitting SET_ACTIVITY (B1).
            guard isStillValid?() ?? true else { return }

            if transport.sendCommand(payload: payload, expectedNonce: nonce) {
                acknowledgedPresence = key
                acknowledgedStartTimestamp = startTS
                lastFailedKey = nil
                lastCommandFailureAt = nil
            } else if !transport.isConnected {
                acknowledgedPresence = nil
                acknowledgedStartTimestamp = nil
                lastFailedKey = nil
                lastCommandFailureAt = nil
                lastConnectAttempt = stamp
            } else {
                // Connected ERROR reply while replacing an existing presence: KEEP
                // `acknowledgedPresence` intact so pause/stop still sends `clearPresence()` (I2)!
                lastFailedKey = key
                lastCommandFailureAt = stamp
            }
        }
    }

    func clearPresence() {
        guard acknowledgedPresence != nil else { return }
        guard transport.checkHealth() else {
            acknowledgedPresence = nil
            acknowledgedStartTimestamp = nil
            return
        }
        let nonce = UUID().uuidString
        guard let payload = buildDiscordSetActivityPayload(
            pid: pid, track: nil, artist: nil, album: nil,
            startTimestamp: nil, endTimestamp: nil, nonce: nonce
        ) else { return }
        if transport.sendCommand(payload: payload, expectedNonce: nonce) {
            acknowledgedPresence = nil
            acknowledgedStartTimestamp = nil
            lastFailedKey = nil
            lastCommandFailureAt = nil
        } else {
            transport.disconnect()
            acknowledgedPresence = nil
            acknowledgedStartTimestamp = nil
            lastFailedKey = nil
            lastCommandFailureAt = nil
        }
    }

    func clearPresenceAndDisconnect() {
        clearPresence()
        transport.disconnect()
        acknowledgedPresence = nil
        acknowledgedStartTimestamp = nil
        lastFailedKey = nil
        lastCommandFailureAt = nil
    }

    func stop() {
        clearPresenceAndDisconnect()
    }

    private func ensureConnected(at time: Date) -> Bool {
        if transport.isConnected && transport.checkHealth() {
            return true
        }
        // Peer disconnected or closed: invalidate stale acknowledgement immediately.
        acknowledgedPresence = nil
        acknowledgedStartTimestamp = nil
        lastFailedKey = nil
        lastCommandFailureAt = nil
        if let last = lastConnectAttempt, time.timeIntervalSince(last) < reconnectBackoffSeconds {
            return false
        }
        lastConnectAttempt = time
        return transport.connect(clientID: config.discordClientID)
    }
}
