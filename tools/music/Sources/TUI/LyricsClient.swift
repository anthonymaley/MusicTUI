// tools/music/Sources/TUI/LyricsClient.swift
import Foundation
import CryptoKit
#if canImport(Darwin)
import Darwin
#endif

/// Upper bounds for untrusted LRCLIB HTTP / cache payloads and parser fan-out.
let maxLyricsPayloadBytes = 256 * 1024
let maxLyricsLineCount = 2_000
let maxTimestampsPerLine = 32
let maxLRCLIBDurationSeconds = 3_600
let lyricsDurationToleranceSeconds = 2

/// One timestamped lyric line parsed from LRC format (`[mm:ss.xx]`).
struct LyricsLine: Equatable, Codable {
    let timeSeconds: Double
    let text: String
}

/// Shared recording-duration compatibility rule used symmetrically by both the
/// in-memory `LyricsLoader` and the on-disk `LyricsDiskCache`:
/// - Same duration: compatible.
/// - Both durations known (`> 0`): compatible within LRCLIB's ±2s tolerance.
/// - Existing entry has a known duration (`> 0`) and incoming has none (`0`,
///   e.g. a transient `-1728` timing outage): compatible (preserve the already
///   verified recording rather than discarding or refetching).
/// - Existing entry has no duration (`0`) and incoming has a known duration
///   (`> 0`): incompatible (upgrade to an exact duration-matched lookup).
func isLyricsDurationCompatible(existing: Int, incoming: Int) -> Bool {
    if existing == incoming { return true }
    if existing > 0 && incoming > 0 {
        return abs(existing - incoming) <= lyricsDurationToleranceSeconds
    }
    if existing > 0 && incoming == 0 {
        return true
    }
    return false
}

/// Identifies a track for LRCLIB lookup and disk caching.
struct LyricsKey: Equatable, Hashable {
    let track: String
    let artist: String
    let album: String
    let duration: Int // seconds; 0 when unknown (e.g. macOS -1728 or live stream)

