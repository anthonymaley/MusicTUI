// tools/music/Sources/Integrations/LastFMScrobbler.swift
import Foundation
import CryptoKit
#if canImport(Darwin)
import Darwin
#endif

let maxLastFMResponseBytes = 64 * 1024
let maxScrobbleQueueBytes = 512 * 1024
let maxSingleScrobbleEntryBytes = 32 * 1024
let maxQueuedScrobbles = 500
let lastFMMaxBatchSize = 50
/// Last.fm rejects scrobbles older than 14 days.
let lastFMMaxScrobbleAgeSeconds: TimeInterval = 14 * 24 * 3600
/// Last.fm scrobbling rule: track must be strictly LONGER than 30 seconds (`duration > 30`).
let lastFMMinimumExclusiveDurationSeconds = 30
/// Maximum per-tick elapsed time credited to a playing track (prevents laptop sleep/wake
/// from crediting fake play time to a suspended track).
let scrobbleMaxTickDeltaSeconds: TimeInterval = 10.0

// MARK: - Track & Pending Scrobble Models

struct ScrobbleTrack: Equatable, Codable {
    let track: String
    let artist: String
    let album: String
    let duration: Int // seconds; 0 when unknown

    var isValid: Bool {
        !track.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var normalizedKey: String {
        let a = artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let t = track.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let al = album.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(a)\u{1F}\(t)\u{1F}\(al)"
    }

    func isSameRecording(as other: ScrobbleTrack) -> Bool {
        guard normalizedKey == other.normalizedKey else { return false }
        if duration == other.duration { return true }
        if duration > 0 && other.duration > 0 {
            return abs(duration - other.duration) <= 2
        }
        return true
    }
}

struct PendingScrobble: Equatable, Codable {
    let track: String
    let artist: String
    let album: String
    let duration: Int
    /// Unix timestamp (integer seconds) when playback of this track started.
    let startedAt: Int
    /// Account identifier (`ScrobbleConfig.lastfmAccountID`) so offline history
    /// is never automatically submitted to a different Last.fm account.
    var accountID: String?

    init(track: String, artist: String, album: String, duration: Int, startedAt: Int, accountID: String? = nil) {
        self.track = track
        self.artist = artist
        self.album = album
        self.duration = duration
        self.startedAt = startedAt
        self.accountID = accountID
    }

    var normalizedKey: String {
        let a = artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let t = track.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(a)\u{1F}\(t)"
    }

    /// True if `other` represents the same scrobble for the same account within ±5 seconds.
    func isDuplicate(of other: PendingScrobble) -> Bool {
        accountID == other.accountID
            && normalizedKey == other.normalizedKey
            && abs(startedAt - other.startedAt) <= 5
    }
}

/// Pure Last.fm scrobble threshold in seconds: `min(duration / 2, 240)`, or `nil`
/// when track duration is `<= 30` seconds (Last.fm requires strictly longer than 30s).
func lastFMScrobbleThresholdSeconds(duration: Int) -> Double? {
    guard duration > lastFMMinimumExclusiveDurationSeconds else { return nil }
    return min(Double(duration) / 2.0, 240.0)
}

// MARK: - Pure Playback Scrobble Eligibility Tracker

enum ScrobbleEvent: Equatable {
    case updateNowPlaying(ScrobbleTrack)
    case scrobble(PendingScrobble)
}

/// Deterministic state machine tracking genuine accumulated playing time from
/// real poll observations and emitting Last.fm Now Playing & Scrobble events.
final class ScrobbleTracker {
    private struct ActivePlay {
        var track: ScrobbleTrack
        let startedAt: Date
        var accumulatedPlaySeconds: TimeInterval
        var lastTickAt: Date
        var wasPlaying: Bool
        var lastKnownPosition: Int?
        var scrobbledThisPlay: Bool
    }

    private var active: ActivePlay? = nil
    private let accountID: String

    init(accountID: String = "") {
        self.accountID = accountID
    }

    func reset() {
        active = nil
    }

    /// Finalize any active play at shutdown (crediting the final bounded playing slice).
    func finalize(at now: Date) -> PendingScrobble? {
        guard var cur = active else { return nil }
        creditElapsed(&cur, at: now)
        let pending = eligiblePendingScrobble(for: cur)
        active = nil
        return pending
    }

