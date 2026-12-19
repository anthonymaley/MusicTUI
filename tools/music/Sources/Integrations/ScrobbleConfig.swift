// tools/music/Sources/Integrations/ScrobbleConfig.swift
import Foundation
import CryptoKit
#if canImport(Darwin)
import Darwin
#endif

/// Upper bound on `scrobble.json` size (enforced symmetrically on both read and write).
let maxScrobbleConfigBytes = 64 * 1024

// MARK: - Bounded, Non-Blocking, Symlink-Safe File Helpers & Bounded Cross-Process Lock

enum BoundedFileReadResult: Equatable {
    case missing
    case contents(Data, SafePrivateFile.FileFingerprint)
    case failed(String)
}

enum SafePrivateFile {
    /// Metadata fingerprint for change detection (file identity/size/mode/owner/mtime/ctime
    /// plus parent directory identity/mode/owner — deliberately excluding dir mtime so ordinary
    /// queue writes do not churn config reloads).
    struct FileFingerprint: Equatable {
        let exists: Bool
        let dev: dev_t
        let ino: ino_t
        let size: off_t
        let mode: mode_t
        let uid: uid_t
        let gid: gid_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int
        let parentExists: Bool
        let parentDev: dev_t
        let parentIno: ino_t
        let parentMode: mode_t
        let parentUid: uid_t
        let parentGid: gid_t

        static let missing = FileFingerprint(
            exists: false, dev: 0, ino: 0, size: 0, mode: 0, uid: 0, gid: 0,
            mtimeSec: 0, mtimeNsec: 0, ctimeSec: 0, ctimeNsec: 0,
            parentExists: false, parentDev: 0, parentIno: 0, parentMode: 0, parentUid: 0, parentGid: 0
        )

        static func from(_ st: stat?, parent: stat?) -> FileFingerprint {
            FileFingerprint(
                exists: st != nil,
                dev: st?.st_dev ?? 0,
                ino: st?.st_ino ?? 0,
                size: st?.st_size ?? 0,
                mode: st?.st_mode ?? 0,
                uid: st?.st_uid ?? 0,
                gid: st?.st_gid ?? 0,
                mtimeSec: st?.st_mtimespec.tv_sec ?? 0,
                mtimeNsec: st?.st_mtimespec.tv_nsec ?? 0,
                ctimeSec: st?.st_ctimespec.tv_sec ?? 0,
                ctimeNsec: st?.st_ctimespec.tv_nsec ?? 0,
                parentExists: parent != nil,
                parentDev: parent?.st_dev ?? 0,
                parentIno: parent?.st_ino ?? 0,
                parentMode: parent?.st_mode ?? 0,
                parentUid: parent?.st_uid ?? 0,
                parentGid: parent?.st_gid ?? 0
            )
        }
    }