    var isValid: Bool {
        !track.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Normalized track identity (ignores minor casing/whitespace).
    var trackIdentity: String {
        let normTrack = track.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normAlbum = album.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(normArtist)\u{1F}\(normTrack)\u{1F}\(normAlbum)"
    }

    /// True when `incoming` is compatible with this existing recording key
    /// under `isLyricsDurationCompatible(existing:incoming:)`.
    func isSameRecording(as incoming: LyricsKey) -> Bool {
        guard trackIdentity == incoming.trackIdentity else { return false }
        return isLyricsDurationCompatible(existing: duration, incoming: incoming.duration)
    }

    /// Filesystem-safe, deterministic SHA-256 hex key (ignores minor casing/whitespace).
    var cacheFilename: String {
        let digest = SHA256.hash(data: Data(trackIdentity.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".json"
    }
}

/// Decoded lyric payload returned by LRCLIB or read from disk cache.
enum LyricsContent: Equatable {
    case synced([LyricsLine])
    case plain([String])
    case instrumental
    case notFound
}

/// Result of one LRCLIB lookup attempt.
enum LyricsFetchResult: Equatable {
    case content(LyricsContent)
    case failed(String)
}

/// Live UI state for the lyrics pane.
enum LyricsLoadState: Equatable {
    case idle
    case loading(LyricsKey)
    case loaded(LyricsKey, LyricsContent)
    case failed(LyricsKey, String)
}

// MARK: - Sanitization & Terminal Display-Cell Width (CJK, Emoji, Combining Marks)

/// Strip terminal escape sequences (CSI/OSC/ESC) and C0/DEL/C1 control characters
/// from untrusted lyric or network error text before rendering to the terminal.
func sanitizeLyricsText(_ s: String) -> String {
    var stripped = s
    if stripped.contains("\u{1B}") {
        if let osc = try? NSRegularExpression(pattern: "\u{1B}\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)") {
            let range = NSRange(stripped.startIndex..., in: stripped)
            stripped = osc.stringByReplacingMatches(in: stripped, range: range, withTemplate: "")
        }
        if let csi = try? NSRegularExpression(pattern: "\u{1B}\\[[0-?]*[ -/]*[@-~]") {
            let range = NSRange(stripped.startIndex..., in: stripped)
            stripped = csi.stringByReplacingMatches(in: stripped, range: range, withTemplate: "")
        }
    }
    var scalars = String.UnicodeScalarView()
    scalars.reserveCapacity(stripped.unicodeScalars.count)
    for scalar in stripped.unicodeScalars {
        let v = scalar.value
        if v == 0x09 {
            scalars.append(" ")
        } else if v < 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F) {
            continue
        } else {
            scalars.append(scalar)
        }
    }
    return String(scalars)
}

/// True when a Unicode scalar occupies 2 terminal cells (East Asian Wide / Fullwidth).
private func isWideEastAsianScalar(_ scalar: UnicodeScalar) -> Bool {
    let v = scalar.value
    switch v {
    case 0x1100...0x115F, // Hangul Jamo init. consonants
         0x2329...0x232A, // Left/Right-pointing angle brackets
         0x2E80...0x303E, // CJK Radicals, Kangxi, Ideographic, CJK Punctuation
         0x3040...0xA4CF, // Hiragana, Katakana, Bopomofo, Hangul Compat, CJK, Yi
         0xA960...0xA97F, // Hangul Jamo Extended-A
         0xAC00...0xD7A3, // Hangul Syllables
         0xF900...0xFAFF, // CJK Compatibility Ideographs
         0xFE10...0xFE19, // Vertical Forms
         0xFE30...0xFE6F, // CJK Compatibility Forms / Small Form Variants
         0xFF01...0xFF60, // Fullwidth ASCII & Punctuation
         0xFFE0...0xFFE6, // Fullwidth Currency/Symbols
         0x1B000...0x1B2FF, // Kana Supplement / Extended / Nushu
         0x1F200...0x1F2FF, // Enclosed Ideographic Supplement
         0x20000...0x2FFFD, // CJK Unified Ideographs Extension B..F
         0x30000...0x3FFFD: // CJK Unified Ideographs Extension G..
        return true
    default:
        return false
    }
}

private func isZeroWidthScalar(_ scalar: UnicodeScalar) -> Bool {
    let v = scalar.value
    if v == 0x200B || v == 0x200C || v == 0x200D || v == 0xFEFF { return true }
    if (0xFE00...0xFE0F).contains(v) || (0xE0100...0xE01EF).contains(v) { return true }
    switch scalar.properties.generalCategory {
    case .nonspacingMark, .enclosingMark, .format, .control:
        return true
    default:
        return false
    }
}

/// Terminal display-cell width (0, 1, or 2) for one Swift extended grapheme cluster.
/// Locale-independent and deterministic across macOS terminals.
func graphemeDisplayWidth(_ ch: Character) -> Int {
    let scalars = Array(ch.unicodeScalars)
    guard !scalars.isEmpty else { return 0 }

    // Regional indicator pair (flags) or emoji presentation / VS16 emoji sequence -> 2 cells.
    if scalars.count >= 2, scalars.allSatisfy({ (0x1F1E6...0x1F1FF).contains($0.value) }) {
        return 2
    }
    if scalars.contains(where: { $0.properties.isEmojiPresentation }) {
        return 2
    }
    if scalars.contains(where: { $0.value == 0xFE0F }) && scalars.contains(where: { $0.properties.isEmoji }) {
        return 2
    }

    // Find first non-zero-width base scalar.
    guard let base = scalars.first(where: { !isZeroWidthScalar($0) }) else {
        return 0
    }
    return isWideEastAsianScalar(base) ? 2 : 1
}

/// Total terminal display-cell width of a plain (non-ANSI) string.
func terminalDisplayWidth(_ s: String) -> Int {
    var total = 0
    for ch in s { total += graphemeDisplayWidth(ch) }
    return total
}

/// Strictly clip a plain (non-ANSI) string so its terminal display-cell width is `<= maxCells`.
/// Appends `"…"` (1 cell) when truncated and `maxCells >= 2`.
func clipToDisplayWidth(_ s: String, maxCells: Int) -> String {
    guard maxCells > 0 else { return "" }
    if terminalDisplayWidth(s) <= maxCells { return s }
    if maxCells == 1 {
        for ch in s {
            let w = graphemeDisplayWidth(ch)
            if w <= 1 && w > 0 { return String(ch) }
            if w > 1 { return "\u{2026}" }
        }
        return ""
    }
    let budget = maxCells - 1 // reserve 1 cell for "…"
    var out = ""
    var used = 0
    for ch in s {
        let w = graphemeDisplayWidth(ch)
        if used + w > budget { break }
        out.append(ch)
        used += w
    }
    return out + "\u{2026}"
}

// MARK: - LRC Parser & Active Line Lookup

/// Parse LRC synchronized lyrics text into sorted `LyricsLine` entries.
///
/// Supports `[mm:ss.xx]`, `[mm:ss.xxx]`, `[mm:ss]`, `[mm:ss:xx]`,
/// multiple timestamps on one line (with optional whitespace between tags),
/// leading UTF-8 BOM, and finite `[offset:±ms]` header shifts (clamped to `>= 0`).
/// Bounded to `maxLyricsLineCount` entries and `maxTimestampsPerLine` tags per line.
func parseLRC(_ raw: String) -> [LyricsLine] {
    var cleanedRaw = raw
    if cleanedRaw.hasPrefix("\u{FEFF}") {
        cleanedRaw.removeFirst()
    }
    let normalized = cleanedRaw
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
    let rawLines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

    // Pass 1: check for optional finite [offset:ms] tag (clamped to ±1 hour).
    var offsetMs: Double = 0
    for line in rawLines.prefix(maxLyricsLineCount * 2) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.lowercased().hasPrefix("[offset:"), trimmed.hasSuffix("]") {
            let inner = trimmed.dropFirst("[offset:".count).dropLast()
            if let parsed = Double(inner.trimmingCharacters(in: .whitespaces)), parsed.isFinite {
                offsetMs = max(-3_600_000, min(3_600_000, parsed))
            }
        }
    }

    // Pass 2: parse timestamped lines (bounded to prevent expansion DoS).
    var indexed: [(time: Double, order: Int, text: String)] = []
    var order = 0
    for rawLine in rawLines {
        if indexed.count >= maxLyricsLineCount { break }
        let trimmedLine = rawLine.trimmingCharacters(in: .whitespaces)
        var cursor = trimmedLine[...]
        var times: [Double] = []
        while times.count < maxTimestampsPerLine {
            // Allow whitespace between adjacent timestamp tags (e.g. "[00:10.00] [01:00.00] Chorus").
            let probe = cursor.drop(while: { $0 == " " || $0 == "\t" })
            guard probe.first == "[" else { break }
            guard let close = probe.firstIndex(of: "]") else { break }
            let token = String(probe[probe.index(after: probe.startIndex)..<close])
            guard let seconds = parseLRCTimestamp(token) else { break }
            times.append(seconds)
            cursor = probe[probe.index(after: close)...]
        }
        guard !times.isEmpty else { continue }
        let text = sanitizeLyricsText(String(cursor)).trimmingCharacters(in: .whitespaces)
        for t in times {
            if indexed.count >= maxLyricsLineCount { break }
            let shifted = t - offsetMs / 1000.0
            guard shifted.isFinite else { continue }
            indexed.append((max(0, shifted), order, text))
            order += 1
        }
    }

    indexed.sort { a, b in
        if a.time != b.time { return a.time < b.time }
        return a.order < b.order
    }
    return indexed.map { LyricsLine(timeSeconds: $0.time, text: $0.text) }
}

/// Parse `"mm:ss"`, `"mm:ss.xx"`, `"mm:ss.xxx"`, or `"mm:ss:xx"` into seconds.
/// Bounds `minutes` to `0...99_999` (checked before arithmetic) so malformed
/// huge timestamps can never trap on integer overflow.
func parseLRCTimestamp(_ token: String) -> Double? {
    let trimmed = token.trimmingCharacters(in: .whitespaces)
    guard let firstColon = trimmed.firstIndex(of: ":") else { return nil }
    let minPart = String(trimmed[..<firstColon])
    let rest = String(trimmed[trimmed.index(after: firstColon)...])
    guard !minPart.isEmpty, minPart.count <= 5, minPart.allSatisfy(\.isNumber),
          let minutes = Int(minPart), minutes >= 0, minutes <= 99_999 else { return nil }

    let secPart: String
    let fracPart: String?
    if let dot = rest.firstIndex(of: ".") {
        secPart = String(rest[..<dot])
        fracPart = String(rest[rest.index(after: dot)...])
    } else if let secondColon = rest.firstIndex(of: ":") {
        secPart = String(rest[..<secondColon])
        fracPart = String(rest[rest.index(after: secondColon)...])
    } else {
        secPart = rest
        fracPart = nil
    }

    guard !secPart.isEmpty, secPart.count <= 2, secPart.allSatisfy(\.isNumber),
          let seconds = Int(secPart), seconds >= 0, seconds < 60 else { return nil }

    var fraction: Double = 0
    if let frac = fracPart {
        guard !frac.isEmpty, frac.count <= 3, frac.allSatisfy(\.isNumber),
              let fracInt = Int(frac) else { return nil }
        let scale: Double = frac.count == 1 ? 10 : (frac.count == 2 ? 100 : 1000)
        fraction = Double(fracInt) / scale
    }
    let result = Double(minutes) * 60.0 + Double(seconds) + fraction
    return (result.isFinite && result >= 0) ? result : nil
}

/// Index of the active lyric line at `positionSeconds`, or `nil` before the first line.
/// Assumes `lines` is sorted by `timeSeconds` ascending.
func activeLyricsLineIndex(lines: [LyricsLine], positionSeconds: Double) -> Int? {
    guard positionSeconds.isFinite, !lines.isEmpty, positionSeconds >= lines[0].timeSeconds else { return nil }
    var lo = 0
    var hi = lines.count - 1
    var best = 0
    while lo <= hi {
        let mid = lo + (hi - lo) / 2
        if lines[mid].timeSeconds <= positionSeconds {
            best = mid
            lo = mid + 1
        } else {
            hi = mid - 1
        }
    }
    return best
}

// MARK: - LRCLIB URL Builder, Rate Limiter & Response Decoder

/// Build the LRCLIB `GET /api/get` URL for a track.
/// Omits empty album names and out-of-range durations (LRCLIB accepts `1...3600` seconds).
func buildLRCLIBURL(for key: LyricsKey) -> URL? {
    guard key.isValid else { return nil }
    var comps = URLComponents()
    comps.scheme = "https"
    comps.host = "lrclib.net"
    comps.path = "/api/get"
    var items: [URLQueryItem] = [
        URLQueryItem(name: "track_name", value: key.track.trimmingCharacters(in: .whitespacesAndNewlines)),
        URLQueryItem(name: "artist_name", value: key.artist.trimmingCharacters(in: .whitespacesAndNewlines)),
    ]
    let trimmedAlbum = key.album.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedAlbum.isEmpty {
        items.append(URLQueryItem(name: "album_name", value: trimmedAlbum))
    }
    if (1...maxLRCLIBDurationSeconds).contains(key.duration) {
        items.append(URLQueryItem(name: "duration", value: String(key.duration)))
    }
    comps.queryItems = items
    return comps.url
}

/// Practical 30-day policy ceiling for rate-limit cooldowns, avoiding unbounded
/// timer intervals or `Int` display overflow while honoring long server Retry-After headers.
private let maxRepresentableCooldownSeconds: TimeInterval = 30 * 24 * 3600

/// Parse an HTTP `Retry-After` header (integer seconds or RFC 7231 HTTP-date).
/// Honors the server interval (minimum 1s, bounded by the 30-day policy ceiling).
func parseRetryAfterHeader(_ value: String?, now: Date = Date()) -> TimeInterval? {
    guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
    if let secs = Double(raw), secs.isFinite, secs > 0 {
        return max(1, min(maxRepresentableCooldownSeconds, secs))
    }
    let fmt = DateFormatter()
    fmt.locale = Locale(identifier: "en_US_POSIX")
    fmt.timeZone = TimeZone(secondsFromGMT: 0)
    for pattern in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
        fmt.dateFormat = pattern
        if let date = fmt.date(from: raw) {
            let delta = date.timeIntervalSince(now)
            if delta > 0 { return max(1, min(maxRepresentableCooldownSeconds, delta)) }
        }
    }
    return nil
}