    /// Feed one real poll outcome captured at ingestion time `now`.
    func observe(_ outcome: PollOutcome, now: Date) -> [ScrobbleEvent] {
        switch outcome {
        case .unavailable, .notPermitted:
            if var cur = active {
                cur.wasPlaying = false
                cur.lastTickAt = now
                active = cur
            }
            return []

        case .stopped:
            var events: [ScrobbleEvent] = []
            if var cur = active {
                creditElapsed(&cur, at: now)
                if let pending = eligiblePendingScrobble(for: cur) {
                    events.append(.scrobble(pending))
                }
            }
            active = nil
            return events

        case .active(let np):
            let cleanTrack = np.track.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanArtist = np.artist.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanAlbum = np.album.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanTrack.isEmpty, !cleanArtist.isEmpty else {
                active = nil
                return []
            }
            let currentTrack = ScrobbleTrack(track: cleanTrack, artist: cleanArtist,
                                             album: cleanAlbum, duration: max(0, np.duration))
            let isPlaying = np.state.lowercased() == "playing"
            let knownPos = np.effectivePositionSeconds.map { Int($0) }

            var events: [ScrobbleEvent] = []

            if var cur = active {
                let sameRecording = cur.track.isSameRecording(as: currentTrack)
                let sameTrackWrapped: Bool = {
                    guard sameRecording, isPlaying,
                          let prevPos = cur.lastKnownPosition,
                          let newPos = knownPos,
                          cur.track.duration > lastFMMinimumExclusiveDurationSeconds else {
                        return false
                    }
                    let nearEnd = prevPos >= max(20, cur.track.duration - 15)
                    return nearEnd && newPos <= 10
                }()

                if !sameRecording || sameTrackWrapped {
                    creditElapsed(&cur, at: now)
                    if let pending = eligiblePendingScrobble(for: cur) {
                        events.append(.scrobble(pending))
                    }
                    active = nil
                } else {
                    if isPlaying {
                        creditElapsed(&cur, at: now)
                    }
                    cur.lastTickAt = now
                    cur.wasPlaying = isPlaying
                    if let knownPos { cur.lastKnownPosition = knownPos }
                    if cur.track.duration == 0 && currentTrack.duration > 0 {
                        cur.track = currentTrack
                    }
                    if let pending = eligiblePendingScrobble(for: cur) {
                        cur.scrobbledThisPlay = true
                        events.append(.scrobble(pending))
                    }
                    active = cur
                    return events
                }
            }

            if isPlaying {
                active = ActivePlay(
                    track: currentTrack,
                    startedAt: now,
                    accumulatedPlaySeconds: 0,
                    lastTickAt: now,
                    wasPlaying: true,
                    lastKnownPosition: knownPos,
                    scrobbledThisPlay: false
                )
                events.append(.updateNowPlaying(currentTrack))
            }
            return events
        }
    }

    private func creditElapsed(_ play: inout ActivePlay, at now: Date) {
        guard play.wasPlaying else { return }
        let rawDelta = now.timeIntervalSince(play.lastTickAt)
        if rawDelta > 0 {
            play.accumulatedPlaySeconds += min(rawDelta, scrobbleMaxTickDeltaSeconds)
        }
    }

    private func eligiblePendingScrobble(for play: ActivePlay) -> PendingScrobble? {
        guard !play.scrobbledThisPlay else { return nil }
        guard let threshold = lastFMScrobbleThresholdSeconds(duration: play.track.duration) else { return nil }
        guard play.accumulatedPlaySeconds >= threshold else { return nil }
        return PendingScrobble(
            track: play.track.track,
            artist: play.track.artist,
            album: play.track.album,
            duration: play.track.duration,
            startedAt: max(0, Int(play.startedAt.timeIntervalSince1970)),
            accountID: accountID.isEmpty ? nil : accountID
        )
    }
}

// MARK: - Hardened, Locked, Account-Aware Durable Offline Queue

enum ScrobbleQueueLoadResult: Equatable {
    case loaded([PendingScrobble])
    case missing
    case corrupt(String)

    var items: [PendingScrobble] {
        if case .loaded(let list) = self { return list }
        return []
    }
}

struct ScrobbleQueueStore {
    let path: String

    static var defaultPath: String {
        NSHomeDirectory() + "/.config/music/scrobble-queue.json"
    }

    static var live: ScrobbleQueueStore {
        ScrobbleQueueStore(path: defaultPath)
    }

    init(path: String = ScrobbleQueueStore.defaultPath) {
        self.path = path
    }

    private static func decode(_ read: BoundedFileReadResult, now: Date) -> ScrobbleQueueLoadResult {
        switch read {
        case .missing:
            return .missing
        case .failed(let reason):
            return .corrupt(reason)
        case .contents(let data, _):
            guard let decoded = try? JSONDecoder().decode([PendingScrobble].self, from: data) else {
                return .corrupt("malformed queue JSON")
            }
            let cutoff = Int(now.timeIntervalSince1970 - lastFMMaxScrobbleAgeSeconds)
            let filtered = decoded.filter {
                $0.startedAt >= cutoff && $0.duration > lastFMMinimumExclusiveDurationSeconds
            }
            return .loaded(filtered)
        }
    }

    /// True if a single scrobble entry is individually representable within the queue byte cap
    /// (prevents a single pathological oversized item from evicting valid history during `save`).
    static func isRepresentableEntry(_ item: PendingScrobble) -> Bool {
        guard item.duration > lastFMMinimumExclusiveDurationSeconds else { return false }
        guard let encoded = try? JSONEncoder().encode([item]) else { return false }
        return encoded.count <= maxSingleScrobbleEntryBytes && encoded.count <= maxScrobbleQueueBytes
    }

    func loadResult(now: Date = Date()) -> ScrobbleQueueLoadResult {
        let url = URL(fileURLWithPath: path)
        return Self.decode(SafePrivateFile.readBounded(url, maxBytes: maxScrobbleQueueBytes, requirePrivateMode: true), now: now)
    }

    func load(now: Date = Date()) -> [PendingScrobble] {
        loadResult(now: now).items
    }

    private static func encodeBounded(_ items: [PendingScrobble], now: Date) -> (data: Data, kept: [PendingScrobble])? {
        let cutoff = Int(now.timeIntervalSince1970 - lastFMMaxScrobbleAgeSeconds)
        var bounded = Array(
            items
                .filter { $0.startedAt >= cutoff && isRepresentableEntry($0) }
                .suffix(maxQueuedScrobbles)
        )
        let encoder = JSONEncoder()
        while true {
            guard let data = try? encoder.encode(bounded) else { return nil }
            if data.count <= maxScrobbleQueueBytes {
                return (data, bounded)
            }
            guard !bounded.isEmpty else { return nil }
            let dropCount = max(1, bounded.count / 10)
            bounded.removeFirst(min(dropCount, bounded.count))
        }
    }