    /// Open the final parent directory with `O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`
    /// and verify it is a real directory owned by the current user and not world-writable.
    static func openParentDirectory(_ url: URL, createIfMissing: Bool) -> Result<Int32, DurableFileError> {
        let dirPath = url.deletingLastPathComponent().path
        var lst = stat()
        if lstat(dirPath, &lst) != 0 {
            let err = errno
            guard createIfMissing, err == ENOENT else {
                return .failure(DurableFileError(step: "stat directory", code: err))
            }
            do {
                try FileManager.default.createDirectory(atPath: dirPath, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            } catch {
                return .failure(DurableFileError(step: "create directory", code: EIO))
            }
        } else {
            guard (lst.st_mode & S_IFMT) == S_IFDIR else {
                return .failure(DurableFileError(step: "directory not a dir", code: ENOTDIR))
            }
        }

        let dirFD = open(dirPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else {
            return .failure(DurableFileError(step: "open directory", code: errno))
        }
        var st = stat()
        guard fstat(dirFD, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == geteuid(),
              (st.st_mode & 0o022) == 0 else {
            let code = errno == 0 ? EACCES : errno
            Darwin.close(dirFD)
            return .failure(DurableFileError(step: "validate directory", code: code))
        }
        return .success(dirFD)
    }

    /// Read a regular file relative to an already-validated `dirFD` without following
    /// symlinks or blocking on FIFOs, validating ownership (`st_uid == geteuid()`),
    /// optional strict private permissions (`(mode & 0o077) == 0`), and enforcing
    /// `maxBytes` during I/O before full allocation.
    static func readBoundedAt(dirFD: Int32, name: String, maxBytes: Int, requirePrivateMode: Bool = false) -> BoundedFileReadResult {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
            return .failed("invalid filename")
        }
        let fd = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            let code = errno
            return code == ENOENT ? .missing : .failed("open failed (errno \(code))")
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else { return .failed("fstat failed (errno \(errno))") }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return .failed("not a regular file") }
        guard st.st_uid == geteuid() else { return .failed("file not owned by current user") }
        if requirePrivateMode && (st.st_mode & 0o077) != 0 {
            return .failed("insecure file permissions (expected mode 0600)")
        }
        guard st.st_size >= 0, st.st_size <= maxBytes else {
            return .failed("file exceeds \(maxBytes) bytes")
        }

        var data = Data()
        data.reserveCapacity(Int(st.st_size))
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = buf.withUnsafeMutableBytes { ptr -> Int in
                Darwin.read(fd, ptr.baseAddress!, ptr.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return .failed("read failed (errno \(errno))")
            }
            if n == 0 { break }
            if data.count + n > maxBytes {
                return .failed("file exceeds \(maxBytes) bytes")
            }
            data.append(contentsOf: buf[0..<n])
        }
        var parentStat = stat()
        let hasParentStat = fstat(dirFD, &parentStat) == 0
        return .contents(data, FileFingerprint.from(st, parent: hasParentStat ? parentStat : nil))
    }

    static func readBounded(_ url: URL, maxBytes: Int, requirePrivateMode: Bool = false) -> BoundedFileReadResult {
        let dirFD: Int32
        switch openParentDirectory(url, createIfMissing: false) {
        case .success(let fd): dirFD = fd
        case .failure(let err):
            return err.code == ENOENT ? .missing : .failed("\(err.step) (errno \(err.code))")
        }
        defer { Darwin.close(dirFD) }
        return readBoundedAt(dirFD: dirFD, name: url.lastPathComponent, maxBytes: maxBytes,
                             requirePrivateMode: requirePrivateMode)
    }

    /// Atomically replace `name` inside an already-validated `dirFD` (mode `0600`,
    /// `F_FULLFSYNC`, `renameat`, `fsync(dirFD)`), enforcing `maxBytes` symmetrically.
    static func replaceBoundedAt(dirFD: Int32, name: String, with data: Data, maxBytes: Int) throws {
        guard data.count <= maxBytes else {
            throw DurableFileError(step: "payload too large", code: EFBIG)
        }
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
            throw DurableFileError(step: "invalid filename", code: EINVAL)
        }
        let tmpName = ".\(name).\(getpid()).\(UInt32.random(in: 0...UInt32.max)).tmp"
        let fd = openat(dirFD, tmpName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw DurableFileError(step: "create", code: errno) }

        var renamed = false
        defer { if !renamed { unlinkat(dirFD, tmpName, 0) } }

        do {
            defer { Darwin.close(fd) }
            guard fchmod(fd, 0o600) == 0 else { throw DurableFileError(step: "chmod", code: errno) }
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw DurableFileError(step: "write", code: errno)
                    }
                    if n == 0 { throw DurableFileError(step: "write", code: EIO) }
                    offset += n
                }
            }
            guard fcntl(fd, F_FULLFSYNC) != -1 else { throw DurableFileError(step: "fullfsync", code: errno) }
        }

        guard renameat(dirFD, tmpName, dirFD, name) == 0 else {
            throw DurableFileError(step: "rename", code: errno)
        }
        renamed = true
        guard fsync(dirFD) == 0 else {
            throw DurableFileError(step: "sync directory", code: errno)
        }
    }

    static func replaceBounded(_ url: URL, with data: Data, maxBytes: Int) throws {
        let dirFD: Int32
        switch openParentDirectory(url, createIfMissing: true) {
        case .success(let fd): dirFD = fd
        case .failure(let err): throw err
        }
        defer { Darwin.close(dirFD) }
        try replaceBoundedAt(dirFD: dirFD, name: url.lastPathComponent, with: data, maxBytes: maxBytes)
    }

    /// Run `body(dirFD)` under a bounded exclusive advisory `flock` on `lockName` inside
    /// the SAME validated `dirFD`, so directory substitution cannot split lock, read, and write,
    /// and an externally held lock never stalls shutdown past `timeoutSeconds`.
    static func withLockedDirectory<T>(for targetURL: URL,
                                       lockName: String? = nil,
                                       timeoutSeconds: TimeInterval = 0.5,
                                       _ body: (_ dirFD: Int32, _ fileName: String) throws -> T) throws -> T {
        let name = targetURL.lastPathComponent
        let effectiveLock = lockName ?? ".\(name).lock"
        let dirFD: Int32
        switch openParentDirectory(targetURL, createIfMissing: true) {
        case .success(let fd): dirFD = fd
        case .failure(let err): throw err
        }
        defer { Darwin.close(dirFD) }

        let fd = openat(dirFD, effectiveLock, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw DurableFileError(step: "open lock", code: errno) }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == geteuid(),
              (st.st_mode & 0o077) == 0 else {
            throw DurableFileError(step: "validate lock", code: EACCES)
        }

        let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeoutSeconds)
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                break
            }
            let err = errno
            if err == EINTR { continue }
            if err == EWOULDBLOCK || err == EAGAIN {
                if ProcessInfo.processInfo.systemUptime >= deadline {
                    throw DurableFileError(step: "lock timeout", code: EWOULDBLOCK)
                }
                usleep(10_000) // 10ms bounded backoff
                continue
            }
            throw DurableFileError(step: "flock", code: err)
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body(dirFD, name)
    }

    /// Lightweight `lstat` fingerprint for live change detection (includes parent directory
    /// identity, ownership, and permissions without parent mtime so queue writes do not churn it).
    static func fingerprint(_ url: URL) -> FileFingerprint {
        var parentSt = stat()
        let hasParent = lstat(url.deletingLastPathComponent().path, &parentSt) == 0
        var fileSt = stat()
        let hasFile = lstat(url.path, &fileSt) == 0
        return FileFingerprint.from(hasFile ? fileSt : nil, parent: hasParent ? parentSt : nil)
    }
}