/// Format a cooldown duration cleanly without risking `Int` overflow.
private func formatCooldownDisplay(_ seconds: TimeInterval) -> String {
    let clamped = max(1, min(maxRepresentableCooldownSeconds, ceil(seconds)))
    if clamped >= 3600 {
        return "\(Int(ceil(clamped / 3600)))h"
    }
    return "\(Int(clamped))s"
}

/// Raw HTTP reply returned by an LRCLIB transport.
struct LRCLIBHTTPResponse: Equatable {
    let data: Data
    let statusCode: Int
    let retryAfterSeconds: TimeInterval?

    init(data: Data, statusCode: Int, retryAfterSeconds: TimeInterval? = nil) {
        self.data = data
        self.statusCode = statusCode
        self.retryAfterSeconds = retryAfterSeconds
    }
}

/// Thread-safe cooldown tracker for HTTP 429 / 503 `Retry-After` responses.
final class LyricsRateLimiter: @unchecked Sendable {
    static let shared = LyricsRateLimiter()

    private let lock = NSLock()
    private let now: () -> Date
    private var blockedUntil: Date? = nil

    init(now: @escaping () -> Date = { Date() }) {
        self.now = now
    }

    func remainingCooldown() -> TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        guard let until = blockedUntil else { return nil }
        let rem = until.timeIntervalSince(now())
        if rem > 0 { return rem }
        blockedUntil = nil
        return nil
    }

    func recordRateLimit(retryAfterSeconds: TimeInterval?) {
        let raw = retryAfterSeconds ?? 30
        let secs: TimeInterval = raw.isFinite && raw > 0
            ? max(1, min(maxRepresentableCooldownSeconds, raw))
            : maxRepresentableCooldownSeconds
        lock.lock()
        let next = now().addingTimeInterval(secs)
        if let cur = blockedUntil {
            blockedUntil = max(cur, next)
        } else {
            blockedUntil = next
        }
        lock.unlock()
    }

    func reset() {
        lock.lock()
        blockedUntil = nil
        lock.unlock()
    }
}