    @discardableResult
    func save(_ items: [PendingScrobble], now: Date = Date(), timeoutSeconds: TimeInterval = 0.5) -> Bool {
        let url = URL(fileURLWithPath: path)
        guard let encoded = Self.encodeBounded(items, now: now) else { return false }
        do {
            try SafePrivateFile.withLockedDirectory(for: url, timeoutSeconds: timeoutSeconds) { dirFD, fileName in
                try SafePrivateFile.replaceBoundedAt(dirFD: dirFD, name: fileName,
                                                     with: encoded.data, maxBytes: maxScrobbleQueueBytes)
            }
            return true
        } catch {
            return false
        }
    }

    /// Serialize read-modify-write under a single validated `dirFD` + bounded exclusive `flock`.
    /// Rejects individually unrepresentable entries BEFORE touching existing history and refuses
    /// to overwrite `.corrupt` queue files.
    @discardableResult
    func enqueue(_ itemsToAdd: [PendingScrobble], now: Date = Date(), timeoutSeconds: TimeInterval = 0.5) -> Bool {
        guard !itemsToAdd.isEmpty else { return true }
        // Reject individually oversized entries before mutating or evicting valid history (I3).
        let representable = itemsToAdd.filter { Self.isRepresentableEntry($0) }
        guard representable.count == itemsToAdd.count else { return false }

        let url = URL(fileURLWithPath: path)
        do {
            return try SafePrivateFile.withLockedDirectory(for: url, timeoutSeconds: timeoutSeconds) { dirFD, fileName in
                let loaded = Self.decode(SafePrivateFile.readBoundedAt(dirFD: dirFD, name: fileName,
                                                                       maxBytes: maxScrobbleQueueBytes,
                                                                       requirePrivateMode: true), now: now)
                var existing: [PendingScrobble]
                switch loaded {
                case .missing:
                    existing = []
                case .loaded(let list):
                    existing = list
                case .corrupt:
                    return false
                }
                for item in representable {
                    if !existing.contains(where: { $0.isDuplicate(of: item) }) {
                        existing.append(item)
                    }
                }
                guard let encoded = Self.encodeBounded(existing, now: now), !encoded.kept.isEmpty else { return false }
                // Confirm the newest newly admitted item survived bounded encoding (I3).
                if let newest = representable.last,
                   !encoded.kept.contains(where: { $0.isDuplicate(of: newest) }) {
                    return false
                }
                try SafePrivateFile.replaceBoundedAt(dirFD: dirFD, name: fileName,
                                                     with: encoded.data, maxBytes: maxScrobbleQueueBytes)
                return true
            }
        } catch {
            return false
        }
    }

    @discardableResult
    func enqueue(_ item: PendingScrobble, now: Date = Date(), timeoutSeconds: TimeInterval = 0.5) -> Bool {
        enqueue([item], now: now, timeoutSeconds: timeoutSeconds)
    }

    /// Run a locked queue transaction using one validated `dirFD` across read and write.
    func withLockedQueue<T>(now: Date = Date(), timeoutSeconds: TimeInterval = 0.5,
                            _ body: (inout [PendingScrobble]) -> (result: T, save: Bool)) -> T? {
        let url = URL(fileURLWithPath: path)
        return try? SafePrivateFile.withLockedDirectory(for: url, timeoutSeconds: timeoutSeconds) { dirFD, fileName in
            let loaded = Self.decode(SafePrivateFile.readBoundedAt(dirFD: dirFD, name: fileName,
                                                                   maxBytes: maxScrobbleQueueBytes,
                                                                   requirePrivateMode: true), now: now)
            var list: [PendingScrobble]
            switch loaded {
            case .missing:
                list = []
            case .loaded(let existing):
                list = existing
            case .corrupt:
                return nil
            }
            let outcome = body(&list)
            if outcome.save {
                guard let encoded = Self.encodeBounded(list, now: now) else { return nil }
                try SafePrivateFile.replaceBoundedAt(dirFD: dirFD, name: fileName,
                                                     with: encoded.data, maxBytes: maxScrobbleQueueBytes)
            }
            return outcome.result
        }
    }