// MARK: - Opt-In Scrobble & Discord RPC Configuration

/// Opt-in configuration stored at `~/.config/music/scrobble.json` (`0600`).
///
/// Both integrations are **strictly off by default**: absent, empty, or
/// malformed config always yields zero network requests and zero IPC probes.
struct ScrobbleConfig: Codable, Equatable {
    var lastfmEnabled: Bool
    var lastfmAPIKey: String
    var lastfmAPISecret: String
    var lastfmSessionKey: String
    var lastfmUsername: String
    var discordRPC: Bool
    var discordClientID: String

    static let disabled = ScrobbleConfig(
        lastfmEnabled: false,
        lastfmAPIKey: "",
        lastfmAPISecret: "",
        lastfmSessionKey: "",
        lastfmUsername: "",
        discordRPC: false,
        discordClientID: ""
    )

    enum CodingKeys: String, CodingKey {
        case lastfmEnabled = "lastfm_enabled"
        case lastfmAPIKey = "lastfm_api_key"
        case lastfmAPISecret = "lastfm_api_secret"
        case lastfmSessionKey = "lastfm_session_key"
        case lastfmUsername = "lastfm_username"
        case discordRPC = "discord_rpc"
        case discordClientID = "discord_client_id"
    }

    init(lastfmEnabled: Bool = false,
         lastfmAPIKey: String = "",
         lastfmAPISecret: String = "",
         lastfmSessionKey: String = "",
         lastfmUsername: String = "",
         discordRPC: Bool = false,
         discordClientID: String = "") {
        self.lastfmEnabled = lastfmEnabled
        self.lastfmAPIKey = lastfmAPIKey
        self.lastfmAPISecret = lastfmAPISecret
        self.lastfmSessionKey = lastfmSessionKey
        self.lastfmUsername = lastfmUsername
        self.discordRPC = discordRPC
        self.discordClientID = discordClientID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.lastfmEnabled = try c.decodeIfPresent(Bool.self, forKey: .lastfmEnabled) ?? false
        self.lastfmAPIKey = (try c.decodeIfPresent(String.self, forKey: .lastfmAPIKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.lastfmAPISecret = (try c.decodeIfPresent(String.self, forKey: .lastfmAPISecret) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.lastfmSessionKey = (try c.decodeIfPresent(String.self, forKey: .lastfmSessionKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.lastfmUsername = (try c.decodeIfPresent(String.self, forKey: .lastfmUsername) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.discordRPC = try c.decodeIfPresent(Bool.self, forKey: .discordRPC) ?? false
        self.discordClientID = (try c.decodeIfPresent(String.self, forKey: .discordClientID) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True only when Last.fm is explicitly enabled AND credentials + username pass validation.
    var isLastFMReady: Bool {
        lastfmEnabled
            && Self.isValidLastFMCredential(lastfmAPIKey)
            && Self.isValidLastFMCredential(lastfmAPISecret)
            && Self.isValidLastFMCredential(lastfmSessionKey)
            && Self.isValidLastFMUsername(lastfmUsername)
    }

    /// Stable, non-secret account identifier for isolating offline scrobble queues across accounts.
    var lastfmAccountID: String {
        guard Self.isValidLastFMUsername(lastfmUsername), !lastfmAPIKey.isEmpty else { return "" }
        let basis = "\(lastfmUsername.lowercased())\u{1F}\(lastfmAPIKey)"
        let digest = SHA256.hash(data: Data(basis.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// True only when Discord Rich Presence is explicitly enabled AND has a valid non-zero UInt64 snowflake.
    var isDiscordReady: Bool {
        discordRPC && Self.isValidDiscordClientID(discordClientID)
    }

    /// Non-empty validation warnings when an enabled integration has invalid/incomplete credentials.
    var validationIssues: [String] {
        var issues: [String] = []
        if lastfmEnabled && !isLastFMReady {
            issues.append("lastfm_enabled is true but API key, shared secret, session key, or username is missing or invalid")
        }
        if discordRPC && !isDiscordReady {
            issues.append("discord_rpc is true but discord_client_id is missing or not a valid non-zero 17-20 digit snowflake")
        }
        return issues
    }

    static func isValidLastFMUsername(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return (1...64).contains(trimmed.count)
            && !trimmed.contains(where: { $0.isWhitespace || $0.isNewline })
    }

    /// Last.fm keys/secrets/session keys are ASCII alphanumeric/token strings (no spaces or control chars).
    static func isValidLastFMCredential(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (8...128).contains(trimmed.count) else { return false }
        return trimmed.unicodeScalars.allSatisfy { sc in
            let v = sc.value
            return (v >= 0x30 && v <= 0x39) // 0-9
                || (v >= 0x41 && v <= 0x5A) // A-Z
                || (v >= 0x61 && v <= 0x7A) // a-z
                || v == 0x5F || v == 0x2D   // _ -
        }
    }

    /// Discord application IDs are non-zero unsigned 64-bit numeric snowflakes (17-20 ASCII digits).
    static func isValidDiscordClientID(_ id: String) -> Bool {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (17...20).contains(trimmed.count),
              trimmed.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = UInt64(trimmed),
              value > 0 else {
            return false
        }
        return true
    }
}

/// Outcome of loading `scrobble.json`.
enum ScrobbleConfigLoadResult: Equatable {
    case loaded(ScrobbleConfig)
    case missing
    case malformed(String)

    var effectiveConfig: ScrobbleConfig {
        if case .loaded(let cfg) = self { return cfg }
        return .disabled
    }
}

/// Durable, bounded, symlink-safe `0600` store for `~/.config/music/scrobble.json`.
struct ScrobbleConfigStore {
    let path: String

    static var defaultPath: String {
        NSHomeDirectory() + "/.config/music/scrobble.json"
    }

    static var live: ScrobbleConfigStore {
        ScrobbleConfigStore(path: defaultPath)
    }

    init(path: String = ScrobbleConfigStore.defaultPath) {
        self.path = path
    }

    func fingerprint() -> SafePrivateFile.FileFingerprint {
        SafePrivateFile.fingerprint(URL(fileURLWithPath: path))
    }

    /// Atomically load config alongside the exact `fstat` fingerprint of the bytes read
    /// (prevents startup TOCTOU between load and fingerprint capture, and enforces 0600 privacy).
    func loadWithFingerprint() -> (result: ScrobbleConfigLoadResult, fingerprint: SafePrivateFile.FileFingerprint) {
        let url = URL(fileURLWithPath: path)
        return Self.decode(SafePrivateFile.readBounded(url, maxBytes: maxScrobbleConfigBytes, requirePrivateMode: true),
                           fallbackFingerprint: { SafePrivateFile.fingerprint(url) })
    }

    func loadResult() -> ScrobbleConfigLoadResult {
        loadWithFingerprint().result
    }

    private static func decode(_ read: BoundedFileReadResult,
                               fallbackFingerprint: () -> SafePrivateFile.FileFingerprint) -> (ScrobbleConfigLoadResult, SafePrivateFile.FileFingerprint) {
        switch read {
        case .missing:
            return (.missing, fallbackFingerprint())
        case .failed(let reason):
            return (.malformed(reason), fallbackFingerprint())
        case .contents(let data, let fp):
            guard let _ = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return (.malformed("invalid JSON object"), fp)
            }
            do {
                let cfg = try JSONDecoder().decode(ScrobbleConfig.self, from: data)
                return (.loaded(cfg), fp)
            } catch {
                return (.malformed(error.localizedDescription), fp)
            }
        }
    }

    func save(_ config: ScrobbleConfig) throws {
        let url = URL(fileURLWithPath: path)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config) + Data("\n".utf8)
        try SafePrivateFile.replaceBounded(url, with: data, maxBytes: maxScrobbleConfigBytes)
    }

    /// Serialize read-modify-write config mutations across processes using a single validated `dirFD`.
    func update(timeoutSeconds: TimeInterval = 1.0,
                _ mutate: (ScrobbleConfigLoadResult) throws -> ScrobbleConfig?) throws {
        let url = URL(fileURLWithPath: path)
        try SafePrivateFile.withLockedDirectory(for: url, timeoutSeconds: timeoutSeconds) { dirFD, fileName in
            let (current, _) = Self.decode(
                SafePrivateFile.readBoundedAt(dirFD: dirFD, name: fileName, maxBytes: maxScrobbleConfigBytes,
                                              requirePrivateMode: true),
                fallbackFingerprint: { .missing }
            )
            if let next = try mutate(current) {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(next) + Data("\n".utf8)
                try SafePrivateFile.replaceBoundedAt(dirFD: dirFD, name: fileName, with: data, maxBytes: maxScrobbleConfigBytes)
            }
        }
    }
}