/// Decode an LRCLIB HTTP response into `LyricsFetchResult`.
func parseLRCLIBResponse(data: Data, statusCode: Int) -> LyricsFetchResult {
    if statusCode == 404 { return .content(.notFound) }
    if statusCode == 429 { return .failed("rate limited (HTTP 429)") }
    guard (200...299).contains(statusCode) else {
        return .failed("HTTP \(statusCode)")
    }
    guard data.count <= maxLyricsPayloadBytes else {
        return .failed("response too large")
    }
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return .failed("malformed response")
    }
    // Reject empty/unrecognized JSON objects (e.g. `{}`) as malformed rather
    // than poisoning the 7-day negative cache.
    let hasKnownField = obj["syncedLyrics"] != nil || obj["plainLyrics"] != nil || obj["instrumental"] != nil
    guard hasKnownField else {
        return .failed("malformed response")
    }
    if let synced = obj["syncedLyrics"] as? String {
        let parsed = parseLRC(synced)
        // Require at least one non-empty lyric line so an all-blank timestamp
        // track doesn't mask usable plainLyrics.
        if parsed.contains(where: { !$0.text.isEmpty }) {
            return .content(.synced(parsed))
        }
    }
    if let plain = obj["plainLyrics"] as? String {
        let lines = plain
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .prefix(maxLyricsLineCount)
            .map { sanitizeLyricsText(String($0)).trimmingCharacters(in: .whitespaces) }
        if lines.contains(where: { !$0.isEmpty }) {
            return .content(.plain(lines))
        }
    }
    if let instrumental = obj["instrumental"] as? Bool, instrumental {
        return .content(.instrumental)
    }
    return .content(.notFound)
}

// MARK: - Hardened On-Disk Lyrics Cache (dirfd, O_NOFOLLOW, 0600, atomic renameat)

struct LyricsDiskCache {
    let dir: String
    /// Negative hits (`.notFound` / `.instrumental`) expire after 7 days so newly
    /// contributed LRCLIB lyrics eventually appear without spamming requests.
    let negativeTTL: TimeInterval

    static var defaultDir: String {
        NSHomeDirectory() + "/.config/music/lyrics-cache"
    }

    init(dir: String = LyricsDiskCache.defaultDir, negativeTTL: TimeInterval = 7 * 24 * 3600) {
        self.dir = dir
        self.negativeTTL = negativeTTL
    }

    private struct Stored: Codable {
        let kind: String          // "synced" | "plain" | "instrumental" | "not_found"
        let synced: [LyricsLine]?
        let plain: [String]?
        let cachedAt: Double
        let duration: Int?
    }