    /// Acquire non-blocking exclusive delivery ownership across processes (`.deliver.lock`),
    /// separate from the short-lived enqueue lock, so two TUI processes can never concurrently
    /// submit the same persisted batch while still allowing concurrent enqueueing!
    func tryWithDeliveryOwnership(_ body: () -> Void) -> Bool {
        let url = URL(fileURLWithPath: path)
        let lockName = ".\(url.lastPathComponent).deliver.lock"
        do {
            try SafePrivateFile.withLockedDirectory(for: url, lockName: lockName, timeoutSeconds: 0) { _, _ in
                body()
            }
            return true
        } catch {
            return false
        }
    }
}

// MARK: - Last.fm API 2.0 Signing, Form Encoding & Strict Response Parsers

func lastFMSignature(params: [String: String], apiSecret: String) -> String {
    let sortedKeys = params.keys
        .filter { $0 != "format" && $0 != "callback" }
        .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    var base = ""
    for k in sortedKeys {
        base += k
        base += params[k] ?? ""
    }
    base += apiSecret
    let digest = Insecure.MD5.hash(data: Data(base.utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
}

func formURLEncodeComponent(_ s: String) -> String {
    let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
}

func formURLEncodeBody(_ params: [String: String]) -> Data {
    let body = params.keys.sorted().map { k in
        "\(formURLEncodeComponent(k))=\(formURLEncodeComponent(params[k] ?? ""))"
    }.joined(separator: "&")
    return Data(body.utf8)
}

struct LastFMHTTPResponse: Equatable {
    let data: Data
    let statusCode: Int
    let retryAfterSeconds: TimeInterval?

    init(data: Data, statusCode: Int, retryAfterSeconds: TimeInterval? = nil) {
        self.data = data
        self.statusCode = statusCode
        self.retryAfterSeconds = retryAfterSeconds
    }
}

enum LastFMResult: Equatable {
    case ok
    /// Transient failure (network/429/5xx/Last.fm 11,16,29/unconfirmed body): keep in queue and back off.
    case retryableError(String, retryAfterSeconds: TimeInterval? = nil)
    /// Permanent auth/key error (Last.fm 4,9,10,13,26): pause network until re-auth, keep queueing locally.
    case authError(String)
    /// Strictly Last.fm error 6 (Invalid parameters): safe to isolate item-by-item in a batch.
    case itemInvalidError(String)
    /// Request-level permanent error (Last.fm 2,3,5,7,8): NEVER trigger destructive batch item deletion!
    case requestPermanentError(String)
}

private func strictJSONNonNegativeInt(_ raw: Any?) -> Int? {
    if let s = raw as? String {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.allSatisfy(\.isNumber), let v = Int(trimmed), v >= 0 else { return nil }
        return v
    }
    guard let n = raw as? NSNumber, CFGetTypeID(n as CFTypeRef) != CFBooleanGetTypeID() else { return nil }
    let d = n.doubleValue
    guard d.isFinite, d >= 0, d == d.rounded(), d <= Double(Int32.max) else { return nil }
    return Int(d)
}

private func parseLastFMErrorEnvelope(_ obj: [String: Any], retryAfter: TimeInterval?) -> LastFMResult? {
    guard let errCode = strictJSONNonNegativeInt(obj["error"]), errCode > 0 else { return nil }
    let message = sanitizeLyricsText((obj["message"] as? String) ?? "Last.fm error \(errCode)")
    switch errCode {
    case 4, 9, 10, 13, 26:
        return .authError("Last.fm error \(errCode): \(message)")
    case 6:
        return .itemInvalidError("Last.fm error 6: \(message)")
    case 2, 3, 5, 7, 8:
        return .requestPermanentError("Last.fm error \(errCode): \(message)")
    case 11, 16, 29:
        return .retryableError("Last.fm error \(errCode): \(message)", retryAfterSeconds: retryAfter)
    default:
        return .retryableError("Last.fm error \(errCode): \(message)", retryAfterSeconds: retryAfter)
    }
}

/// Strictly validate a `track.updateNowPlaying` HTTP reply (requires `"nowplaying"` object).
func parseLastFMNowPlayingResponse(data: Data, statusCode: Int, retryAfter: TimeInterval? = nil) -> LastFMResult {
    if statusCode == 429 || statusCode >= 500 {
        return .retryableError("HTTP \(statusCode)", retryAfterSeconds: retryAfter)
    }
    guard data.count <= maxLastFMResponseBytes else {
        return .retryableError("response too large")
    }
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return .retryableError("malformed JSON response")
    }
    if let err = parseLastFMErrorEnvelope(obj, retryAfter: retryAfter) { return err }
    guard (200...299).contains(statusCode) else {
        return .retryableError("HTTP \(statusCode)", retryAfterSeconds: retryAfter)
    }
    guard obj["nowplaying"] is [String: Any] else {
        return .retryableError("unconfirmed nowplaying response")
    }
    return .ok
}

/// Strictly validate a `track.scrobble` HTTP reply.
/// Requires individually bounded nonnegative integers `0 <= accepted <= batchCount`,
/// `0 <= ignored <= batchCount`, and exact sum `accepted + ignored == batchCount`
/// (rejecting impossible counts, booleans, and overflow).
func parseLastFMScrobbleResponse(data: Data, statusCode: Int, batchCount: Int, retryAfter: TimeInterval? = nil) -> LastFMResult {
    guard batchCount > 0 else { return .requestPermanentError("empty batch") }
    if statusCode == 429 || statusCode >= 500 {
        return .retryableError("HTTP \(statusCode)", retryAfterSeconds: retryAfter)
    }
    guard data.count <= maxLastFMResponseBytes else {
        return .retryableError("response too large")
    }
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return .retryableError("malformed JSON response")
    }
    if let err = parseLastFMErrorEnvelope(obj, retryAfter: retryAfter) { return err }
    guard (200...299).contains(statusCode) else {
        return .retryableError("HTTP \(statusCode)", retryAfterSeconds: retryAfter)
    }
    guard let scrobbles = obj["scrobbles"] as? [String: Any],
          let attr = scrobbles["@attr"] as? [String: Any],
          let accepted = strictJSONNonNegativeInt(attr["accepted"]),
          let ignored = strictJSONNonNegativeInt(attr["ignored"]),
          accepted <= batchCount,
          ignored <= batchCount,
          accepted + ignored == batchCount else {
        return .retryableError("unconfirmed scrobble acknowledgement")
    }
    return .ok
}

/// Bounded streaming delegate for Last.fm HTTPS requests that blocks redirects
/// away from `https://ws.audioscrobbler.com` and extracts `Retry-After`.
private final class BoundedLastFMHTTPDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private let lock = NSLock()
    private let sem = DispatchSemaphore(value: 0)
    private var buffer = Data()
    private var statusCode = 0
    private var retryAfter: TimeInterval? = nil
    private var finished = false
    private var outcome: Result<LastFMHTTPResponse, Error> = .failure(
        NSError(domain: "LastFMClient", code: -2, userInfo: [NSLocalizedDescriptionKey: "request timed out"])
    )

    init(maxBytes: Int = maxLastFMResponseBytes) {
        self.maxBytes = maxBytes
    }

    private func complete(_ res: Result<LastFMHTTPResponse, Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        outcome = res
        lock.unlock()
        sem.signal()
    }

