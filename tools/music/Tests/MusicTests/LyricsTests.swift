// tools/music/Tests/MusicTests/LyricsTests.swift
import XCTest
#if canImport(Darwin)
import Darwin
#endif
@testable import music

final class LyricsTests: XCTestCase {

    private func stripANSI(_ s: String) -> String {
        guard let re = try? NSRegularExpression(pattern: "\u{1B}\\[[0-9;?]*[A-Za-z]") else { return s }
        return re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
    }

    // MARK: - B1: LRC Parsing, Overflow Bounds, Offsets, BOM & Sanitization

    func testParseLRCTimestampsAndOverflowBoundaries() {
        XCTAssertEqual(parseLRCTimestamp("00:00.00") ?? -1, 0.0, accuracy: 0.0001)
        XCTAssertEqual(parseLRCTimestamp("01:23.45") ?? -1, 83.45, accuracy: 0.0001)
        XCTAssertEqual(parseLRCTimestamp("02:05.678") ?? -1, 125.678, accuracy: 0.0001)
        XCTAssertEqual(parseLRCTimestamp("03:10.5") ?? -1, 190.5, accuracy: 0.0001)
        XCTAssertEqual(parseLRCTimestamp("04:09") ?? -1, 249.0, accuracy: 0.0001)
        XCTAssertEqual(parseLRCTimestamp("00:15:25") ?? -1, 15.25, accuracy: 0.0001)
        // Upper safe boundary: 99999:59.999 -> finite, no Int overflow.
        XCTAssertEqual(parseLRCTimestamp("99999:59.999") ?? -1, 99_999.0 * 60.0 + 59.999, accuracy: 0.001)

        // Overflow & malformed boundaries must return nil (never trap).
        for bad in [
            "", "ar:Daft Punk", "01:60.00", "-01:10.00", "01:10.1234", "01:10.",
            "abc:def", "12",
            "9223372036854775807:00", // Int64.max multiplication overflow
            "99999999999999999999:00",
            "100000:00",              // above 99,999 min cap
            "00:100",
        ] {
            XCTAssertNil(parseLRCTimestamp(bad), "expected nil for '\(bad)'")
        }
    }

    func testParseLRCMultiTimestampBOMOffsetsNonfiniteAndBounds() {
        // Leading UTF-8 BOM + whitespace between adjacent tags + ANSI/OSC injection + CRLF.
        let raw = "\u{FEFF}[ar:Radiohead]\r\n[offset:500]\r\n  [00:10.00]  [01:00.50]Everything in its \u{1B}[31mright\u{1B}[0m place\r\n[00:00.20]Opening\u{1B}]52;c;evil\u{07}\tline\r\n[00:05.00]Yesterday I woke up\r\n"
        let lines = parseLRC(raw)
        XCTAssertEqual(lines.count, 4)
        XCTAssertEqual(lines[0].timeSeconds, 0.0, accuracy: 0.001)
        XCTAssertEqual(lines[0].text, "Opening line")
        XCTAssertEqual(lines[1].timeSeconds, 4.5, accuracy: 0.001)
        XCTAssertEqual(lines[1].text, "Yesterday I woke up")
        XCTAssertEqual(lines[2].timeSeconds, 9.5, accuracy: 0.001)
        XCTAssertEqual(lines[2].text, "Everything in its right place")
        XCTAssertEqual(lines[3].timeSeconds, 60.0, accuracy: 0.001)

        // Nonfinite offsets (nan/inf/-inf) are rejected cleanly without corrupting timestamps.
        for badOffset in ["nan", "inf", "-inf", "infinity"] {
            let parsed = parseLRC("[offset:\(badOffset)]\n[00:10.00]Safe line")
            XCTAssertEqual(parsed.count, 1)
            XCTAssertEqual(parsed[0].timeSeconds, 10.0, accuracy: 0.001)
        }

        // Extreme signed offsets are clamped safely and stay finite >= 0.
        let hugePos = parseLRC("[offset:999999999999]\n[00:10.00]Clamped zero")
        XCTAssertEqual(hugePos.first?.timeSeconds, 0.0)
        let hugeNeg = parseLRC("[offset:-999999999999]\n[00:10.00]Clamped shift")
        XCTAssertEqual(hugeNeg.first?.timeSeconds ?? -1, 3610.0, accuracy: 0.001)

        // Fan-out cap: 50 timestamps on one line bounded to maxTimestampsPerLine (32).
        let manyTags = (0..<50).map { String(format: "[00:%02d.00]", $0) }.joined() + "Burst"
        XCTAssertEqual(parseLRC(manyTags).count, maxTimestampsPerLine)

        // Total line cap: 2,500 lines bounded to maxLyricsLineCount (2,000).
        let hugeLRC = (0..<2500).map { i in String(format: "[%02d:%02d.00]Line %d", i / 60, i % 60, i) }.joined(separator: "\n")
        XCTAssertEqual(parseLRC(hugeLRC).count, maxLyricsLineCount)
    }

    func testActiveLyricsLineIndexBinarySearch() {
        let lines = [
            LyricsLine(timeSeconds: 5.0, text: "First"),
            LyricsLine(timeSeconds: 12.5, text: "Second"),
            LyricsLine(timeSeconds: 12.5, text: "Second-B"),
            LyricsLine(timeSeconds: 30.0, text: "Third"),
        ]
        XCTAssertNil(activeLyricsLineIndex(lines: [], positionSeconds: 10))
        XCTAssertNil(activeLyricsLineIndex(lines: lines, positionSeconds: .nan))
        XCTAssertNil(activeLyricsLineIndex(lines: lines, positionSeconds: 0.0))
        XCTAssertNil(activeLyricsLineIndex(lines: lines, positionSeconds: 4.99))
        XCTAssertEqual(activeLyricsLineIndex(lines: lines, positionSeconds: 5.0), 0)
        XCTAssertEqual(activeLyricsLineIndex(lines: lines, positionSeconds: 12.49), 0)
        XCTAssertEqual(activeLyricsLineIndex(lines: lines, positionSeconds: 12.5), 2)
        XCTAssertEqual(activeLyricsLineIndex(lines: lines, positionSeconds: 29.9), 2)
        XCTAssertEqual(activeLyricsLineIndex(lines: lines, positionSeconds: 99.0), 3)
    }

    // MARK: - I5: URL Duration Bounds, Rate Limiting & Response Parsing