    /// Open the final cache directory component with `O_DIRECTORY | O_NOFOLLOW`
    /// and verify via `fstat` that it is a real directory. Intended for the
    /// user's private `~/.config/music/lyrics-cache` directory (protects the
    /// final directory component and all entry operations via `dirFD`, without
    /// walking every ancestor component).
    private func openDirectoryFD() -> Int32 {
        let fd = open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { return -1 }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            Darwin.close(fd)
            return -1
        }
        return fd
    }

    /// True if a cached entry's stored duration is compatible with `requestedDuration`
    /// (shares the exact `isLyricsDurationCompatible` rule with `LyricsLoader`).
    private func isDurationCompatible(stored: Int?, requested: Int) -> Bool {
        isLyricsDurationCompatible(existing: stored ?? 0, incoming: requested)
    }

    private func isNegativeFresh(cachedAt: Double, now: Date) -> Bool {
        guard cachedAt.isFinite else { return false }
        let age = now.timeIntervalSince1970 - cachedAt
        // Reject future-dated entries (>60s clock skew) as well as expired entries.
        return age >= -60 && age < negativeTTL
    }

    func load(for key: LyricsKey, now: Date = Date()) -> LyricsContent? {
        let dirFD = openDirectoryFD()
        guard dirFD >= 0 else { return nil }
        defer { Darwin.close(dirFD) }

        let fd = openat(dirFD, key.cacheFilename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0,
              st.st_size <= maxLyricsPayloadBytes else {
            return nil
        }

        // Bounded read loop (rejects files that grow past maxLyricsPayloadBytes).
        var data = Data()
        data.reserveCapacity(Int(st.st_size))
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = buf.withUnsafeMutableBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return Darwin.read(fd, base, ptr.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            if data.count + n > maxLyricsPayloadBytes { return nil }
            data.append(contentsOf: buf[0..<n])
        }

        guard let stored = try? JSONDecoder().decode(Stored.self, from: data) else {
            return nil
        }
        guard isDurationCompatible(stored: stored.duration, requested: key.duration) else {
            return nil
        }
        switch stored.kind {
        case "synced":
            guard let lines = stored.synced, !lines.isEmpty,
                  lines.count <= maxLyricsLineCount,
                  lines.allSatisfy({ $0.timeSeconds.isFinite && $0.timeSeconds >= 0 }) else { return nil }
            let clean = lines
                .enumerated()
                .sorted { a, b in
                    if a.element.timeSeconds != b.element.timeSeconds {
                        return a.element.timeSeconds < b.element.timeSeconds
                    }
                    return a.offset < b.offset
                }
                .map { LyricsLine(timeSeconds: $0.element.timeSeconds, text: sanitizeLyricsText($0.element.text)) }
            return clean.contains(where: { !$0.text.isEmpty }) ? .synced(clean) : nil
        case "plain":
            guard let lines = stored.plain, !lines.isEmpty,
                  lines.count <= maxLyricsLineCount else { return nil }
            let clean = lines.map { sanitizeLyricsText($0) }
            return clean.contains(where: { !$0.isEmpty }) ? .plain(clean) : nil
        case "instrumental":
            guard isNegativeFresh(cachedAt: stored.cachedAt, now: now) else { return nil }
            return .instrumental
        case "not_found":
            guard isNegativeFresh(cachedAt: stored.cachedAt, now: now) else { return nil }
            return .notFound
        default:
            return nil
        }
    }

    @discardableResult
    func save(_ content: LyricsContent, for key: LyricsKey, now: Date = Date()) -> Bool {
        let stored: Stored
        switch content {
        case .synced(let lines):
            stored = Stored(kind: "synced", synced: Array(lines.prefix(maxLyricsLineCount)),
                            plain: nil, cachedAt: now.timeIntervalSince1970, duration: key.duration)
        case .plain(let lines):
            stored = Stored(kind: "plain", synced: nil, plain: Array(lines.prefix(maxLyricsLineCount)),
                            cachedAt: now.timeIntervalSince1970, duration: key.duration)
        case .instrumental:
            stored = Stored(kind: "instrumental", synced: nil, plain: nil,
                            cachedAt: now.timeIntervalSince1970, duration: key.duration)
        case .notFound:
            stored = Stored(kind: "not_found", synced: nil, plain: nil,
                            cachedAt: now.timeIntervalSince1970, duration: key.duration)
        }
        guard let data = try? JSONEncoder().encode(stored),
              data.count <= maxLyricsPayloadBytes else { return false }

        // Create directory only if it doesn't already exist; never follow a symlinked directory.
        var lstatBuf = stat()
        if lstat(dir, &lstatBuf) == 0 {
            guard (lstatBuf.st_mode & S_IFMT) == S_IFDIR else { return false }
        } else {
            do {
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            } catch {
                return false
            }
        }

        let dirFD = openDirectoryFD()
        guard dirFD >= 0 else { return false }
        defer { Darwin.close(dirFD) }

        let tmpName = ".lyrics-\(UUID().uuidString).tmp"
        let fd = openat(dirFD, tmpName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }

        let wroteAll: Bool = data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var remaining = raw.count
            var offset = 0
            while remaining > 0 {
                let n = Darwin.write(fd, base.advanced(by: offset), remaining)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                offset += n
                remaining -= n
            }
            return true
        }
        let chmodOK = fchmod(fd, 0o600) == 0
        let closeOK = Darwin.close(fd) == 0
        guard wroteAll, chmodOK, closeOK else {
            unlinkat(dirFD, tmpName, 0)
            return false
        }
        guard renameat(dirFD, tmpName, dirFD, key.cacheFilename) == 0 else {
            unlinkat(dirFD, tmpName, 0)
            return false
        }
        return true
    }
}

// MARK: - Cooperative Cancellation & Bounded Live LRCLIB Client

/// Thread-safe cancellation token shared between `LyricsLoader` and active HTTP fetches.
final class LyricsCancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var handler: (() -> Void)? = nil

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func setCancelHandler(_ block: @escaping () -> Void) {
        var runNow = false
        lock.lock()
        if cancelled {
            runNow = true
        } else {
            handler = block
        }
        lock.unlock()
        if runNow { block() }
    }

    func cancel() {
        lock.lock()
        guard !cancelled else { lock.unlock(); return }
        cancelled = true
        let block = handler
        handler = nil
        lock.unlock()
        block?()
    }
}