    func wait(timeout: DispatchTime) -> Result<LastFMHTTPResponse, Error> {
        _ = sem.wait(timeout: timeout)
        lock.lock(); defer { lock.unlock() }
        return outcome
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        if request.url?.scheme == "https", request.url?.host == LastFMClient.endpointURL.host {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            complete(.failure(NSError(domain: "LastFMClient", code: -3,
                                      userInfo: [NSLocalizedDescriptionKey: "invalid HTTP response"])))
            completionHandler(.cancel)
            return
        }
        if http.expectedContentLength > Int64(maxBytes) {
            complete(.failure(NSError(domain: "LastFMClient", code: -4,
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
        if buffer.count + data.count > maxBytes { overflow = true }
        else { buffer.append(data) }
        lock.unlock()
        if overflow {
            complete(.failure(NSError(domain: "LastFMClient", code: -4,
                                      userInfo: [NSLocalizedDescriptionKey: "response too large"])))
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { complete(.failure(error)); return }
        lock.lock()
        let res = LastFMHTTPResponse(data: buffer, statusCode: statusCode, retryAfterSeconds: retryAfter)
        lock.unlock()
        complete(.success(res))
    }
}

struct LastFMClient {
    static let endpointURL = URL(string: "https://ws.audioscrobbler.com/2.0/")!

    let postForm: (_ url: URL, _ body: Data, _ cancel: LyricsCancelToken) -> Result<LastFMHTTPResponse, Error>

    init(postForm: @escaping (_ url: URL, _ body: Data, _ cancel: LyricsCancelToken) -> Result<LastFMHTTPResponse, Error>) {
        self.postForm = postForm
    }

    init(postForm: @escaping (_ url: URL, _ body: Data) -> Result<(Data, Int), Error>) {
        self.postForm = { url, body, _ in
            postForm(url, body).map { LastFMHTTPResponse(data: $0.0, statusCode: $0.1) }
        }
    }

    static let live = LastFMClient(postForm: { url, body, cancel in
        if cancel.isCancelled {
            return .failure(NSError(domain: "LastFMClient", code: NSURLErrorCancelled,
                                    userInfo: [NSLocalizedDescriptionKey: "cancelled"]))
        }
        do {
            try ExternalCallTripwire.shared.check(.http(method: "POST", path: url.absoluteString))
        } catch {
            return .failure(error)
        }
        guard url.scheme == "https" else {
            return .failure(NSError(domain: "LastFMClient", code: -1,
                                    userInfo: [NSLocalizedDescriptionKey: "non-HTTPS URL rejected"]))
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 10
        let delegate = BoundedLastFMHTTPDelegate(maxBytes: maxLastFMResponseBytes)
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue("MusicTUI/\(Music.configuration.version) (https://github.com/anthonymaley/musictui)", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let task = session.dataTask(with: req)
        cancel.setCancelHandler { task.cancel() }
        if cancel.isCancelled {
            task.cancel()
            return .failure(NSError(domain: "LastFMClient", code: NSURLErrorCancelled,
                                    userInfo: [NSLocalizedDescriptionKey: "cancelled"]))
        }
        task.resume()
        let result = delegate.wait(timeout: .now() + 11)
        if case .failure = result { task.cancel() }
        return result
    })

    static func signedParams(_ base: [String: String], apiKey: String, apiSecret: String) -> [String: String] {
        var params = base
        params["api_key"] = apiKey
        params["api_sig"] = lastFMSignature(params: params, apiSecret: apiSecret)
        params["format"] = "json"
        return params
    }

    func fetchAuthToken(apiKey: String, apiSecret: String, cancel: LyricsCancelToken = LyricsCancelToken()) -> Result<String, Error> {
        let params = Self.signedParams(["method": "auth.getToken"], apiKey: apiKey, apiSecret: apiSecret)
        switch postForm(Self.endpointURL, formURLEncodeBody(params), cancel) {
        case .failure:
            return .failure(NSError(domain: "LastFMClient", code: -1,
                                    userInfo: [NSLocalizedDescriptionKey: "network request to Last.fm failed"]))
        case .success(let resp):
            guard (200...299).contains(resp.statusCode),
                  let obj = try? JSONSerialization.jsonObject(with: resp.data) as? [String: Any] else {
                return .failure(NSError(domain: "LastFMClient", code: resp.statusCode,
                                        userInfo: [NSLocalizedDescriptionKey: "HTTP \(resp.statusCode)"]))
            }
            if let token = obj["token"] as? String, !token.isEmpty {
                return .success(token)
            }
            let code = strictJSONNonNegativeInt(obj["error"])
            let msg = code.map { "Last.fm error \($0)" } ?? "missing token in Last.fm reply"
            return .failure(NSError(domain: "LastFMClient", code: code ?? -1,
                                    userInfo: [NSLocalizedDescriptionKey: msg]))
        }
    }

    func fetchSession(apiKey: String, apiSecret: String, token: String, cancel: LyricsCancelToken = LyricsCancelToken()) -> Result<(sessionKey: String, username: String), Error> {
        let params = Self.signedParams(["method": "auth.getSession", "token": token],
                                       apiKey: apiKey, apiSecret: apiSecret)
        switch postForm(Self.endpointURL, formURLEncodeBody(params), cancel) {
        case .failure:
            return .failure(NSError(domain: "LastFMClient", code: -1,
                                    userInfo: [NSLocalizedDescriptionKey: "network request to Last.fm failed"]))
        case .success(let resp):
            guard (200...299).contains(resp.statusCode),
                  let obj = try? JSONSerialization.jsonObject(with: resp.data) as? [String: Any] else {
                return .failure(NSError(domain: "LastFMClient", code: resp.statusCode,
                                        userInfo: [NSLocalizedDescriptionKey: "HTTP \(resp.statusCode)"]))
            }
            if let session = obj["session"] as? [String: Any],
               let key = session["key"] as? String, ScrobbleConfig.isValidLastFMCredential(key),
               let rawName = session["name"] as? String {
                let name = sanitizeLyricsText(rawName).trimmingCharacters(in: .whitespacesAndNewlines)
                guard ScrobbleConfig.isValidLastFMUsername(name) else {
                    return .failure(NSError(domain: "LastFMClient", code: -1,
                                            userInfo: [NSLocalizedDescriptionKey: "Last.fm returned an empty or invalid username"]))
                }
                return .success((key, name))
            }
            let code = strictJSONNonNegativeInt(obj["error"])
            let msg = code.map { "Last.fm error \($0) (did you approve access in your browser?)" }
                ?? "authorization not completed on Last.fm"
            return .failure(NSError(domain: "LastFMClient", code: code ?? -1,
                                    userInfo: [NSLocalizedDescriptionKey: msg]))
        }
    }

    func updateNowPlaying(_ track: ScrobbleTrack, config: ScrobbleConfig,
                          cancel: LyricsCancelToken = LyricsCancelToken()) -> LastFMResult {
        guard config.isLastFMReady, track.isValid else { return .requestPermanentError("not configured") }
        var base: [String: String] = [
            "method": "track.updateNowPlaying",
            "sk": config.lastfmSessionKey,
            "artist": track.artist,
            "track": track.track,
        ]
        if !track.album.isEmpty { base["album"] = track.album }
        if track.duration > 0 { base["duration"] = String(track.duration) }
        let params = Self.signedParams(base, apiKey: config.lastfmAPIKey, apiSecret: config.lastfmAPISecret)
        switch postForm(Self.endpointURL, formURLEncodeBody(params), cancel) {
        case .success(let resp):
            return parseLastFMNowPlayingResponse(data: resp.data, statusCode: resp.statusCode,
                                                 retryAfter: resp.retryAfterSeconds)
        case .failure(let err):
            return .retryableError(err.localizedDescription)
        }
    }

    func scrobbleBatch(_ batch: [PendingScrobble], config: ScrobbleConfig,
                       cancel: LyricsCancelToken = LyricsCancelToken()) -> LastFMResult {
        guard config.isLastFMReady else { return .requestPermanentError("not configured") }
        let slice = Array(batch.prefix(lastFMMaxBatchSize))
        guard !slice.isEmpty else { return .ok }
        var base: [String: String] = [
            "method": "track.scrobble",
            "sk": config.lastfmSessionKey,
        ]
        for (i, item) in slice.enumerated() {
            base["artist[\(i)]"] = item.artist
            base["track[\(i)]"] = item.track
            base["timestamp[\(i)]"] = String(item.startedAt)
            if !item.album.isEmpty { base["album[\(i)]"] = item.album }
            if item.duration > 0 { base["duration[\(i)]"] = String(item.duration) }
        }
        let params = Self.signedParams(base, apiKey: config.lastfmAPIKey, apiSecret: config.lastfmAPISecret)
        switch postForm(Self.endpointURL, formURLEncodeBody(params), cancel) {
        case .success(let resp):
            return parseLastFMScrobbleResponse(data: resp.data, statusCode: resp.statusCode,
                                               batchCount: slice.count, retryAfter: resp.retryAfterSeconds)
        case .failure(let err):
            return .retryableError(err.localizedDescription)
        }
    }
}

// MARK: - Last.fm Delivery Worker (Terminal Shutdown, Generation-Bound, Exclusive Delivery)

/// Maximum individual items isolated per delivery cycle when a batch hits Last.fm error 6 (I3).
let maxIsolationItemsPerCycle = 5

final class LastFMScrobbleWorker {
    private let lock = NSLock()
    /// Deadline-capable gate serializing buffer-drain writes so shutdown strictly obeys `lockTimeoutSeconds` (I2).
    private let bufferDrainGate = DispatchSemaphore(value: 1)
    private var config: ScrobbleConfig
    private var configGeneration: UInt64 = 0
    private var isShutDown = false
    private let client: LastFMClient
    private let queueStore: ScrobbleQueueStore
    private let now: () -> Date

    /// Bounded in-memory fallback buffer for scrobbles whose disk enqueue temporarily failed
    /// (preserved across account transitions since each entry carries its own `accountID`).
    private var unpersistedBuffer: [PendingScrobble] = []
    private var authFailed = false
    private var consecutiveFailures = 0
    private var nextRetryAt: Date? = nil
    private var activeCancelToken: LyricsCancelToken? = nil
    /// Optional test hook invoked immediately after `bufferDrainGate` is acquired.
    var onBufferDrainAcquired: (() -> Void)? = nil

    init(config: ScrobbleConfig,
         client: LastFMClient = .live,
         queueStore: ScrobbleQueueStore = .live,
         now: @escaping () -> Date = { Date() }) {
        self.config = config
        self.client = client
        self.queueStore = queueStore
        self.now = now
    }

    var isAuthFailed: Bool {
        lock.lock(); defer { lock.unlock() }
        return authFailed
    }

    /// Update live config and generation. Resets `authFailed` and backoff on ANY
    /// credential rotation (including same-account re-auth), enable/disable flip,
    /// or account switch, cancelling any in-flight HTTP for the old generation.
    func updateConfig(_ next: ScrobbleConfig, generation: UInt64) {
        lock.lock()
        let credentialsChanged = next.lastfmEnabled != config.lastfmEnabled
            || next.lastfmAPIKey != config.lastfmAPIKey
            || next.lastfmAPISecret != config.lastfmAPISecret
            || next.lastfmSessionKey != config.lastfmSessionKey
            || next.lastfmUsername != config.lastfmUsername
        config = next
        configGeneration = generation
        let toCancel = credentialsChanged ? activeCancelToken : nil
        if credentialsChanged {
            activeCancelToken = nil
            authFailed = false
            consecutiveFailures = 0
            nextRetryAt = nil
        }
        lock.unlock()
        toCancel?.cancel()
    }

    /// Permanently prevent any queued or future HTTP delivery from starting and
    /// cancel any currently active HTTP request immediately (B1).
    func shutdownWorker() {
        lock.lock()
        isShutDown = true
        configGeneration &+= 1
        let toCancel = activeCancelToken
        activeCancelToken = nil
        lock.unlock()
        toCancel?.cancel()
    }

    /// Durably record an eligible scrobble with bounded lock timeout.
    @discardableResult
    func persistScrobble(_ item: PendingScrobble, at time: Date? = nil, lockTimeoutSeconds: TimeInterval = 0.5) -> Bool {
        guard ScrobbleQueueStore.isRepresentableEntry(item) else { return false }
        let ts = time ?? now()
        lock.lock()
        if !unpersistedBuffer.contains(where: { $0.isDuplicate(of: item) }) {
            unpersistedBuffer.append(item)
            if unpersistedBuffer.count > maxQueuedScrobbles {
                unpersistedBuffer.removeFirst(unpersistedBuffer.count - maxQueuedScrobbles)
            }
        }
        lock.unlock()
        return drainUnpersistedBuffer(at: ts, lockTimeoutSeconds: lockTimeoutSeconds)
    }

    @discardableResult
    func drainUnpersistedBuffer(at time: Date? = nil, lockTimeoutSeconds: TimeInterval = 0.5) -> Bool {
        let ts = time ?? now()
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, lockTimeoutSeconds)
        guard bufferDrainGate.wait(timeout: .now() + max(0, lockTimeoutSeconds)) == .success else {
            return false
        }
        defer { bufferDrainGate.signal() }
        onBufferDrainAcquired?()

        lock.lock()
        let toWrite = unpersistedBuffer
        lock.unlock()
        guard !toWrite.isEmpty else { return true }

        let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        if queueStore.enqueue(toWrite, now: ts, timeoutSeconds: remaining) {
            lock.lock()
            unpersistedBuffer.removeAll { saved in toWrite.contains(where: { $0.isDuplicate(of: saved) }) }
            lock.unlock()
            return true
        }
        return false
    }

    /// Send Now Playing over HTTP, bound to `expectedGeneration` so account transitions
    /// or shutdown never send stale tracks with newer credentials or mutate newer state.
    func sendNowPlaying(_ track: ScrobbleTrack, expectedGeneration: UInt64? = nil) {
        guard let attempt = beginNetworkAttempt(expectedGeneration: expectedGeneration) else { return }
        defer { finishNetworkAttempt(attempt.token) }

        let result = client.updateNowPlaying(track, config: attempt.config, cancel: attempt.token)
        guard !attempt.token.isCancelled else { return }
        handleResult(result, forGeneration: attempt.generation)
    }

    /// Deliver at most ONE batch (<= 50 items) for the active account under an exclusive
    /// non-blocking cross-process delivery lock so two TUI instances never double-submit.
    func flushOneBatch(expectedGeneration: UInt64? = nil) {
        // 1. Reject shut-down, disabled, or stale-generation closures BEFORE any filesystem work,
        //    while still allowing local buffer persistence recovery during HTTP backoff / auth failure (I3).
        guard canAdmitPersistence(expectedGeneration: expectedGeneration) else { return }

        let ts = now()
        _ = drainUnpersistedBuffer(at: ts)

        // 2. Apply HTTP admission checks (authFailed, retry backoff) BEFORE delivery lock or HTTP.
        guard canAdmitDelivery(expectedGeneration: expectedGeneration) else { return }

        // Acquire cross-process delivery ownership BEFORE snapshotting & issuing HTTP (B4).
        _ = queueStore.tryWithDeliveryOwnership {
            guard let attempt = beginNetworkAttempt(expectedGeneration: expectedGeneration) else { return }
            defer { finishNetworkAttempt(attempt.token) }

            let cfg = attempt.config
            let token = attempt.token
            let gen = attempt.generation

            let accountID = cfg.lastfmAccountID
            guard !accountID.isEmpty else { return }
            let snapshot: [PendingScrobble]
            switch queueStore.loadResult(now: ts) {
            case .loaded(let all):
                snapshot = Array(all.filter { $0.accountID == accountID }.prefix(lastFMMaxBatchSize))
            case .missing, .corrupt:
                return
            }
            guard !snapshot.isEmpty else { return }

            let batchResult = client.scrobbleBatch(snapshot, config: cfg, cancel: token)
            guard !token.isCancelled else { return }

            switch batchResult {
            case .ok:
                let removed = queueStore.withLockedQueue(now: now()) { list -> (result: Bool, save: Bool) in
                    list.removeAll { entry in snapshot.contains(where: { $0.isDuplicate(of: entry) }) }
                    return (true, true)
                } ?? false
                if removed {
                    recordSuccess(forGeneration: gen)
                } else {
                    recordRetryableFailure(retryAfter: 60, forGeneration: gen)
                }

            case .itemInvalidError:
                // Strictly Last.fm error 6: isolate bounded subset without discarding valid siblings.
                if snapshot.count == 1 {
                    let removed = queueStore.withLockedQueue(now: now()) { list -> (result: Bool, save: Bool) in
                        list.removeAll { entry in snapshot[0].isDuplicate(of: entry) }
                        return (true, true)
                    } ?? false
                    if !removed { recordRetryableFailure(retryAfter: 60, forGeneration: gen) }
                } else {
                    isolateBatch(snapshot, config: cfg, generation: gen, cancel: token)
                }

            case .requestPermanentError:
                // Request-level error (codes 2,3,5,7,8): NEVER destroy queued history; back off!
                recordRetryableFailure(retryAfter: 300, forGeneration: gen)

            case .authError:
                recordAuthFailure(forGeneration: gen)

            case .retryableError(_, let retryAfter):
                recordRetryableFailure(retryAfter: retryAfter, forGeneration: gen)
            }
        }
    }

    private func isolateBatch(_ items: [PendingScrobble], config cfg: ScrobbleConfig,
                              generation gen: UInt64, cancel token: LyricsCancelToken) {
        var resolved: [PendingScrobble] = []
        // Pace isolation to at most `maxIsolationItemsPerCycle` requests per delivery tick (I3).
        let slice = items.prefix(maxIsolationItemsPerCycle)
        isolateLoop: for item in slice {
            if token.isCancelled || !isGenerationActive(gen) { break isolateLoop }
            let itemResult = client.scrobbleBatch([item], config: cfg, cancel: token)
            // Always re-check cancellation & generation AFTER HTTP returns before mutating worker state (I1)!
            if token.isCancelled || !isGenerationActive(gen) {
                if case .ok = itemResult { resolved.append(item) }
                else if case .itemInvalidError = itemResult { resolved.append(item) }
                break isolateLoop
            }
            switch itemResult {
            case .ok, .itemInvalidError:
                resolved.append(item)
            case .requestPermanentError:
                recordRetryableFailure(retryAfter: 300, forGeneration: gen)
                break isolateLoop
            case .authError:
                recordAuthFailure(forGeneration: gen)
                break isolateLoop
            case .retryableError(_, let retryAfter):
                recordRetryableFailure(retryAfter: retryAfter, forGeneration: gen)
                break isolateLoop
            }
        }
        if !resolved.isEmpty {
            let committed = queueStore.withLockedQueue(now: now()) { list -> (result: Bool, save: Bool) in
                list.removeAll { entry in resolved.contains(where: { $0.isDuplicate(of: entry) }) }
                return (true, true)
            } ?? false
            if !committed {
                recordRetryableFailure(retryAfter: 60, forGeneration: gen)
            }
        }
    }

    /// Local persistence admission: rejects terminal, disabled, or stale-generation closures
    /// before touching the filesystem, while still permitting offline buffer recovery during
    /// HTTP cooldown or auth failure (I3).
    private func canAdmitPersistence(expectedGeneration: UInt64?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isShutDown, config.isLastFMReady else { return false }
        if let expected = expectedGeneration, expected != configGeneration { return false }
        return true
    }

    private func canAdmitDelivery(expectedGeneration: UInt64?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isShutDown, config.isLastFMReady, !authFailed else { return false }
        if let expected = expectedGeneration, expected != configGeneration { return false }
        if let next = nextRetryAt, now() < next { return false }
        return true
    }

    private func isGenerationActive(_ generation: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !isShutDown && generation == configGeneration
    }

    private func beginNetworkAttempt(expectedGeneration: UInt64?) -> (config: ScrobbleConfig, token: LyricsCancelToken, generation: UInt64)? {
        lock.lock()
        defer { lock.unlock() }
        guard !isShutDown, config.isLastFMReady, !authFailed else { return nil }
        if let expected = expectedGeneration, expected != configGeneration { return nil }
        if let next = nextRetryAt, now() < next { return nil }
        let token = LyricsCancelToken()
        activeCancelToken = token
        return (config, token, configGeneration)
    }

    private func finishNetworkAttempt(_ token: LyricsCancelToken) {
        lock.lock()
        if activeCancelToken === token { activeCancelToken = nil }
        lock.unlock()
    }

    private func handleResult(_ result: LastFMResult, forGeneration gen: UInt64) {
        switch result {
        case .ok:
            recordSuccess(forGeneration: gen)
        case .authError:
            recordAuthFailure(forGeneration: gen)
        case .retryableError(_, let retryAfter):
            recordRetryableFailure(retryAfter: retryAfter, forGeneration: gen)
        case .requestPermanentError:
            recordRetryableFailure(retryAfter: 300, forGeneration: gen)
        case .itemInvalidError:
            break
        }
    }

    private func recordSuccess(forGeneration gen: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard !isShutDown, gen == configGeneration else { return }
        consecutiveFailures = 0
        nextRetryAt = nil
    }

    private func recordAuthFailure(forGeneration gen: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard !isShutDown, gen == configGeneration else { return }
        authFailed = true
    }

    private func recordRetryableFailure(retryAfter: TimeInterval?, forGeneration gen: UInt64) {
        let finishedAt = now()
        lock.lock()
        defer { lock.unlock() }
        guard !isShutDown, gen == configGeneration else { return }
        consecutiveFailures += 1
        let expBackoff = min(3600.0, 30.0 * pow(2.0, Double(min(7, consecutiveFailures - 1))))
        let wait = max(expBackoff, retryAfter ?? 0)
        let candidate = finishedAt.addingTimeInterval(wait)
        // Preserve the later of any existing server-directed cooldown and the new deadline (I3).
        if let existing = nextRetryAt {
            nextRetryAt = max(existing, candidate)
        } else {
            nextRetryAt = candidate
        }
    }
}