    func testBuildLRCLIBURLDurationRangeAndResponseParsing() {
        let fullKey = LyricsKey(track: "Nude", artist: "Radiohead", album: "In Rainbows", duration: 255)
        let fullComps = URLComponents(url: buildLRCLIBURL(for: fullKey)!, resolvingAgainstBaseURL: false)
        let fullMap = Dictionary(uniqueKeysWithValues: (fullComps?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(fullComps?.scheme, "https")
        XCTAssertEqual(fullComps?.host, "lrclib.net")
        XCTAssertEqual(fullComps?.path, "/api/get")
        XCTAssertEqual(fullMap["duration"], "255")

        // Out-of-range durations (0, -5, 3601) are omitted; 1 and 3600 are included.
        for omitted in [0, -5, 3601] {
            let comps = URLComponents(url: buildLRCLIBURL(for: LyricsKey(track: "T", artist: "A", album: "", duration: omitted))!,
                                      resolvingAgainstBaseURL: false)
            XCTAssertFalse((comps?.queryItems ?? []).contains { $0.name == "duration" }, "duration \(omitted) must be omitted")
        }
        for included in [1, 3600] {
            let comps = URLComponents(url: buildLRCLIBURL(for: LyricsKey(track: "T", artist: "A", album: "", duration: included))!,
                                      resolvingAgainstBaseURL: false)
            XCTAssertTrue((comps?.queryItems ?? []).contains { $0.name == "duration" && $0.value == "\(included)" })
        }

        // Empty JSON `{}` is malformed (NOT 7-day .notFound).
        if case .failed(let msg) = parseLRCLIBResponse(data: Data("{}".utf8), statusCode: 200) {
            XCTAssertTrue(msg.contains("malformed"))
        } else {
            XCTFail("empty JSON object must fail as malformed, not cache .notFound")
        }

        // All-blank syncedLyrics falls back to usable plainLyrics.
        let blankSynced = Data(#"{"syncedLyrics":"[00:05.00]\n[00:10.00]   ","plainLyrics":"Real plain line","instrumental":false}"#.utf8)
        XCTAssertEqual(parseLRCLIBResponse(data: blankSynced, statusCode: 200), .content(.plain(["Real plain line"])))

        // Oversized payload rejected.
        let huge = Data(repeating: 0x20, count: maxLyricsPayloadBytes + 1)
        if case .failed(let msg) = parseLRCLIBResponse(data: huge, statusCode: 200) {
            XCTAssertTrue(msg.contains("large"))
        } else {
            XCTFail("oversized payload must be rejected")
        }

        // 404 -> .notFound, 429 -> rate limited failure.
        XCTAssertEqual(parseLRCLIBResponse(data: Data(), statusCode: 404), .content(.notFound))
        if case .failed(let msg) = parseLRCLIBResponse(data: Data(), statusCode: 429) {
            XCTAssertTrue(msg.contains("429"))
        } else {
            XCTFail("expected rate-limit failure")
        }
    }

    func testLRCLIBRateLimiterEnforcesRetryAfterCooldownAcrossTracksAndRetries() {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let limiter = LyricsRateLimiter(now: { now })
        var httpCalls = 0
        var return429 = true

        let client = LRCLIBClient(rateLimiter: limiter) { _, _ in
            httpCalls += 1
            if return429 {
                return .success(LRCLIBHTTPResponse(data: Data(), statusCode: 429, retryAfterSeconds: 45))
            }
            let body = Data(#"{"syncedLyrics":"[00:01.00]Back online","plainLyrics":null,"instrumental":false}"#.utf8)
            return .success(LRCLIBHTTPResponse(data: body, statusCode: 200))
        }

        let keyA = LyricsKey(track: "A", artist: "Artist", album: "", duration: 180)
        let keyB = LyricsKey(track: "B", artist: "Artist", album: "", duration: 200)

        // First call hits 429 with Retry-After: 45.
        if case .failed(let msg) = client.fetch(keyA) {
            XCTAssertTrue(msg.contains("45s"))
        } else {
            XCTFail("expected rate limit failure")
        }
        XCTAssertEqual(httpCalls, 1)

        // Retry AND different track during cooldown make ZERO HTTP calls.
        now = now.addingTimeInterval(20)
        _ = client.fetch(keyA)
        _ = client.fetch(keyB)
        XCTAssertEqual(httpCalls, 1, "client must not issue HTTP during Retry-After cooldown")

        // After cooldown elapses, HTTP resumes cleanly.
        return429 = false
        now = now.addingTimeInterval(26)
        if case .content(.synced(let lines)) = client.fetch(keyB) {
            XCTAssertEqual(lines.first?.text, "Back online")
        } else {
            XCTFail("expected fetch to succeed after cooldown")
        }
        XCTAssertEqual(httpCalls, 2)

        // Retry-After parser honors complete valid server intervals (NOT truncated to 300s)
        // and handles RFC 7231 HTTP-dates.
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(parseRetryAfterHeader("60", now: base), 60)
        XCTAssertEqual(parseRetryAfterHeader("9999", now: base), 9999)
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let futureHeader = fmt.string(from: base.addingTimeInterval(3600))
        XCTAssertEqual(parseRetryAfterHeader(futureHeader, now: base) ?? -1, 3600, accuracy: 1.0)

        // Long Retry-After (e.g. 9999s) and HTTP 503 with Retry-After both enforce full cooldown.
        var nowLong = Date(timeIntervalSince1970: 1_700_000_000)
        let longLimiter = LyricsRateLimiter(now: { nowLong })
        var longCalls = 0
        let longClient = LRCLIBClient(rateLimiter: longLimiter) { _, _ in
            longCalls += 1
            return .success(LRCLIBHTTPResponse(data: Data(), statusCode: 503, retryAfterSeconds: 9999))
        }
        if case .failed(let msg) = longClient.fetch(keyA) {
            XCTAssertTrue(msg.contains("3h"), "expected hours display for 9999s cooldown, got \(msg)")
        } else {
            XCTFail("expected 503 busy failure")
        }
        nowLong = nowLong.addingTimeInterval(500) // past old 300s cap, still inside 9999s!
        _ = longClient.fetch(keyB)
        XCTAssertEqual(longCalls, 1, "client must still honor full 9999s Retry-After cooldown at t=500s")
    }

    // MARK: - I6 & I7: Hardened Disk Cache (dirfd, symlinks, nonregular, TTL, ±2s duration)

    func testDiskCacheHardeningDurationCompatibilitySymlinksAndTTLs() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("musictui-lyrics-hard-\(UUID().uuidString)")
        let cacheDir = root.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let cache = LyricsDiskCache(dir: cacheDir.path, negativeTTL: 3600)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. Save synced at 214s -> hits at 214s, 215s, 216s (±2s), MISSES at 420s (extended mix).
        let editKey = LyricsKey(track: "Paranoid Android", artist: "Radiohead", album: "OK Computer", duration: 214)
        let jitterKey = LyricsKey(track: "Paranoid Android", artist: "Radiohead", album: "OK Computer", duration: 216)
        let extendedKey = LyricsKey(track: "Paranoid Android", artist: "Radiohead", album: "OK Computer", duration: 420)
        let content: LyricsContent = .synced([LyricsLine(timeSeconds: 5, text: "Please could you stop the noise")])
        XCTAssertTrue(cache.save(content, for: editKey, now: t0))
        XCTAssertEqual(cache.load(for: editKey, now: t0), content)
        XCTAssertEqual(cache.load(for: jitterKey, now: t0), content)
        XCTAssertNil(cache.load(for: extendedKey, now: t0), "substantially different duration must not reuse synced lyrics")

        // Strict POSIX 0600 permissions.
        let filePath = cacheDir.appendingPathComponent(editKey.cacheFilename).path
        let perms = (try FileManager.default.attributesOfItem(atPath: filePath)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)

        // 2. Durationless (0s) positive entry misses once reliable duration arrives.
        let zeroKey = LyricsKey(track: "Nude", artist: "Radiohead", album: "In Rainbows", duration: 0)
        let knownKey = LyricsKey(track: "Nude", artist: "Radiohead", album: "In Rainbows", duration: 255)
        XCTAssertTrue(cache.save(.plain(["Don't get any big ideas"]), for: zeroKey, now: t0))
        XCTAssertNotNil(cache.load(for: zeroKey, now: t0))
        XCTAssertNil(cache.load(for: knownKey, now: t0))

        // 3. Negative TTL covers BOTH .notFound and .instrumental AND rejects future-dated cachedAt.
        for neg in [LyricsContent.notFound, LyricsContent.instrumental] {
            let k = LyricsKey(track: "Neg-\(neg)", artist: "Artist", album: "", duration: 180)
            XCTAssertTrue(cache.save(neg, for: k, now: t0))
            XCTAssertEqual(cache.load(for: k, now: t0.addingTimeInterval(3599)), neg)
            XCTAssertNil(cache.load(for: k, now: t0.addingTimeInterval(3601)))
            // Future-dated (>60s ahead) rejected.
            XCTAssertNil(cache.load(for: k, now: t0.addingTimeInterval(-120)))
        }

        // 4. Symlinked cache entry inside dir is rejected on load (O_NOFOLLOW).
        let secretFile = root.appendingPathComponent("secret.json")
        let validJSON = Data(#"{"kind":"plain","plain":["secret"],"cachedAt":1700000000,"duration":180}"#.utf8)
        try validJSON.write(to: secretFile)
        let symKey = LyricsKey(track: "SymlinkEntry", artist: "A", album: "", duration: 180)
        try FileManager.default.createSymbolicLink(at: cacheDir.appendingPathComponent(symKey.cacheFilename),
                                                   withDestinationURL: secretFile)
        XCTAssertNil(cache.load(for: symKey, now: t0), "symlinked cache file must be rejected")

        // 5. Symlinked cache directory is rejected on both load and save.
        let symDir = root.appendingPathComponent("symdir")
        try FileManager.default.createSymbolicLink(at: symDir, withDestinationURL: cacheDir)
        let symCache = LyricsDiskCache(dir: symDir.path)
        XCTAssertNil(symCache.load(for: editKey, now: t0))
        XCTAssertFalse(symCache.save(content, for: editKey, now: t0))

        // 6. Oversized cache file (> maxLyricsPayloadBytes) is rejected on load.
        let bigKey = LyricsKey(track: "Oversized", artist: "A", album: "", duration: 180)
        try Data(repeating: 0x20, count: maxLyricsPayloadBytes + 16)
            .write(to: cacheDir.appendingPathComponent(bigKey.cacheFilename))
        XCTAssertNil(cache.load(for: bigKey, now: t0))

        // 7. Tampered cached lyrics (out-of-order + ANSI escapes) are sorted and sanitized on load (O3).
        let tamperedKey = LyricsKey(track: "Tampered", artist: "A", album: "", duration: 180)
        let tamperedJSON = Data(#"{"kind":"synced","synced":[{"timeSeconds":30,"text":"Second \u001b[31mred\u001b[0m"},{"timeSeconds":5,"text":"First"}],"cachedAt":1700000000,"duration":180}"#.utf8)
        try tamperedJSON.write(to: cacheDir.appendingPathComponent(tamperedKey.cacheFilename))
        XCTAssertEqual(cache.load(for: tamperedKey, now: t0), .synced([
            LyricsLine(timeSeconds: 5, text: "First"),
            LyricsLine(timeSeconds: 30, text: "Second red"),
        ]))

        // 8. Fresh loader serves disk-cache hit with ZERO HTTP calls, and transient failure stays uncached (O3).
        var cacheHitHTTP = 0
        let cachedLoader = LyricsLoader(cache: cache) { _ in
            cacheHitHTTP += 1
            return .failed("should not be called")
        }
        cachedLoader.request(key: editKey)
        cachedLoader.waitUntilIdle()
        XCTAssertEqual(cacheHitHTTP, 0, "fresh loader must hit disk cache with zero HTTP calls")
        XCTAssertEqual(cachedLoader.currentState, .loaded(editKey, content))

        let failKey = LyricsKey(track: "TransientFail", artist: "Artist", album: "", duration: 180)
        let failLoader = LyricsLoader(cache: cache) { _ in .failed("offline") }
        failLoader.request(key: failKey)
        failLoader.waitUntilIdle()
        XCTAssertEqual(failLoader.currentState, .failed(failKey, "offline"))
        XCTAssertNil(cache.load(for: failKey, now: t0), "transient network failures must not be cached on disk")

        // 9. Duration compatibility symmetry (O1): known->unknown (transient outage) preserves entry
        // in both loader and disk cache, while unknown->known triggers an upgrade.
        XCTAssertTrue(isLyricsDurationCompatible(existing: 214, incoming: 0))
        XCTAssertFalse(isLyricsDurationCompatible(existing: 0, incoming: 214))
        let zeroEditKey = LyricsKey(track: "Paranoid Android", artist: "Radiohead", album: "OK Computer", duration: 0)
        XCTAssertEqual(cache.load(for: zeroEditKey, now: t0), content)
        cachedLoader.request(key: zeroEditKey)
        cachedLoader.waitUntilIdle()
        XCTAssertEqual(cacheHitHTTP, 0, "transient timing outage must keep loaded recording without refetching")
    }

    // MARK: - Tripwire Guard

    func testLiveLRCLIBClientRespectsExternalCallTripwire() {
        let key = LyricsKey(track: "Motion Picture Soundtrack", artist: "Radiohead", album: "Kid A", duration: 200)
        ExternalCallTripwire.shared.arm()
        defer { ExternalCallTripwire.shared.disarm() }

        let result = LRCLIBClient.live.fetch(key)
        if case .failed = result {
            let calls = ExternalCallTripwire.shared.recorded
            XCTAssertEqual(calls.count, 1)
            if case .http(let method, let path) = calls.first {
                XCTAssertEqual(method, "GET")
                XCTAssertTrue(path.hasPrefix("https://lrclib.net/api/get?"))
            } else {
                XCTFail("expected .http external call record")
            }
        } else {
            XCTFail("expected tripwire failure, got \(result)")
        }
    }

    // MARK: - B2: Gated Close & A->B->C Supersession (Fetch Log Assertions)

    func testLyricsLoaderCloseAndRapidSupersessionNeverFetchStaleOrClosedTracks() {
        let keyA = LyricsKey(track: "Track A", artist: "Artist", album: "Album", duration: 200)
        let keyB = LyricsKey(track: "Track B", artist: "Artist", album: "Album", duration: 210)
        let keyC = LyricsKey(track: "Track C", artist: "Artist", album: "Album", duration: 220)

        // Scenario 1: Open A (blocked), queue B, then close (clear()) -> release A.
        // B must NEVER be fetched, and A's cancel token must be cancelled.
        let logLock = NSLock()
        var fetchLog1: [String] = []
        let enteredA1 = DispatchSemaphore(value: 0)
        let releaseA1 = DispatchSemaphore(value: 0)
        var aCancelObserved = false

        let loader1 = LyricsLoader(cache: nil) { key, token in
            logLock.lock(); fetchLog1.append(key.track); logLock.unlock()
            if key.track == "Track A" {
                enteredA1.signal()
                _ = releaseA1.wait(timeout: .now() + 2.0)
                aCancelObserved = token.isCancelled
                return .content(.plain(["A"]))
            }
            return .content(.plain([key.track]))
        }
        loader1.request(key: keyA)
        XCTAssertEqual(enteredA1.wait(timeout: .now() + 2.0), .success)
        loader1.request(key: keyB)
        loader1.clear() // simulates Esc or y close while A is blocked & B is queued
        releaseA1.signal()
        loader1.waitUntilIdle()

        XCTAssertEqual(fetchLog1, ["Track A"], "queued Track B must never start HTTP after close")
        XCTAssertTrue(aCancelObserved, "in-flight Track A cancel token must be signalled on close")
        XCTAssertEqual(loader1.currentState, .idle)

        // Scenario 2: A (blocked) -> B -> C rapid skip. Intermediate B must NEVER be fetched.
        var fetchLog2: [String] = []
        let enteredA2 = DispatchSemaphore(value: 0)
        let releaseA2 = DispatchSemaphore(value: 0)
        let loader2 = LyricsLoader(cache: nil) { key, _ in
            logLock.lock(); fetchLog2.append(key.track); logLock.unlock()
            if key.track == "Track A" {
                enteredA2.signal()
                _ = releaseA2.wait(timeout: .now() + 2.0)
                return .content(.plain(["STALE A"]))
            }
            return .content(.plain(["FRESH \(key.track)"]))
        }
        loader2.request(key: keyA)
        XCTAssertEqual(enteredA2.wait(timeout: .now() + 2.0), .success)
        loader2.request(key: keyB)
        loader2.request(key: keyC)
        releaseA2.signal()
        loader2.waitUntilIdle()

        XCTAssertEqual(fetchLog2, ["Track A", "Track C"], "intermediate Track B must be skipped before HTTP")
        XCTAssertEqual(loader2.currentState, .loaded(keyC, .plain(["FRESH Track C"])))

        // Scenario 3 (O3): Closing an in-flight request through the REAL scene bindings (`y` and `Esc`).
        for closeKey in [KeyPress.char("y"), KeyPress.escape] {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("musictui-scene-close-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            var sceneLog: [String] = []
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            var cancelledA = false
            let sceneLoader = LyricsLoader(cache: nil) { key, token in
                logLock.lock(); sceneLog.append(key.track); logLock.unlock()
                if key.track == "Song A" {
                    entered.signal()
                    _ = release.wait(timeout: .now() + 2.0)
                    cancelledA = token.isCancelled
                    return .content(.plain(["A"]))
                }
                return .content(.plain([key.track]))
            }
            let status = StatusStore()
            let routing = RoutingCoordinator(store: PlaybackModeStore(path: dir.appendingPathComponent("m.json").path),
                                             surface: .tui, makeSource: { SourceAppClient() })
            let s = NowPlayingScene(backend: AppleScriptBackend(executable: "/usr/bin/true"),
                                    appQueue: AppQueueStore(), status: status,
                                    actions: ActionRunner(status: status), routing: routing,
                                    lyricsLoader: sceneLoader)
            let snap1 = NowPlayingSnapshot(outcome: .active(NowPlayingState(track: "Song A", artist: "Art", album: "Alb", duration: 200, position: 10, state: "playing")), history: [], surrounding: [])
            let snap2 = NowPlayingSnapshot(outcome: .active(NowPlayingState(track: "Song B", artist: "Art", album: "Alb", duration: 210, position: 5, state: "playing")), history: [], surrounding: [])
            s.tick(snapshot: snap1)
            _ = s.handle(.char("y"))
            XCTAssertEqual(entered.wait(timeout: .now() + 2.0), .success)
            s.tick(snapshot: snap2) // queues Song B behind blocked Song A
            _ = s.handle(closeKey)  // real scene close via `y` or `Esc`
            release.signal()
            s.waitForLyrics()
            XCTAssertFalse(s.showLyrics)
            XCTAssertTrue(cancelledA, "closing via \(closeKey) must cancel in-flight Song A")
            XCTAssertEqual(sceneLog, ["Song A"], "closing via \(closeKey) must prevent queued Song B fetch")
        }
    }

    // MARK: - B3 & I3: Music.app -1728 Poll Resilience & Companion Missing Position

    func testPollNowPlayingPreservesMetadataOnMinus1728AndEmptyAlbum() throws {
        // Simulated output when artist/track succeed, album is empty, and duration/position threw -1728.
        let minus1728Raw = "Everything In Its Right Place\u{1F}Radiohead\u{1F}\u{1F}\u{1F}\u{1F}playing\n"
        guard case .active(let np) = parsePollNowPlayingOutput(minus1728Raw) else {
            return XCTFail("expected .active on -1728 timing failure, not .stopped/.unavailable")
        }
        XCTAssertEqual(np.track, "Everything In Its Right Place")
        XCTAssertEqual(np.artist, "Radiohead")
        XCTAssertEqual(np.album, "")
        XCTAssertEqual(np.duration, 0)
        XCTAssertEqual(np.position, 0)
        XCTAssertEqual(np.positionKnown, false)
        XCTAssertNil(np.effectivePositionSeconds)

        // Genuine 0:00 position with known timing stays distinguishable from missing timing.
        let zeroPosRaw = "Nude\u{1F}Radiohead\u{1F}In Rainbows\u{1F}255\u{1F}0\u{1F}playing\n"
        guard case .active(let npZero) = parsePollNowPlayingOutput(zeroPosRaw) else {
            return XCTFail("expected .active")
        }
        XCTAssertEqual(npZero.positionKnown, true)
        XCTAssertEqual(npZero.effectivePositionSeconds, 0.0)

        // Execute pollNowPlaying(backend:) end-to-end through a real executable stub returning -1728 output.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("musictui-poll-stub-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let stub = dir.appendingPathComponent("osascript-stub.sh")
        try "#!/bin/sh\nprintf 'Everything In Its Right Place\\037Radiohead\\037\\037\\037\\037playing\\n'\n"
            .write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)

        let backend = AppleScriptBackend(executable: stub.path)
        let outcome = pollNowPlaying(backend: backend)
        guard case .active(let polled) = outcome else {
            return XCTFail("expected .active from executed stub, got \(outcome)")
        }
        XCTAssertNil(polled.effectivePositionSeconds)

        // Pipe that exact polled snapshot into NowPlayingScene -> degrades synced lyrics to Static.
        let status = StatusStore()
        let routing = RoutingCoordinator(store: PlaybackModeStore(path: dir.appendingPathComponent("mode.json").path),
                                         surface: .tui, makeSource: { SourceAppClient() })
        let loader = LyricsLoader(cache: nil) { _ in
            .content(.synced([LyricsLine(timeSeconds: 0, text: "Yesterday I woke up")]))
        }
        let scene = NowPlayingScene(backend: backend, appQueue: AppQueueStore(), status: status,
                                    actions: ActionRunner(status: status), routing: routing, lyricsLoader: loader)
        let snap = NowPlayingSnapshot(outcome: outcome, history: [], surrounding: [])
        scene.tick(snapshot: snap)
        _ = scene.handle(.char("y"))
        scene.waitForLyrics()
        _ = scene.tick(snapshot: snap)
        let rendered = stripANSI(scene.render(frame: shellLayout(width: 110, height: 24), snapshot: snap))
        XCTAssertTrue(rendered.contains("Lyrics \u{00B7} Static"), "expected Static fallback for -1728 track, got:\n\(rendered)")
    }

    func testCompanionPollerMissingPositionDegradesSyncedLyricsToStatic() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("musictui-bridge-pos-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let modeStore = PlaybackModeStore(path: dir.appendingPathComponent("mode.json").path)
        modeStore.set(.source)
        let statusStore = StatusStore()
        let replyNoPos = #"{"ok":true,"op":"slice.status","status":{"playback":"playing","title":"Idioteque","artist":"Radiohead","duration_s":309,"authorization":"authorized","contract":3,"capabilities":[]}}"#
        let replyZeroPos = #"{"ok":true,"op":"slice.status","status":{"playback":"playing","title":"Idioteque","artist":"Radiohead","duration_s":309,"position_s":0,"authorization":"authorized","contract":3,"capabilities":[]}}"#

        var currentReply = replyNoPos
        let makeClient: () -> SourceAppClient = {
            SourceAppClient(path: "/nonexistent", transport: { _, _ in currentReply })
        }
        let routing = RoutingCoordinator(store: modeStore, surface: .tui, makeSource: makeClient)

        let npStore = NowPlayingStore()
        let poller = PlaybackPoller(store: npStore,
                                    backend: AppleScriptBackend(executable: "/usr/bin/true"),
                                    appQueue: AppQueueStore(),
                                    routing: routing,
                                    makeSourceClient: makeClient)
        poller.tick()
        let snapNoPos = npStore.read()
        guard case .active(let np1) = snapNoPos.outcome else { return XCTFail("expected active bridge snapshot") }
        XCTAssertEqual(np1.duration, 309)
        XCTAssertEqual(np1.position, 0)
        XCTAssertEqual(np1.positionKnown, false)
        XCTAssertNil(np1.effectivePositionSeconds)

        let loader = LyricsLoader(cache: nil) { _ in
            .content(.synced([LyricsLine(timeSeconds: 0, text: "Who's in a bunker")]))
        }
        let scene = NowPlayingScene(backend: AppleScriptBackend(executable: "/usr/bin/true"),
                                    appQueue: AppQueueStore(), status: statusStore,
                                    actions: ActionRunner(status: statusStore),
                                    routing: routing, lyricsLoader: loader)
        scene.tick(snapshot: snapNoPos)
        _ = scene.handle(.char("y"))
        scene.waitForLyrics()
        _ = scene.tick(snapshot: snapNoPos)
        let outNoPos = stripANSI(scene.render(frame: shellLayout(width: 110, height: 24), snapshot: snapNoPos))
        XCTAssertTrue(outNoPos.contains("Lyrics \u{00B7} Static"), "missing Companion position_s must show Static, not Synced at 0:00")
        XCTAssertFalse(outNoPos.contains("0:00"), "missing Companion position_s must not fabricate 0:00 progress bar (I9)")

        // Now Companion sends explicit position_s: 0 -> genuine Synced at 0:00 and honest 0:00 bar!
        currentReply = replyZeroPos
        poller.tick()
        let snapZeroPos = npStore.read()
        guard case .active(let np2) = snapZeroPos.outcome else { return XCTFail("expected active") }
        XCTAssertEqual(np2.positionKnown, true)
        XCTAssertEqual(np2.effectivePositionSeconds, 0.0)
        scene.tick(snapshot: snapZeroPos)
        let outZeroPos = stripANSI(scene.render(frame: shellLayout(width: 110, height: 24), snapshot: snapZeroPos))
        XCTAssertTrue(outZeroPos.contains("Lyrics \u{00B7} Synced"))
        XCTAssertTrue(outZeroPos.contains("0:00"))
    }

    // MARK: - B4, B5 & I9: Mac DAC Queue Wrap, Oversized Companion Timings & MacRoutePlayer Seek Guard

    func testOversizedAndMalformedCompanionSecondsNeverCrash() throws {
        // B5: SourceAppControl.seconds rejects oversized finite doubles (> Int32.max) and booleans.
        XCTAssertNil(SourceAppControl.seconds(NSNumber(value: 1e30)))
        XCTAssertNil(SourceAppControl.seconds(NSNumber(value: Double(Int32.max) + 1.0)))
        XCTAssertNil(SourceAppControl.seconds(NSNumber(value: true)))
        XCTAssertNil(SourceAppControl.seconds(NSNumber(value: -1.0)))
        XCTAssertEqual(SourceAppControl.seconds(NSNumber(value: 0.0)), 0.0)
        XCTAssertEqual(SourceAppControl.seconds(NSNumber(value: 65.4)) ?? -1, 65.4, accuracy: 0.001)

        // End-to-end through PlaybackPoller with oversized position_s both WITH and WITHOUT duration_s.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("musictui-b5-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let modeStore = PlaybackModeStore(path: dir.appendingPathComponent("mode.json").path)
        modeStore.set(.source)
        for extra in [
            #","position_s":1e30"#,
            #","position_s":1e30,"duration_s":300"#,
            #","duration_s":1e30,"position_s":12"#,
            #","position_s":true,"duration_s":300"#,
        ] {
            let reply = #"{"ok":true,"op":"slice.status","status":{"playback":"playing","title":"A","artist":"B"\#(extra),"authorization":"authorized","contract":3,"capabilities":[]}}"#
            let client = { SourceAppClient(path: "/nonexistent", transport: { _, _ in reply }) }
            let store = NowPlayingStore()
            let p = PlaybackPoller(store: store, backend: AppleScriptBackend(executable: "/usr/bin/true"),
                                   appQueue: AppQueueStore(),
                                   routing: RoutingCoordinator(store: modeStore, surface: .tui, makeSource: client),
                                   makeSourceClient: client)
            p.tick()
            guard case .active(let np) = store.read().outcome else {
                return XCTFail("expected active for \(extra)")
            }
            if extra.contains(#""position_s":1e30"#) || extra.contains(#""position_s":true"#) {
                XCTAssertEqual(np.positionKnown, false, "invalid position_s must be unknown for \(extra)")
            } else {
                XCTAssertEqual(np.positionKnown, true)
                XCTAssertEqual(np.position, 12)
                XCTAssertEqual(np.duration, 0)
            }
        }
    }

    func testMissingPositionNeverFalselyAdvancesMacDACQueueOrFabricatesSeek() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("musictui-b4-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // B4: Scripted stub returning (1) pos=249 dur=255, (2) missing pos dur=255, (3) genuine pos=0 dur=255.
        let counterFile = dir.appendingPathComponent("poll_count")
        try "0".write(to: counterFile, atomically: true, encoding: .utf8)
        let stub = dir.appendingPathComponent("osascript-b4.sh")
        let script = """
        #!/bin/sh
        case "$*" in
          *"song repeat"*)
            printf 'false,songs,all\\n'
            exit 0
            ;;
          *"player state"*)
            n=$(cat '\(counterFile.path)')
            n=$((n + 1))
            printf '%s' "$n" > '\(counterFile.path)'
            if [ "$n" -eq 1 ]; then
              printf 'Song 1\\037Artist\\037Album\\037255\\037249\\037playing\\n'
            elif [ "$n" -eq 2 ]; then
              printf 'Song 1\\037Artist\\037Album\\037255\\037\\037playing\\n'
            else
              printf 'Song 1\\037Artist\\037Album\\037255\\0370\\037playing\\n'
            fi
            exit 0
            ;;
          *)
            exit 0
            ;;
        esac
        """
        try script.write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)

        var reportedNowPlaying: [[String: Any]] = []
        let reportLock = NSLock()
        let control = SourceAppControl(path: "/nonexistent", transport: { _, body in
            if let data = body.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let op = obj["op"] as? String ?? ""
                let f = obj["fence"] as? Int ?? 0
                if op == sourceNowPlayingOp {
                    reportLock.lock(); reportedNowPlaying.append(obj); reportLock.unlock()
                    return #"{"ok":true,"now_playing":{"accepted":true,"fence":\#(f)}}"#
                }
                if op == sourceRateFollowOp {
                    let on = obj["on"] as? Bool ?? false
                    return #"{"ok":true,"rate":{"fence":\#(f),"outcome":"quiet"},"follow":{"on":\#(on),"applied":true}}"#
                }
                if op == sourcePrepareRateOp {
                    let step = obj["step"] as? Int ?? 0
                    return #"{"ok":true,"rate":{"fence":\#(f),"outcome":"settled","step":\#(step),"target_hz":96000,"delivered_hz":96000,"dac_rate_hz":96000}}"#
                }
                if op == sourceConfirmRateOp {
                    return #"{"ok":true,"rate":{"fence":\#(f),"outcome":"own_rate","step":1,"target_hz":96000,"delivered_hz":96000,"dac_rate_hz":96000}}"#
                }
            }
            return #"{"ok":true}"#
        })

        final class SpyRateMusic: RateMusicControlling {
            var played: [String] = []
            var state = RatePlayerState(state: .stopped, persistentID: nil, position: 0)
            var current: RateTrackRead?
            func playTrack(persistentID: String) throws {
                played.append(persistentID)
                state = RatePlayerState(state: .playing, persistentID: persistentID, position: 0)
                current = RateTrackRead(persistentID: persistentID, databaseID: 7, sampleRateHz: 96000)
            }
            func pause() throws {}
            func resume() throws {}
            func seekToStart() throws {}
            func readCurrentTrack() -> RateTrackRead? { current }
            func readPlayerState() -> RatePlayerState? {
                let s = state
                if state.state == .playing {
                    state = RatePlayerState(state: .playing, persistentID: state.persistentID, position: state.position + 0.5)
                }
                return s
            }
        }

        let fence = RateFence(lock: OutputLock(path: dir.appendingPathComponent("output.lock").path, pollInterval: 0.001))
        let routeState = MacDACRouteState(initial: true)
        let reporter = MacRouteFollowReporter(control: control, schedule: { $0() })
        var tNow: TimeInterval = 1_000.0
        let music = SpyRateMusic()

        let player = MacRoutePlayer(
            streamWait: .instant,
            route: routeState,
            outputIsMusicApp: { true },
            fence: fence,
            owner: "tui",
            makeMusic: { _ in music },
            resolvePersistentID: { _, position in String(format: "%016llX", UInt64(position)) },
            makeFollow: { token in
                SourceRateFollow(token: token, control: control, offered: true, routeFollow: reporter,
                                 now: { tNow }, sleep: { tNow += $0 })
            },
            post: { _ in },
            reporter: reporter,
            now: { tNow }
        )
        let appQueue = AppQueueStore()
        appQueue.macRoute = player
        appQueue.set(AppQueue(playlistName: "Mixtape", tracks: [
            TrackListEntry(index: 1, name: "Song 1", artist: "Artist", isCurrent: true),
            TrackListEntry(index: 2, name: "Song 2", artist: "Artist", isCurrent: false),
        ], currentIndex: 1))

        let poller = PlaybackPoller(
            store: NowPlayingStore(),
            backend: AppleScriptBackend(executable: stub.path),
            appQueue: appQueue,
            queueStore: QueueStore(path: dir.appendingPathComponent("q.json").path)
        )
        defer { poller.cleanupArtFiles() }

        // Tick 1: pos=249, dur=255 (known).
        poller.tick()
        XCTAssertEqual(appQueue.read()?.currentIndex, 1)
        let reportsAfterTick1 = reportLock.withLock { reportedNowPlaying.count }

        // Tick 2: pos missing (positionKnown == false), dur=255.
        // MUST NOT falsely wrap-advance the queue (B4) AND MUST NOT report a backward seek (I9)!
        tNow += 1
        poller.tick()
        XCTAssertEqual(appQueue.read()?.currentIndex, 1, "unavailable position must never wrap-advance Mac DAC queue (B4)")
        XCTAssertEqual(music.played.count, 0)
        XCTAssertEqual(reportLock.withLock { reportedNowPlaying.count }, reportsAfterTick1,
                       "unavailable position must not trigger a fabricated backward seek report (I9)")

        // Tick 3: genuine pos=0 (positionKnown == true), dur=255 -> normal Repeat-All wrap advances queue!
        tNow += 1
        poller.tick()
        XCTAssertEqual(appQueue.read()?.currentIndex, 2, "genuine reported 0:00 after 249/255 must still wrap-advance")
        XCTAssertEqual(music.played.count, 1)

        // I9 direct check: track change with positionKnown == false omits position_ms (never sends synthetic 0).
        let beforeUnknownTrack = reportLock.withLock { reportedNowPlaying.count }
        tNow += 1
        player.observePlayback(.active(NowPlayingState(track: "Brand New Track", artist: "Artist", album: "Alb",
                                                       duration: 200, position: 0, state: "playing", positionKnown: false)))
        let lastReport = reportLock.withLock { reportedNowPlaying.count > beforeUnknownTrack ? reportedNowPlaying.last : nil }
        XCTAssertNotNil(lastReport)
        XCTAssertEqual(lastReport?["title"] as? String, "Brand New Track")
        XCTAssertNil(lastReport?["position_ms"], "unknown position must omit position_ms rather than sending 0")

        // B4 follow-up: fresh same-track start between near-end (249/255) and missing-position poll
        // MUST reset timing history so a subsequent 1/255 reading does NOT falsely wrap-advance!
        let dir2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("musictui-b4-fresh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir2, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir2) }

        let counter2 = dir2.appendingPathComponent("poll_count")
        try "0".write(to: counter2, atomically: true, encoding: .utf8)
        let stub2 = dir2.appendingPathComponent("osascript-b4-fresh.sh")
        let script2 = """
        #!/bin/sh
        case "$*" in
          *"song repeat"*)
            printf 'false,songs,all\\n'
            exit 0
            ;;
          *"player state"*)
            n=$(cat '\(counter2.path)')
            n=$((n + 1))
            printf '%s' "$n" > '\(counter2.path)'
            if [ "$n" -eq 1 ]; then
              printf 'Song 1\\037Artist\\037Album\\037255\\037249\\037playing\\n'
            elif [ "$n" -eq 2 ]; then
              printf 'Song 1\\037Artist\\037Album\\037255\\037\\037playing\\n'
            else
              printf 'Song 1\\037Artist\\037Album\\037255\\0371\\037playing\\n'
            fi
            exit 0
            ;;
          *)
            exit 0
            ;;
        esac
        """
        try script2.write(to: stub2, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub2.path)

        let music2 = SpyRateMusic()
        let fence2 = RateFence(lock: OutputLock(path: dir2.appendingPathComponent("output.lock").path, pollInterval: 0.001))
        let player2 = MacRoutePlayer(
            streamWait: .instant,
            route: MacDACRouteState(initial: true),
            outputIsMusicApp: { true },
            fence: fence2,
            owner: "tui",
            makeMusic: { _ in music2 },
            resolvePersistentID: { _, position in String(format: "%016llX", UInt64(position)) },
            makeFollow: { token in
                SourceRateFollow(token: token, control: control, offered: true, routeFollow: nil,
                                 now: { tNow }, sleep: { tNow += $0 })
            },
            post: { _ in },
            reporter: nil,
            now: { tNow }
        )
        let appQueue2 = AppQueueStore()
        appQueue2.macRoute = player2
        appQueue2.set(AppQueue(playlistName: "Mixtape", tracks: [
            TrackListEntry(index: 1, name: "Song 1", artist: "Artist", isCurrent: true),
            TrackListEntry(index: 2, name: "Song 2", artist: "Artist", isCurrent: false),
        ], currentIndex: 1))
        let poller2 = PlaybackPoller(
            store: NowPlayingStore(),
            backend: AppleScriptBackend(executable: stub2.path),
            appQueue: appQueue2,
            queueStore: QueueStore(path: dir2.appendingPathComponent("q.json").path)
        )
        defer { poller2.cleanupArtFiles() }

        // Poll 1: 249/255 (near end).
        poller2.tick()
        XCTAssertEqual(appQueue2.read()?.currentIndex, 1)
        // User restarts the SAME song through the route (increments route.startCount).
        XCTAssertEqual(playQueueEntry(backend: AppleScriptBackend(executable: stub2.path),
                                      appQueue: appQueue2, playlist: "Mixtape", position: 1), .played)
        let playsAfterRestart = music2.played.count
        // Poll 2: freshStart == true with missing position -> MUST clear stale 249.
        poller2.tick()
        // Poll 3: position 1/255 (freshStart == false) -> MUST NOT wrap-advance against stale 249!
        poller2.tick()
        XCTAssertEqual(appQueue2.read()?.currentIndex, 1, "fresh same-track start + missing pos must not wrap-advance on next poll")
        XCTAssertEqual(music2.played.count, playsAfterRestart, "no extra advance play allowed after fresh restart")
    }

    // MARK: - I1 & I8: Display-Cell Width (CJK/Emoji/Combining) & Header-Only Layouts

    func testDisplayCellWidthWrappingAndHeaderOnlyZeroScroll() {
        XCTAssertEqual(terminalDisplayWidth("hello"), 5)
        XCTAssertEqual(terminalDisplayWidth("東京の夜"), 8)      // 4 CJK chars = 8 cells
        XCTAssertEqual(terminalDisplayWidth("🎵🎤"), 4)         // 2 emoji = 4 cells
        XCTAssertEqual(terminalDisplayWidth("Cafe\u{0301}"), 4) // combining acute = 0 extra cells

        let key = LyricsKey(track: "夜に駆ける", artist: "YOASOBI", album: "", duration: 261)
        let lines = [
            LyricsLine(timeSeconds: 5, text: "沈むように溶けてゆくように 🎵 Cafe\u{0301} 東京の夜"),
            LyricsLine(timeSeconds: 15, text: "二人だけの空が広がる夜に"),
            LyricsLine(timeSeconds: 25, text: "Supercalifragilisticexpialidocious"),
        ]

        // Header-only layout (visibleHeight == 2 -> contentHeight == 0) MUST return maxScroll == 0 (I8).
        let headerOnly = renderLyricsPane(state: .loaded(key, .synced(lines)),
                                          positionSeconds: 10.0,
                                          x: 4, y: 3, width: 30, visibleHeight: 2, manualScroll: nil)
        XCTAssertEqual(headerOnly.maxScroll, 0, "header-only layout must expose zero scroll capacity")

        // Strict display-cell bounds check across narrow widths with CJK, Emoji, and combining marks.
        let moveRe = try! NSRegularExpression(pattern: "\u{1B}\\[(\\d+);(\\d+)H")
        for width in [1, 2, 5, 10, 20] {
            for height in [1, 2, 3, 8] {
                let res = renderLyricsPane(state: .loaded(key, .synced(lines)),
                                           positionSeconds: 15.0,
                                           x: 4, y: 3, width: width, visibleHeight: height, manualScroll: nil)
                let ns = res.ansi as NSString
                let matches = moveRe.matches(in: res.ansi, range: NSRange(location: 0, length: ns.length))
                for (i, m) in matches.enumerated() {
                    let row = Int(ns.substring(with: m.range(at: 1)))!
                    let col = Int(ns.substring(with: m.range(at: 2)))!
                    let segStart = m.range.location + m.range.length
                    let segEnd = (i + 1 < matches.count) ? matches[i + 1].range.location : ns.length
                    let visible = stripANSI(ns.substring(with: NSRange(location: segStart, length: segEnd - segStart)))
                    let cells = terminalDisplayWidth(visible)
                    XCTAssertGreaterThanOrEqual(row, 3)
                    XCTAssertLessThanOrEqual(row, 3 + height - 1)
                    XCTAssertEqual(col, 4)
                    XCTAssertLessThanOrEqual(cells, width, "cell overflow (\(cells) > \(width)) for '\(visible)'")
                }
            }
        }
    }

    // MARK: - I2 & NowPlayingScene Integration (Menu Isolation, Manual Reset, Grid Focus, Repeat vs Retry)

    func testNowPlayingSceneIntegrationMenuIsolationScrollResetGridAndRepeat() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("musictui-scene-int-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let status = StatusStore()
        let routing = RoutingCoordinator(store: PlaybackModeStore(path: dir.appendingPathComponent("mode.json").path),
                                         surface: .tui, makeSource: { SourceAppClient() })

        // Spy backend that logs every AppleScript call so we prove normal `r` reaches Repeat
        // and Enter in lyrics never runs an Up Next play command!
        let backendLog = dir.appendingPathComponent("backend.log")
        let backendStub = dir.appendingPathComponent("osascript-spy.sh")
        try "#!/bin/sh\nprintf '%s\\n' \"$*\" >> '\(backendLog.path)'\nexit 0\n"
            .write(to: backendStub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: backendStub.path)

        var fetchLog: [String] = []
        var failNext = false
        let loader = LyricsLoader(cache: nil) { key in
            fetchLog.append("\(key.track):\(key.duration)")
            if failNext { return .failed("timeout") }
            let lines = (0..<30).map { LyricsLine(timeSeconds: Double($0 * 5), text: "\(key.track) lyric \($0)") }
            return .content(.synced(lines))
        }
        let actions = ActionRunner(status: status)
        let scene = NowPlayingScene(
            backend: AppleScriptBackend(executable: backendStub.path),
            appQueue: AppQueueStore(), status: status,
            actions: actions, routing: routing,
            lyricsLoader: loader
        )
        let frame = shellLayout(width: 110, height: 24)
        let snapA = NowPlayingSnapshot(
            outcome: .active(NowPlayingState(track: "Nude", artist: "Radiohead",
                                             album: "In Rainbows", duration: 255, position: 50, state: "playing")),
            history: [],
            surrounding: [
                TrackListEntry(index: 1, name: "Nude", artist: "Radiohead", isCurrent: true),
                TrackListEntry(index: 2, name: "Weird Fishes", artist: "Radiohead", isCurrent: false),
            ]
        )

        // 1. Closed pane: zero fetches across multiple ticks and track changes.
        scene.tick(snapshot: snapA)
        _ = scene.render(frame: frame, snapshot: snapA)
        scene.waitForLyrics()
        XCTAssertTrue(fetchLog.isEmpty)

        // 2. Open with `y`, scroll manually, confirm Enter resumes follow AND second Enter never jumps hidden Up Next (O3).
        XCTAssertEqual(scene.handle(.char("y")), .redraw)
        scene.waitForLyrics()
        _ = scene.tick(snapshot: snapA)
        _ = scene.render(frame: frame, snapshot: snapA)
        XCTAssertEqual(scene.handle(.up), .redraw)
        _ = scene.render(frame: frame, snapshot: snapA)
        XCTAssertTrue(scene.footerHint.contains("Enter Follow"), "must be in manual scroll")
        XCTAssertEqual(scene.handle(.enter), .redraw, "Enter must resume synced follow")
        XCTAssertFalse(scene.footerHint.contains("Enter Follow"))
        XCTAssertEqual(scene.handle(.enter), .none, "Enter during auto-follow must not jump hidden Up Next")
        let logAfterEnter = (try? String(contentsOf: backendLog, encoding: .utf8)) ?? ""
        XCTAssertFalse(logAfterEnter.contains("Weird Fishes"), "Enter in lyrics must never play hidden Up Next")

        // Re-enter manual scroll, then verify transient timing outage 255 -> 0 -> 255
        // preserves manual scroll (I13), while 255 -> 0 -> 420 still resets it!
        XCTAssertEqual(scene.handle(.up), .redraw)
        _ = scene.render(frame: frame, snapshot: snapA)
        XCTAssertTrue(scene.footerHint.contains("Enter Follow"), "must be in manual scroll before outage")

        let snapAOutage = NowPlayingSnapshot(
            outcome: .active(NowPlayingState(track: "Nude", artist: "Radiohead",
                                             album: "In Rainbows", duration: 0, position: 0,
                                             state: "playing", positionKnown: false)),
            history: [], surrounding: []
        )
        scene.tick(snapshot: snapAOutage)
        scene.tick(snapshot: snapA)
        _ = scene.render(frame: frame, snapshot: snapA)
        XCTAssertTrue(scene.footerHint.contains("Enter Follow"), "255 -> 0 -> 255 transient outage must preserve manual scroll (I13)")
        XCTAssertEqual(fetchLog, ["Nude:255"], "255 -> 0 -> 255 must not refetch")

        // 3. Different recording after outage (255 -> 0 -> 420) resets manual scroll and triggers a fresh fetch (I6/I13).
        scene.tick(snapshot: snapAOutage)
        let snapAExtended = NowPlayingSnapshot(
            outcome: .active(NowPlayingState(track: "Nude", artist: "Radiohead",
                                             album: "In Rainbows", duration: 420, position: 50, state: "playing")),
            history: [], surrounding: []
        )
        scene.tick(snapshot: snapAExtended)
        scene.waitForLyrics()
        _ = scene.tick(snapshot: snapAExtended)
        _ = scene.render(frame: frame, snapshot: snapAExtended)
        XCTAssertEqual(fetchLog, ["Nude:255", "Nude:420"])
        XCTAssertFalse(scene.footerHint.contains("Enter Follow"), "recording change must reset manual scroll")

        // 4. Grid focus (←) advertises `→ Lyrics` while lyrics are open; → returns to lyrics.
        XCTAssertEqual(scene.handle(.left), .redraw)
        XCTAssertTrue(scene.footerHint.contains("\u{2192} Lyrics"), "grid footer should name Lyrics, got \(scene.footerHint)")
        XCTAssertEqual(scene.handle(.right), .redraw)
        XCTAssertTrue(scene.footerHint.contains("y Up Next"))

        // 5. While lyrics are LOADED (not failed), pressing `r` ACTUALLY dispatches `set song repeat to `
        // (distinct from `fetchPlaybackModes`'s read script `song repeat as string`, I12).
        let countBeforeR = fetchLog.count
        let repeatWritesBefore = ((try? String(contentsOf: backendLog, encoding: .utf8)) ?? "")
            .components(separatedBy: "set song repeat to ").count - 1
        XCTAssertEqual(scene.handle(.char("r")), .redraw)
        let deadline = Date(timeIntervalSinceNow: 2.0)
        var repeatWritesAfter = repeatWritesBefore
        while Date() < deadline {
            let logged = (try? String(contentsOf: backendLog, encoding: .utf8)) ?? ""
            repeatWritesAfter = logged.components(separatedBy: "set song repeat to ").count - 1
            if repeatWritesAfter > repeatWritesBefore { break }
            usleep(20_000)
        }
        scene.waitForLyrics()
        XCTAssertEqual(fetchLog.count, countBeforeR, "normal `r` while lyrics are loaded must not refetch")
        XCTAssertEqual(repeatWritesAfter, repeatWritesBefore + 1, "normal `r` while lyrics are loaded must dispatch set song repeat")

        // 6. Continuation menu isolation (I2): failed lyrics behind menu must NOT leak `r Retry` or accept `r`/`y`.
        failNext = true
        let snapFail = NowPlayingSnapshot(
            outcome: .active(NowPlayingState(track: "Jigsaw", artist: "Radiohead",
                                             album: "In Rainbows", duration: 248, position: 10, state: "playing")),
            history: [], surrounding: []
        )
        scene.tick(snapshot: snapFail)
        scene.waitForLyrics()
        _ = scene.tick(snapshot: snapFail)
        XCTAssertTrue(scene.footerHint.contains("r Retry"))

        // Open continuation menu (`n`), tick so menuShownLastFrame is true.
        XCTAssertEqual(scene.handle(.char("n")), .redraw)
        _ = scene.tick(snapshot: snapFail)
        XCTAssertFalse(scene.footerHint.contains("r Retry"), "continuation menu must own footerHint")
        let countBeforeMenuKeys = fetchLog.count
        XCTAssertEqual(scene.handle(.char("r")), .none, "menu must swallow `r` instead of leaking to repeat/retry")
        XCTAssertEqual(scene.handle(.char("y")), .none, "menu must swallow `y`")
        XCTAssertEqual(scene.handle(.down), .none, "menu must swallow arrows")
        scene.waitForLyrics()
        XCTAssertEqual(fetchLog.count, countBeforeMenuKeys)
        XCTAssertTrue(scene.showLyrics)

        // Dismiss menu with Esc -> lyrics still open -> now `r` retries cleanly.
        XCTAssertEqual(scene.handle(.escape), .redraw)
        _ = scene.tick(snapshot: snapFail)
        failNext = false
        XCTAssertEqual(scene.handle(.char("r")), .redraw)
        scene.waitForLyrics()
        XCTAssertEqual(fetchLog.filter { $0 == "Jigsaw:248" }.count, 2)

        // 7. Closing with Esc clears loader; subsequent track changes make ZERO fetches.
        XCTAssertEqual(scene.handle(.escape), .redraw)
        XCTAssertFalse(scene.showLyrics)
        let countAfterClose = fetchLog.count
        let snapAfterClose = NowPlayingSnapshot(
            outcome: .active(NowPlayingState(track: "Videotape", artist: "Radiohead",
                                             album: "In Rainbows", duration: 279, position: 5, state: "playing")),
            history: [], surrounding: []
        )
        scene.tick(snapshot: snapAfterClose)
        scene.waitForLyrics()
        XCTAssertEqual(fetchLog.count, countAfterClose, "no fetches allowed after Esc closes lyrics")

        // 8. Typing `y` in the focused DJ box stays literal and does NOT open lyrics (O3).
        _ = scene.render(frame: frame, snapshot: snapAfterClose) // empty rows -> downLeavesTheList() is true
        XCTAssertEqual(scene.handle(.down), .redraw)
        XCTAssertTrue(scene.boxFocused)
        _ = scene.handle(.char("y"))
        XCTAssertFalse(scene.showLyrics, "`y` inside DJ box must stay literal, not toggle lyrics")
        XCTAssertEqual(scene.djModel.text, "y")
        _ = scene.handle(.escape)
        XCTAssertFalse(scene.boxFocused)

        // 9. Short stacked terminal where lyrics pane cannot fit suppresses invisible LRCLIB fetches (I11).
        let tinyFrame = shellLayout(width: 60, height: 14) // stacked mode, grid fills available height
        _ = scene.render(frame: tinyFrame, snapshot: snapAfterClose)
        let countBeforeTiny = fetchLog.count
        _ = scene.handle(.char("y"))
        scene.tick(snapshot: snapAfterClose)
        scene.waitForLyrics()
        XCTAssertFalse(scene.showLyrics, "short stacked terminal must not enable invisible lyrics pane")
        XCTAssertEqual(fetchLog.count, countBeforeTiny, "invisible lyrics pane must issue zero LRCLIB fetches")
    }

    func testHelpOverlayListsLyricsKeyAcrossAllNowPlayingModes() {
        for mode in [PlaybackMode.musicApp, .source, .networkSource("iphone-1")] {
            let entries = helpSections(for: .nowPlaying, mode: mode)[0].entries
            XCTAssertTrue(entries.contains { $0.key == "y" && $0.action.lowercased().contains("lyrics") },
                          "expected lyrics entry in HelpOverlay for mode \(mode)")
        }
    }
}