/// Streaming `URLSessionDataDelegate` that enforces `maxLyricsPayloadBytes`,
/// extracts HTTP `Retry-After` headers, and stores its outcome under a lock.
private final class BoundedHTTPFetchDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private let lock = NSLock()
    private let sem = DispatchSemaphore(value: 0)
    private var buffer = Data()
    private var statusCode: Int = 0
    private var retryAfter: TimeInterval? = nil
    private var finished = false
    private var outcome: Result<LRCLIBHTTPResponse, Error> = .failure(
        NSError(domain: "LRCLIBClient", code: -2, userInfo: [NSLocalizedDescriptionKey: "request timed out"])
    )

    init(maxBytes: Int = maxLyricsPayloadBytes) {
        self.maxBytes = maxBytes
    }

    private func complete(_ result: Result<LRCLIBHTTPResponse, Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        outcome = result
        lock.unlock()
        sem.signal()
    }

    func wait(timeout: DispatchTime) -> Result<LRCLIBHTTPResponse, Error> {
        _ = sem.wait(timeout: timeout)
        lock.lock(); defer { lock.unlock() }
        return outcome
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            complete(.failure(NSError(domain: "LRCLIBClient", code: -3,
                                      userInfo: [NSLocalizedDescriptionKey: "invalid HTTP response"])))
            completionHandler(.cancel)
            return
        }
        if http.expectedContentLength > Int64(maxBytes) {
            complete(.failure(NSError(domain: "LRCLIBClient", code: -4,
                                      userInfo: [NSLocalizedDescriptionKey: "response too large"])))
            completionHandler(.cancel)
            return
        }
        lock.lock()
        statusCode = http.statusCode
        retryAfter = parseRetryAfterHeader(http.value(forHTTPHeaderField: "Retry-After"))
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var overflow = false
        lock.lock()
        if buffer.count + data.count > maxBytes {
            overflow = true
        } else {
            buffer.append(data)
        }
        lock.unlock()
        if overflow {
            complete(.failure(NSError(domain: "LRCLIBClient", code: -4,
                                      userInfo: [NSLocalizedDescriptionKey: "response too large"])))
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            complete(.failure(error))
            return
        }
        lock.lock()
        let resp = LRCLIBHTTPResponse(data: buffer, statusCode: statusCode, retryAfterSeconds: retryAfter)
        lock.unlock()
        complete(.success(resp))
    }
}

struct LRCLIBClient {
    let rateLimiter: LyricsRateLimiter
    let httpGet: (_ url: URL, _ cancel: LyricsCancelToken) -> Result<LRCLIBHTTPResponse, Error>

    init(rateLimiter: LyricsRateLimiter = .shared,
         httpGet: @escaping (_ url: URL, _ cancel: LyricsCancelToken) -> Result<LRCLIBHTTPResponse, Error>) {
        self.rateLimiter = rateLimiter
        self.httpGet = httpGet
    }

    static let live = LRCLIBClient(rateLimiter: .shared, httpGet: { url, cancel in
        if cancel.isCancelled {
            return .failure(NSError(domain: "LRCLIBClient", code: NSURLErrorCancelled,
                                    userInfo: [NSLocalizedDescriptionKey: "cancelled"]))
        }
        do {
            try ExternalCallTripwire.shared.check(.http(method: "GET", path: url.absoluteString))
        } catch {
            return .failure(error)
        }
        guard url.scheme == "https" else {
            return .failure(NSError(domain: "LRCLIBClient", code: -1,
                                    userInfo: [NSLocalizedDescriptionKey: "non-HTTPS URL rejected"]))
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 10
        let delegate = BoundedHTTPFetchDelegate(maxBytes: maxLyricsPayloadBytes)
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("MusicTUI/\(Music.configuration.version) (https://github.com/anthonymaley/musictui)", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let task = session.dataTask(with: req)
        cancel.setCancelHandler { task.cancel() }
        if cancel.isCancelled {
            task.cancel()
            return .failure(NSError(domain: "LRCLIBClient", code: NSURLErrorCancelled,
                                    userInfo: [NSLocalizedDescriptionKey: "cancelled"]))
        }
        task.resume()
        let result = delegate.wait(timeout: .now() + 11)
        if case .failure = result { task.cancel() }
        return result
    })

    func fetch(_ key: LyricsKey, cancel: LyricsCancelToken = LyricsCancelToken()) -> LyricsFetchResult {
        guard !cancel.isCancelled else { return .failed("cancelled") }
        guard let url = buildLRCLIBURL(for: key) else {
            return .content(.notFound)
        }
        if let rem = rateLimiter.remainingCooldown() {
            return .failed("rate limited (retry in \(formatCooldownDisplay(rem)))")
        }
        switch httpGet(url, cancel) {
        case .success(let resp):
            if resp.statusCode == 429 || (resp.statusCode == 503 && resp.retryAfterSeconds != nil) {
                rateLimiter.recordRateLimit(retryAfterSeconds: resp.retryAfterSeconds)
                let wait = formatCooldownDisplay(resp.retryAfterSeconds ?? 30)
                let label = resp.statusCode == 429 ? "rate limited" : "service busy"
                return .failed("\(label) (retry in \(wait))")
            }
            return parseLRCLIBResponse(data: resp.data, statusCode: resp.statusCode)
        case .failure(let error):
            return .failed(error.localizedDescription)
        }
    }
}

// MARK: - Asynchronous, Stale-Proof, Demand-Validated Lyrics Loader

final class LyricsLoader {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "musictui.lyrics", qos: .utility)
    private let cache: LyricsDiskCache?
    private let fetcher: (LyricsKey, LyricsCancelToken) -> LyricsFetchResult

    private var state: LyricsLoadState = .idle
    private var wantedKey: LyricsKey? = nil
    private var requestGeneration: UInt64 = 0
    private var activeCancelToken: LyricsCancelToken? = nil
    private var dirty = false

    init(cache: LyricsDiskCache? = LyricsDiskCache(),
         fetcher: @escaping (LyricsKey, LyricsCancelToken) -> LyricsFetchResult = { LRCLIBClient.live.fetch($0, cancel: $1) }) {
        self.cache = cache
        self.fetcher = fetcher
    }

    /// Convenience initializer for callers/tests that don't need the cancel token.
    convenience init(cache: LyricsDiskCache? = LyricsDiskCache(),
                     fetcher: @escaping (LyricsKey) -> LyricsFetchResult) {
        self.init(cache: cache, fetcher: { key, _ in fetcher(key) })
    }

    var currentState: LyricsLoadState {
        lock.lock(); defer { lock.unlock() }
        return state
    }

    /// Consume the dirty flag (true once after a background fetch completes).
    func consumeChanged() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let was = dirty
        dirty = false
        return was
    }

    /// Clear state and cancel any queued or in-flight work immediately.
    func clear() {
        lock.lock()
        wantedKey = nil
        requestGeneration &+= 1
        let toCancel = activeCancelToken
        activeCancelToken = nil
        if state != .idle {
            state = .idle
            dirty = true
        }
        lock.unlock()
        toCancel?.cancel()
    }

    private func isCurrent(gen: UInt64, key: LyricsKey) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return gen == requestGeneration && wantedKey == key
    }

    /// Ensure lyrics are loaded or loading for `key`. Pass `forceRetry: true`
    /// to re-attempt after a transient failure. Never blocks the caller.
    func request(key: LyricsKey, forceRetry: Bool = false) {
        guard key.isValid else { clear(); return }
        lock.lock()
        if !forceRetry, let existing = wantedKey, existing.isSameRecording(as: key) {
            switch state {
            case .loading, .loaded, .failed:
                lock.unlock()
                return
            case .idle:
                break
            }
        }
        let previousCancel = activeCancelToken
        let token = LyricsCancelToken()
        wantedKey = key
        requestGeneration &+= 1
        let gen = requestGeneration
        activeCancelToken = token
        state = .loading(key)
        dirty = true
        lock.unlock()

        previousCancel?.cancel()

        queue.async { [weak self] in
            guard let self else { return }
            // Demand check #1: before any disk or network work starts.
            guard !token.isCancelled, self.isCurrent(gen: gen, key: key) else { return }

            if !forceRetry, let cached = self.cache?.load(for: key) {
                guard !token.isCancelled, self.isCurrent(gen: gen, key: key) else { return }
                self.finish(gen: gen, key: key, result: .content(cached))
                return
            }

            // Demand check #2: right before launching HTTP after a cache miss.
            guard !token.isCancelled, self.isCurrent(gen: gen, key: key) else { return }

            let result = self.fetcher(key, token)

            // Demand check #3: before writing disk cache or publishing UI state.
            guard !token.isCancelled, self.isCurrent(gen: gen, key: key) else { return }
            if case .content(let content) = result {
                self.cache?.save(content, for: key)
            }
            self.finish(gen: gen, key: key, result: result)
        }
    }

    /// Synchronously wait for queued background fetches to finish (tests only).
    func waitUntilIdle() {
        queue.sync {}
    }

    private func finish(gen: UInt64, key: LyricsKey, result: LyricsFetchResult) {
        lock.lock()
        defer { lock.unlock() }
        guard gen == requestGeneration, wantedKey == key else { return }
        switch result {
        case .content(let content):
            state = .loaded(key, content)
        case .failed(let message):
            state = .failed(key, message)
        }
        activeCancelToken = nil
        dirty = true
    }
}

// MARK: - Lyrics Pane Renderer (Pure, Display-Cell-Safe, O(n) Wrap, -1728-Safe)

/// Word-wrap a single lyric line to `width` terminal display cells (strictly `<= width`).
/// Runs in O(n) linear time over grapheme clusters, handling CJK double-width
/// glyphs, emoji, and combining marks without ever exceeding `width` cells.
func wrapLyricLine(_ text: String, width: Int) -> [String] {
    guard width > 0 else { return [""] }
    let trimmed = sanitizeLyricsText(text).trimmingCharacters(in: .whitespaces)
    if trimmed.isEmpty { return [""] }
    if terminalDisplayWidth(trimmed) <= width { return [trimmed] }

    var out: [String] = []
    var current = ""
    var currentCells = 0

    func appendLongWord(_ word: String) {
        for ch in word {
            let cw = graphemeDisplayWidth(ch)
            if cw > width {
                // Single 2-cell glyph in a 1-cell pane: emit "…" (1 cell) so we never overflow.
                if !current.isEmpty {
                    out.append(current)
                    current = ""
                    currentCells = 0
                }
                out.append("\u{2026}")
                continue
            }
            if currentCells + cw > width {
                if !current.isEmpty { out.append(current) }
                current = String(ch)
                currentCells = cw
            } else {
                current.append(ch)
                currentCells += cw
            }
        }
    }

    for wordSub in trimmed.split(separator: " ") {
        let word = String(wordSub)
        let wordCells = terminalDisplayWidth(word)
        if current.isEmpty {
            if wordCells <= width {
                current = word
                currentCells = wordCells
            } else {
                appendLongWord(word)
            }
        } else if currentCells + 1 + wordCells <= width {
            current += " " + word
            currentCells += 1 + wordCells
        } else {
            out.append(current)
            current = ""
            currentCells = 0
            if wordCells <= width {
                current = word
                currentCells = wordCells
            } else {
                appendLongWord(word)
            }
        }
    }
    if !current.isEmpty { out.append(current) }
    return out.isEmpty ? [""] : out
}

/// One wrapped display row inside the lyrics pane, tagged with its source lyric index.
struct WrappedLyricRow: Equatable {
    let sourceIndex: Int
    let text: String
}

/// Build wrapped display rows for `content` at `width` terminal cells.
func buildLyricsDisplayRows(content: LyricsContent, width: Int) -> [WrappedLyricRow] {
    let w = max(1, width)
    switch content {
    case .synced(let lines):
        var rows: [WrappedLyricRow] = []
        for (idx, line) in lines.enumerated() {
            for wrapped in wrapLyricLine(line.text, width: w) {
                rows.append(WrappedLyricRow(sourceIndex: idx, text: wrapped))
            }
        }
        return rows
    case .plain(let lines):
        var rows: [WrappedLyricRow] = []
        for (idx, line) in lines.enumerated() {
            for wrapped in wrapLyricLine(line, width: w) {
                rows.append(WrappedLyricRow(sourceIndex: idx, text: wrapped))
            }
        }
        return rows
    case .instrumental, .notFound:
        return []
    }
}

/// Render the Now tab's lyrics right pane into `(x, y, width, visibleHeight)`.
///
/// - When `positionSeconds` is `nil` (e.g. macOS `-1728` or Companion missing
///   `positionSeconds`), synced lyrics degrade cleanly to static scrollable text
///   (`Lyrics · Static`).
/// - When `visibleHeight <= 2` (`contentHeight == 0`), `maxScroll` is strictly `0`
///   so arrow keys never scroll invisible content.
/// - Accepts optional `precomputedRows` so callers can memoize wrapped rows across
///   1-second playback position ticks.
func renderLyricsPane(state: LyricsLoadState,
                      positionSeconds: Double?,
                      x: Int, y: Int, width: Int, visibleHeight: Int,
                      manualScroll: Int?,
                      precomputedRows: [WrappedLyricRow]? = nil) -> (ansi: String, maxScroll: Int, effectiveScroll: Int) {
    guard width > 0, visibleHeight > 0 else { return ("", 0, 0) }
    var out = ""
    let contentStartY = y + 2
    let contentHeight = max(0, visibleHeight - 2)

    func renderHeader(_ suffix: String) {
        let full = suffix.isEmpty ? "Lyrics" : "Lyrics \u{00B7} \(suffix)"
        out += ANSICode.moveTo(row: y, col: x)
        out += "\(ANSICode.bold)\(ANSICode.cyan)\(clipToDisplayWidth(full, maxCells: width))\(ANSICode.reset)"
    }

    func renderMessage(_ message: String) {
        guard contentHeight > 0 else { return }
        let wrapped = wrapLyricLine(sanitizeLyricsText(message), width: width)
        for (i, line) in wrapped.prefix(contentHeight).enumerated() {
            out += ANSICode.moveTo(row: contentStartY + i, col: x)
            out += "\(ANSICode.dim)\(clipToDisplayWidth(line, maxCells: width))\(ANSICode.reset)"
        }
    }

    switch state {
    case .idle:
        renderHeader("")
        renderMessage("Nothing playing.")
        return (out, 0, 0)

    case .loading:
        renderHeader("Loading")
        renderMessage("Fetching lyrics from LRCLIB\u{2026}")
        return (out, 0, 0)

    case .failed(_, let reason):
        renderHeader("Offline")
        let safeReason = sanitizeLyricsText(reason)
        renderMessage("Couldn't load lyrics (\(safeReason)). Press r to retry.")
        return (out, 0, 0)

    case .loaded(_, .instrumental):
        renderHeader("Instrumental")
        renderMessage("Instrumental track.")
        return (out, 0, 0)

    case .loaded(_, .notFound):
        renderHeader("Not found")
        renderMessage("No lyrics found on LRCLIB.")
        return (out, 0, 0)

    case .loaded(_, let content):
        let activeSourceIndex: Int?
        let isSyncedLive: Bool

        switch content {
        case .synced(let lines):
            if let pos = positionSeconds {
                activeSourceIndex = activeLyricsLineIndex(lines: lines, positionSeconds: pos)
                isSyncedLive = true
            } else {
                activeSourceIndex = nil
                isSyncedLive = false
            }
        case .plain, .instrumental, .notFound:
            activeSourceIndex = nil
            isSyncedLive = false
        }

        let headerTag: String
        if isSyncedLive {
            headerTag = manualScroll == nil ? "Synced" : "Synced (manual \u{00B7} Enter to follow)"
        } else if case .synced = content {
            headerTag = "Static"
        } else {
            headerTag = "Unsynced"
        }
        renderHeader(headerTag)

        guard contentHeight > 0 else { return (out, 0, 0) }
        let rows = precomputedRows ?? buildLyricsDisplayRows(content: content, width: width)
        guard !rows.isEmpty else { return (out, 0, 0) }
        let maxScroll = max(0, rows.count - contentHeight)

        let scroll: Int
        if let manual = manualScroll {
            scroll = min(max(0, manual), maxScroll)
        } else if let activeIdx = activeSourceIndex,
                  let activeRow = rows.firstIndex(where: { $0.sourceIndex == activeIdx }) {
            let centered = activeRow - (contentHeight / 3)
            scroll = min(max(0, centered), maxScroll)
        } else {
            scroll = 0
        }

        let slice = Array(rows.dropFirst(scroll).prefix(contentHeight))
        for (i, row) in slice.enumerated() {
            let rowY = contentStartY + i
            out += ANSICode.moveTo(row: rowY, col: x)
            let clipped = clipToDisplayWidth(sanitizeLyricsText(row.text), maxCells: width)
            if let activeIdx = activeSourceIndex {
                if row.sourceIndex == activeIdx {
                    out += "\(ANSICode.bold)\(ANSICode.cyan)\(clipped)\(ANSICode.reset)"
                } else if row.sourceIndex < activeIdx {
                    out += "\(ANSICode.dim)\(clipped)\(ANSICode.reset)"
                } else {
                    out += "\(ANSICode.brightWhite)\(clipped)\(ANSICode.reset)"
                }
            } else {
                out += "\(ANSICode.brightWhite)\(clipped)\(ANSICode.reset)"
            }
        }
        return (out, maxScroll, scroll)
    }
}
