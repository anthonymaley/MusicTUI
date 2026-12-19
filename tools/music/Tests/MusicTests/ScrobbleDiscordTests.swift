// tools/music/Tests/MusicTests/ScrobbleDiscordTests.swift
import XCTest
#if canImport(Darwin)
import Darwin
#endif
@testable import music

final class ScrobbleDiscordTests: XCTestCase {

    private final class MockDiscordTransport: DiscordIPCTransport {
        let lock = NSLock()
        var isConnected = false
        var shouldConnect = true
        var failNextSend = false
        var connectCount = 0
        var disconnectCount = 0
        var commands: [Data] = []
        var onSend: ((Int) -> Void)? = nil
        var onConnectBlock: (() -> Void)? = nil

        func checkHealth() -> Bool {
            lock.lock(); defer { lock.unlock() }
            return isConnected
        }
        func connect(clientID: String) -> Bool {
            lock.lock()
            let hook = onConnectBlock
            lock.unlock()
            hook?()
            lock.lock(); defer { lock.unlock() }
            connectCount += 1
            isConnected = shouldConnect
            return isConnected
        }
        func sendCommand(payload: Data, expectedNonce: String) -> Bool {
            lock.lock()
            if failNextSend {
                failNextSend = false
                lock.unlock()
                return false
            }
            guard isConnected else { lock.unlock(); return false }
            commands.append(payload)
            let count = commands.count
            let cb = onSend
            lock.unlock()
            cb?(count)
            return true
        }
        func disconnect() {
            lock.lock(); defer { lock.unlock() }
            isConnected = false
            disconnectCount += 1
        }
    }

    // MARK: - Disabled-by-Default, Validation (I9), Symlink & Permission Hardening

    func testDisabledByDefaultValidationPermissionsAndSymlinkRejection() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("musictui-scrobble-off-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cfgPath = dir.appendingPathComponent("scrobble.json").path
        let store = ScrobbleConfigStore(path: cfgPath)
        XCTAssertEqual(store.loadResult(), .missing)
        XCTAssertEqual(store.loadResult().effectiveConfig, .disabled)

        // I9: Reject all-zero, > UInt64.max, malformed snowflakes, weak Last.fm creds, and empty username.
        XCTAssertFalse(ScrobbleConfig.isValidDiscordClientID("000000000000000000"))
        XCTAssertFalse(ScrobbleConfig.isValidDiscordClientID("99999999999999999999"))
        XCTAssertTrue(ScrobbleConfig.isValidDiscordClientID("123456789012345678"))
        XCTAssertFalse(ScrobbleConfig.isValidLastFMCredential("short"))
        XCTAssertFalse(ScrobbleConfig.isValidLastFMCredential("has space inside"))
        XCTAssertTrue(ScrobbleConfig.isValidLastFMCredential("abcdef1234567890"))
        let missingUserCfg = ScrobbleConfig(lastfmEnabled: true, lastfmAPIKey: "apikey12345678",
                                            lastfmAPISecret: "secret12345678", lastfmSessionKey: "session12345678",
                                            lastfmUsername: "")
        XCTAssertFalse(missingUserCfg.isLastFMReady, "missing username must fail readiness for account isolation")

        var httpCalls = 0
        let fakeClient = LastFMClient { _, _ in httpCalls += 1; return .success((Data("{}".utf8), 200)) }
        let transport = MockDiscordTransport()
        let queueStore = ScrobbleQueueStore(path: dir.appendingPathComponent("queue.json").path)
        let integrations = PlaybackIntegrations(
            config: store.loadResult().effectiveConfig,
            configStore: store,
            lastFMClient: fakeClient,
            queueStore: queueStore,
            discordTransport: transport
        )
        XCTAssertFalse(integrations.isEnabledAtStartup)
        XCTAssertFalse(integrations.isEnabled)

        let snap = PollOutcome.active(NowPlayingState(track: "Nude", artist: "Radiohead",
                                                      album: "In Rainbows", duration: 255, position: 10, state: "playing"))
        for _ in 0..<5 { integrations.observe(snap) }
        integrations.stop()
        XCTAssertEqual(httpCalls, 0)
        XCTAssertEqual(transport.connectCount, 0)
        XCTAssertEqual(transport.commands.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: queueStore.path))

        // Saved config & queue both enforce POSIX 0600, and symlinks are rejected.
        let validCfg = ScrobbleConfig(lastfmEnabled: true, lastfmAPIKey: "apikey12345678",
                                      lastfmAPISecret: "secret12345678", lastfmSessionKey: "session12345678",
                                      lastfmUsername: "anthony", discordRPC: true, discordClientID: "123456789012345678")
        try store.save(validCfg)
        let cfgPerms = (try FileManager.default.attributesOfItem(atPath: cfgPath)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(cfgPerms, 0o600)

        let symCfg = dir.appendingPathComponent("sym.json")
        try FileManager.default.createSymbolicLink(at: symCfg, withDestinationURL: URL(fileURLWithPath: cfgPath))
        if case .malformed = ScrobbleConfigStore(path: symCfg.path).loadResult() {} else {
            XCTFail("symlinked config must be rejected")
        }

        let item = PendingScrobble(track: "Nude", artist: "Radiohead", album: "In Rainbows", duration: 255,
                                   startedAt: 1_700_000_000, accountID: validCfg.lastfmAccountID)
        XCTAssertTrue(queueStore.enqueue(item, now: Date(timeIntervalSince1970: 1_700_000_010)))
        let qPerms = (try FileManager.default.attributesOfItem(atPath: queueStore.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(qPerms, 0o600)

        // I5: Insecure 0644 config permissions AND group-writable parent directory are rejected!
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: cfgPath)
        if case .malformed(let reason) = store.loadResult() {
            XCTAssertTrue(reason.contains("permissions"), "expected permission rejection, got: \(reason)")
        } else {
            XCTFail("0644 scrobble.json must be rejected")
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cfgPath)
        XCTAssertTrue(store.loadResult().effectiveConfig.isLastFMReady)

        let grpDir = dir.appendingPathComponent("grp-writable")
        try FileManager.default.createDirectory(at: grpDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: grpDir.path)
        let grpStore = ScrobbleConfigStore(path: grpDir.appendingPathComponent("scrobble.json").path)
        XCTAssertThrowsError(try grpStore.save(validCfg), "group-writable parent directory must be rejected")
    }

    // MARK: - B2: Live Disable, Re-Enable, Corruption, Re-Auth & Account Switch

    func testLiveConfigTransitionsDisableReenableCorruptReauthAndAccountSwitch() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("musictui-scrobble-b2trans-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cfgStore = ScrobbleConfigStore(path: dir.appendingPathComponent("scrobble.json").path)
        let qStore = ScrobbleQueueStore(path: dir.appendingPathComponent("queue.json").path)
        let cfgA = ScrobbleConfig(
            lastfmEnabled: true, lastfmAPIKey: "apikey11111111",
            lastfmAPISecret: "secret11111111", lastfmSessionKey: "sessionA1111111",
            lastfmUsername: "alice",
            discordRPC: true, discordClientID: "123456789012345678"
        )
        try cfgStore.save(cfgA)

        let lock = NSLock()
        var recordedBodies: [String] = []
        var failAuthOnce = false
        let client = LastFMClient { _, body, _ in
            let str = String(data: body, encoding: .utf8) ?? ""
            lock.lock(); recordedBodies.append(str); let doFail = failAuthOnce; lock.unlock()
            if doFail {
                return .success(LastFMHTTPResponse(data: Data(#"{"error":9,"message":"Invalid session"}"#.utf8), statusCode: 200))
            }
            if str.contains("track.updateNowPlaying") {
                return .success(LastFMHTTPResponse(data: Data(#"{"nowplaying":{}}"#.utf8), statusCode: 200))
            }
            return .success(LastFMHTTPResponse(data: Data(#"{"scrobbles":{"@attr":{"accepted":1,"ignored":0}}}"#.utf8), statusCode: 200))
        }
        let discord = MockDiscordTransport()
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let (loaded, fp) = cfgStore.loadWithFingerprint()
        let integrations = PlaybackIntegrations(
            config: loaded.effectiveConfig, configStore: cfgStore, initialFingerprint: fp,
            lastFMClient: client, queueStore: qStore, discordTransport: discord, now: { now }
        )

        // 1. Active play works for both Last.fm and Discord.
        let song1 = PollOutcome.active(NowPlayingState(track: "Song One", artist: "Artist", album: "Alb", duration: 100, position: 0, state: "playing"))
        integrations.observe(song1)
        integrations.waitUntilIdle()
        XCTAssertEqual(lock.withLock { recordedBodies.count }, 1)
        XCTAssertEqual(discord.lock.withLock { discord.commands.count }, 1)

        // 2. Disable BOTH -> clears Discord, stops Last.fm.
        XCTAssertEqual(ScrobbleOff.perform(configStore: cfgStore, includeDiscord: true).exit, 0)
        now = now.addingTimeInterval(2)
        integrations.observe(.active(NowPlayingState(track: "Song Two", artist: "Artist", album: "Alb", duration: 100, position: 0, state: "playing")))
        integrations.waitUntilIdle()
        XCTAssertFalse(integrations.isEnabled)
        XCTAssertEqual(lock.withLock { recordedBodies.count }, 1)

        // 3. Re-enable BOTH in the SAME running coordinator -> Last.fm tags plays with real accountID & delivers, Discord resumes!
        try cfgStore.save(cfgA)
        let discordBeforeReenable = discord.lock.withLock { discord.commands.count }
        let song3 = PollOutcome.active(NowPlayingState(track: "Song Three", artist: "Artist", album: "Alb", duration: 100, position: 0, state: "playing"))
        now = now.addingTimeInterval(2)
        integrations.observe(song3)
        for sec in 1...52 {
            now = now.addingTimeInterval(1)
            integrations.observe(.active(NowPlayingState(track: "Song Three", artist: "Artist", album: "Alb", duration: 100, position: sec, state: "playing")))
        }
        integrations.waitUntilIdle()
        XCTAssertTrue(integrations.isEnabled)
        XCTAssertTrue(lock.withLock { recordedBodies.contains { $0.contains("track.scrobble") && $0.contains("Song%20Three") } },
                      "re-enabled Last.fm must assign accountID and scrobble")
        XCTAssertGreaterThan(discord.lock.withLock { discord.commands.count }, discordBeforeReenable,
                             "re-enabled Discord must resume publishing presence")

        // 4. Same-account re-auth after error 9 clears authFailed and resumes delivery!
        lock.withLock { failAuthOnce = true }
        now = now.addingTimeInterval(5)
        integrations.observe(.active(NowPlayingState(track: "Song Four", artist: "Artist", album: "Alb", duration: 100, position: 0, state: "playing")))
        integrations.waitUntilIdle()
        // Rotate sessionKey for the SAME username & API key.
        lock.withLock { failAuthOnce = false }
        var cfgARotated = cfgA
        cfgARotated.lastfmSessionKey = "sessionA2222222"
        try cfgStore.save(cfgARotated)
        now = now.addingTimeInterval(5)
        integrations.observe(.active(NowPlayingState(track: "Song Five", artist: "Artist", album: "Alb", duration: 100, position: 0, state: "playing")))
        integrations.waitUntilIdle()
        XCTAssertTrue(lock.withLock { recordedBodies.contains { $0.contains("sessionA2222222") && $0.contains("Song%20Five") } },
                      "same-account session rotation must clear authFailed")

        // 5. I5: Loosening scrobble.json permissions to 0644 while running immediately disables both via live fingerprint!
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: cfgStore.path)
        let countBeforeChmod = lock.withLock { recordedBodies.count }
        now = now.addingTimeInterval(5)
        integrations.observe(.active(NowPlayingState(track: "Song Six-A", artist: "Artist", album: "Alb", duration: 100, position: 0, state: "playing")))
        integrations.waitUntilIdle()
        XCTAssertFalse(integrations.isEnabled, "chmod 0644 must invalidate live config via mode+ctime fingerprint")
        XCTAssertEqual(lock.withLock { recordedBodies.count }, countBeforeChmod)

        // Restoring 0600 re-enables; corrupting JSON immediately disables again!
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cfgStore.path)
        now = now.addingTimeInterval(5)
        integrations.observe(.active(NowPlayingState(track: "Song Six-B", artist: "Artist", album: "Alb", duration: 100, position: 0, state: "playing")))
        integrations.waitUntilIdle()
        XCTAssertTrue(integrations.isEnabled)

        try Data("{CORRUPT".utf8).write(to: URL(fileURLWithPath: cfgStore.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cfgStore.path)
        let countBeforeCorrupt = lock.withLock { recordedBodies.count }
        now = now.addingTimeInterval(5)
        integrations.observe(.active(NowPlayingState(track: "Song Six", artist: "Artist", album: "Alb", duration: 100, position: 0, state: "playing")))
        integrations.waitUntilIdle()
        XCTAssertFalse(integrations.isEnabled)
        XCTAssertEqual(lock.withLock { recordedBodies.count }, countBeforeCorrupt)
        integrations.stop()
    }

    func testAccountSwitchNeverSendsQueuedOldNowPlayingWithNewAccountCredentials() throws {
        // B2: Block Account A's first Now Playing, queue a second Account A Now Playing behind it,
        // switch config to Account B, release -> Account A's queued track must NEVER be sent using Account B's session!
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("musictui-scrobble-acctsw-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cfgStore = ScrobbleConfigStore(path: dir.appendingPathComponent("scrobble.json").path)
        let qStore = ScrobbleQueueStore(path: dir.appendingPathComponent("queue.json").path)
        let cfgA = ScrobbleConfig(lastfmEnabled: true, lastfmAPIKey: "apikey11111111",
                                  lastfmAPISecret: "secret11111111", lastfmSessionKey: "sessionA1111111",
                                  lastfmUsername: "alice")
        let cfgB = ScrobbleConfig(lastfmEnabled: true, lastfmAPIKey: "apikey22222222",
                                  lastfmAPISecret: "secret22222222", lastfmSessionKey: "sessionB2222222",
                                  lastfmUsername: "bob")
        try cfgStore.save(cfgA)

        let lock = NSLock()
        var bodies: [String] = []
        let enteredFirst = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        var firstBlocked = true
        let client = LastFMClient { _, body, cancel in
            let str = String(data: body, encoding: .utf8) ?? ""
            lock.lock(); bodies.append(str); let shouldBlock = firstBlocked; firstBlocked = false; lock.unlock()
            if shouldBlock {
                enteredFirst.signal()
                cancel.setCancelHandler { releaseFirst.signal() }
                _ = releaseFirst.wait(timeout: .now() + 2.0)
            }
            return .success(LastFMHTTPResponse(data: Data(#"{"nowplaying":{}}"#.utf8), statusCode: 200))
        }

        let (loaded, fp) = cfgStore.loadWithFingerprint()
        let integrations = PlaybackIntegrations(config: loaded.effectiveConfig, configStore: cfgStore,
                                                initialFingerprint: fp, lastFMClient: client, queueStore: qStore)
        integrations.observe(.active(NowPlayingState(track: "Alice Track 1", artist: "Artist", album: "", duration: 200, position: 0, state: "playing")))
        XCTAssertEqual(enteredFirst.wait(timeout: .now() + 2.0), .success)
        // Queue Alice Track 2 while Alice Track 1 is blocked.
        integrations.observe(.active(NowPlayingState(track: "Alice Track 2", artist: "Artist", album: "", duration: 200, position: 0, state: "playing")))
        // Switch config to Bob and observe Bob Track 1.
        try cfgStore.save(cfgB)
        integrations.observe(.active(NowPlayingState(track: "Bob Track 1", artist: "Artist", album: "", duration: 200, position: 0, state: "playing")))
        releaseFirst.signal()
        integrations.waitUntilIdle()

        let sent = lock.withLock { bodies }
        XCTAssertFalse(sent.contains { $0.contains("Alice%20Track%202") && $0.contains("sessionB2222222") },
                       "queued Alice track must never be sent with Bob's credentials")
        XCTAssertTrue(sent.contains { $0.contains("Bob%20Track%201") && $0.contains("sessionB2222222") })
        integrations.stop()
    }

    // MARK: - B1 & B4: Zero Post-Shutdown HTTP + Bounded Shutdown Under External Queue Lock

    func testShutdownCancelsSlowHTTPPreventsSubsequentHTTPAndBoundsExternalQueueLock() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("musictui-scrobble-b1b4-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let qStore = ScrobbleQueueStore(path: dir.appendingPathComponent("queue.json").path)
        let cfg = ScrobbleConfig(
            lastfmEnabled: true, lastfmAPIKey: "apikey12345678",
            lastfmAPISecret: "secret12345678", lastfmSessionKey: "session12345678",
            lastfmUsername: "anthony",
            discordRPC: true, discordClientID: "123456789012345678"
        )

        let lock = NSLock()
        var httpStarts = 0
        var cancelledObserved = false
        let enteredHTTP = DispatchSemaphore(value: 0)
        let releaseHTTP = DispatchSemaphore(value: 0)
        let slowClient = LastFMClient { _, _, cancel in
            lock.lock(); httpStarts += 1; lock.unlock()
            enteredHTTP.signal()
            cancel.setCancelHandler { releaseHTTP.signal() }
            _ = releaseHTTP.wait(timeout: .now() + 5.0)
            lock.lock(); cancelledObserved = cancel.isCancelled; lock.unlock()
            return .failure(NSError(domain: "test", code: -999))
        }
        let discord = MockDiscordTransport()
        let secondDiscordCmd = DispatchSemaphore(value: 0)
        discord.onSend = { count in if count >= 2 { secondDiscordCmd.signal() } }

        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let integrations = PlaybackIntegrations(
            config: cfg, lastFMClient: slowClient, queueStore: qStore,
            discordTransport: discord, now: { now }
        )

        // Identical unknown-position snapshots arrive on every poll tick -> accumulate to threshold!
        let sameTrackNoPos = PollOutcome.active(NowPlayingState(track: "Nude", artist: "Radiohead", album: "In Rainbows", duration: 100, position: 0, state: "playing", positionKnown: false))
        integrations.observe(sameTrackNoPos)
        XCTAssertEqual(enteredHTTP.wait(timeout: .now() + 2.0), .success)

        for _ in 1...50 {
            now = now.addingTimeInterval(1)
            integrations.observe(sameTrackNoPos)
        }
        // Pause clears Discord immediately while Last.fm HTTP is still blocked!
        integrations.observe(.active(NowPlayingState(track: "Nude", artist: "Radiohead", album: "In Rainbows", duration: 100, position: 0, state: "paused", positionKnown: false)))
        XCTAssertEqual(secondDiscordCmd.wait(timeout: .now() + 1.0), .success)

        // B1: stop() cancels blocked Now Playing AND prevents all 50 queued flushOneBatch() closures from starting ANY new HTTP!
        integrations.stop(timeout: 1.0)
        integrations.waitUntilIdle()
        XCTAssertTrue(lock.withLock { cancelledObserved })
        XCTAssertEqual(lock.withLock { httpStarts }, 1, "ZERO new HTTP requests may start after stop() cancels in-flight work (B1)")
        XCTAssertEqual(qStore.load(now: now).first?.track, "Nude")

        // B4: Shutdown while an external process holds `.queue.json.lock` MUST stay bounded even with an eligible scrobble to persist!
        let lockPath = dir.appendingPathComponent(".queue.json.lock").path
        let extFD = open(lockPath, O_RDWR | O_CREAT, 0o600)
        XCTAssertGreaterThanOrEqual(extFD, 0)
        XCTAssertEqual(flock(extFD, LOCK_EX), 0)
        defer { _ = flock(extFD, LOCK_UN); Darwin.close(extFD) }

        var now2 = Date(timeIntervalSince1970: 1_700_005_000)
        let fastFailClient = LastFMClient { _, _, _ in .failure(NSError(domain: "test", code: -1009)) }
        let integrations2 = PlaybackIntegrations(config: cfg, lastFMClient: fastFailClient, queueStore: qStore, discordTransport: MockDiscordTransport(), now: { now2 })
        integrations2.observe(.active(NowPlayingState(track: "Finalize Song", artist: "Artist", album: "", duration: 100, position: 0, state: "playing")))
        for sec in 1...49 {
            now2 = now2.addingTimeInterval(1)
            integrations2.observe(.active(NowPlayingState(track: "Finalize Song", artist: "Artist", album: "", duration: 100, position: sec, state: "playing")))
        }
        now2 = now2.addingTimeInterval(1) // crosses 50s threshold inside finalize(at:) -> exercises persistScrobble under external lock!
        let start = Date()
        integrations2.stop(timeout: 0.6)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertGreaterThanOrEqual(elapsed, 0.12, "stop() must actually wait on the contended `.queue.json.lock`")
        XCTAssertLessThan(elapsed, 0.9, "shutdown must stay bounded when queue lock is externally held")
    }

    // MARK: - B3 & I4: Strict Response Validation, Isolation Stop on 429/Auth & Request-Level Error Safety

    func testLastFMResponseBoundsError6IsolationStopAndRequestErrorPreservation() throws {
        // Independent MD5 vector verified with `/sbin/md5 -s "api_keyabcmethodauth.getTokenmysecret"`.
        XCTAssertEqual(lastFMSignature(params: ["method": "auth.getToken", "api_key": "abc", "format": "json", "callback": "cb"], apiSecret: "mysecret"),
                       "3bb2561633bc6ac1b462b815ee874d36")

        // I4: Reject impossible/mismatched/boolean/overflow counts!
        for bad in [
            Data(),
            Data("{}".utf8),
            Data("<html>err</html>".utf8),
            Data(#"{"scrobbles":{"@attr":{"accepted":50,"ignored":0}}}"#.utf8), // 50 != 1!
            Data(#"{"scrobbles":{"@attr":{"accepted":true,"ignored":0}}}"#.utf8),
            Data(#"{"scrobbles":{"@attr":{"accepted":999999999999999999,"ignored":0}}}"#.utf8),
        ] {
            if case .retryableError = parseLastFMScrobbleResponse(data: bad, statusCode: 200, batchCount: 1) {} else {
                XCTFail("invalid scrobble response must not confirm")
            }
        }
        XCTAssertEqual(parseLastFMScrobbleResponse(data: Data(#"{"scrobbles":{"@attr":{"accepted":2,"ignored":1}}}"#.utf8), statusCode: 200, batchCount: 3), .ok)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("musictui-scrobble-b3iso-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cfg = ScrobbleConfig(lastfmEnabled: true, lastfmAPIKey: "apikey12345678",
                                 lastfmAPISecret: "secret12345678", lastfmSessionKey: "session12345678",
                                 lastfmUsername: "anthony")
        let qStore = ScrobbleQueueStore(path: dir.appendingPathComponent("queue.json").path)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let items = (0..<4).map { i in
            PendingScrobble(track: "Track \(i)", artist: "Artist", album: "", duration: 200,
                            startedAt: Int(now.timeIntervalSince1970) + i * 200, accountID: cfg.lastfmAccountID)
        }
        XCTAssertTrue(qStore.enqueue(items, now: now))

        // B3 part 1: Error 6 followed by 429 during isolation MUST break out of loop immediately (NOT send items 2 & 3)!
        var isoCalls = 0
        let isoClient = LastFMClient { _, _, _ in
            isoCalls += 1
            if isoCalls == 1 {
                return .success(LastFMHTTPResponse(data: Data(#"{"error":6,"message":"Invalid params"}"#.utf8), statusCode: 200))
            }
            if isoCalls == 2 {
                // First isolated item succeeds.
                return .success(LastFMHTTPResponse(data: Data(#"{"scrobbles":{"@attr":{"accepted":1,"ignored":0}}}"#.utf8), statusCode: 200))
            }
            // Second isolated item hits 429 -> must stop loop immediately!
            return .success(LastFMHTTPResponse(data: Data(), statusCode: 429, retryAfterSeconds: 120))
        }
        let isoWorker = LastFMScrobbleWorker(config: cfg, client: isoClient, queueStore: qStore, now: { now })
        isoWorker.flushOneBatch()
        XCTAssertEqual(isoCalls, 3, "isolation must abort immediately on 429 (not fire remaining items)")
        XCTAssertEqual(qStore.load(now: now).count, 3, "only the 1 confirmed item may be removed; remaining 3 preserved")

        // B3 part 2: Request-level permanent error (error 2 / Invalid service) MUST NOT destroy the queue!
        var reqErrCalls = 0
        let reqErrClient = LastFMClient { _, _, _ in
            reqErrCalls += 1
            return .success(LastFMHTTPResponse(data: Data(#"{"error":2,"message":"Invalid service"}"#.utf8), statusCode: 200))
        }
        let reqWorker = LastFMScrobbleWorker(config: cfg, client: reqErrClient, queueStore: qStore, now: { now })
        reqWorker.flushOneBatch()
        XCTAssertEqual(reqErrCalls, 1, "request-level error 2 must NOT run destructive per-item isolation")
        XCTAssertEqual(qStore.load(now: now).count, 3, "request-level error must preserve entire queue")
    }

    // MARK: - B4 & I3: Concurrent Delivery Exclusivity & Oversized Entry Preservation

    func testConcurrentDeliveryLockPreventsDuplicateSubmissionAndOversizedEntryPreservesQueue() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("musictui-scrobble-conc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cfg = ScrobbleConfig(lastfmEnabled: true, lastfmAPIKey: "apikey12345678",
                                 lastfmAPISecret: "secret12345678", lastfmSessionKey: "session12345678",
                                 lastfmUsername: "anthony")
        let qStore = ScrobbleQueueStore(path: dir.appendingPathComponent("queue.json").path)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let existing = PendingScrobble(track: "Valid Track", artist: "Artist", album: "Alb", duration: 200,
                                       startedAt: Int(now.timeIntervalSince1970), accountID: cfg.lastfmAccountID)
        XCTAssertTrue(qStore.enqueue(existing, now: now))

        // I3: Single oversized entry (> 32 KiB) fails enqueue and preserves existing valid queue untouched!
        let giant = PendingScrobble(track: String(repeating: "Z", count: 40_000), artist: "Artist", album: "Alb",
                                    duration: 200, startedAt: Int(now.timeIntervalSince1970) + 100, accountID: cfg.lastfmAccountID)
        XCTAssertFalse(qStore.enqueue(giant, now: now), "oversized single entry must be rejected")
        XCTAssertEqual(qStore.load(now: now), [existing], "existing queue must survive rejected oversized entry")

        // B4: Two concurrent workers flushing the same persisted batch -> ONLY ONE submits!
        let lock = NSLock()
        var submitCount = 0
        let entered1 = DispatchSemaphore(value: 0)
        let release1 = DispatchSemaphore(value: 0)
        let client = LastFMClient { _, _, _ in
            lock.lock(); submitCount += 1; let n = submitCount; lock.unlock()
            if n == 1 {
                entered1.signal()
                _ = release1.wait(timeout: .now() + 2.0)
            }
            return .success(LastFMHTTPResponse(data: Data(#"{"scrobbles":{"@attr":{"accepted":1,"ignored":0}}}"#.utf8), statusCode: 200))
        }
        let w1 = LastFMScrobbleWorker(config: cfg, client: client, queueStore: qStore, now: { now })
        let w2 = LastFMScrobbleWorker(config: cfg, client: client, queueStore: qStore, now: { now })
        let done1 = XCTestExpectation(description: "worker 1 done")
        DispatchQueue.global().async { w1.flushOneBatch(); done1.fulfill() }
        XCTAssertEqual(entered1.wait(timeout: .now() + 2.0), .success)
        // While w1 holds exclusive delivery lock mid-HTTP, w2 tries to flush -> skips immediately!
        w2.flushOneBatch()
        release1.signal()
        wait(for: [done1], timeout: 3.0)
        XCTAssertEqual(lock.withLock { submitCount }, 1, "two concurrent workers must never double-submit the same batch")
        XCTAssertTrue(qStore.load(now: now).isEmpty)
    }

    // MARK: - Eligibility (Sleep Clamp, > 30s, .unavailable, Seek vs Wrap)

    func testScrobbleEligibilitySleepClampUnavailableSeekAndSecondReplay() {
        XCTAssertNil(lastFMScrobbleThresholdSeconds(duration: 30))
        XCTAssertEqual(lastFMScrobbleThresholdSeconds(duration: 31), 15.5)
        XCTAssertEqual(lastFMScrobbleThresholdSeconds(duration: 600), 240.0)

        let tracker = ScrobbleTracker(accountID: "acct1")
        var t = Date(timeIntervalSince1970: 1_700_000_000)
        let start1 = Int(t.timeIntervalSince1970)
        _ = tracker.observe(.active(NowPlayingState(track: "Nude", artist: "Radiohead", album: "In Rainbows", duration: 200, position: 0, state: "playing")), now: t)

        // Laptop sleep jump (500s on one playing tick) clamped to 10s (not 500s).
        t = t.addingTimeInterval(500)
        XCTAssertTrue(tracker.observe(.active(NowPlayingState(track: "Nude", artist: "Radiohead", album: "In Rainbows", duration: 200, position: 10, state: "playing")), now: t).isEmpty)

        // 85 more seconds (total = 95s < 100s), then .unavailable 20s -> still < 100s.
        for i in 1...85 {
            t = t.addingTimeInterval(1)
            XCTAssertTrue(tracker.observe(.active(NowPlayingState(track: "Nude", artist: "Radiohead", album: "In Rainbows", duration: 200, position: 10 + i, state: "playing")), now: t).isEmpty)
        }
        t = t.addingTimeInterval(1)
        XCTAssertTrue(tracker.observe(.unavailable, now: t).isEmpty)
        t = t.addingTimeInterval(20)
        XCTAssertTrue(tracker.observe(.active(NowPlayingState(track: "Nude", artist: "Radiohead", album: "In Rainbows", duration: 200, position: 95, state: "playing")), now: t).isEmpty)

        // 4s active + final 1s on stop -> crosses 100s and emits scrobble!
        for i in 1...4 {
            t = t.addingTimeInterval(1)
            XCTAssertTrue(tracker.observe(.active(NowPlayingState(track: "Nude", artist: "Radiohead", album: "In Rainbows", duration: 200, position: 95 + i, state: "playing")), now: t).isEmpty)
        }
        // Mid-track seek back (position 99 -> 20, NOT near end) must NOT reset & double-scrobble!
        t = t.addingTimeInterval(1)
        let crossEv = tracker.observe(.active(NowPlayingState(track: "Nude", artist: "Radiohead", album: "In Rainbows", duration: 200, position: 100, state: "playing")), now: t)
        XCTAssertEqual(crossEv, [.scrobble(PendingScrobble(track: "Nude", artist: "Radiohead", album: "In Rainbows", duration: 200, startedAt: start1, accountID: "acct1"))])
        t = t.addingTimeInterval(1)
        XCTAssertTrue(tracker.observe(.active(NowPlayingState(track: "Nude", artist: "Radiohead", album: "In Rainbows", duration: 200, position: 20, state: "playing")), now: t).isEmpty)
        for i in 1...110 {
            t = t.addingTimeInterval(1)
            XCTAssertTrue(tracker.observe(.active(NowPlayingState(track: "Nude", artist: "Radiohead", album: "In Rainbows", duration: 200, position: 20 + i, state: "playing")), now: t).isEmpty,
                          "mid-track seek back must not emit a duplicate scrobble")
        }

        // Advance near end (195/200) and genuinely wrap back to start (position 1) -> starts a SECOND replay!
        t = t.addingTimeInterval(1)
        _ = tracker.observe(.active(NowPlayingState(track: "Nude", artist: "Radiohead", album: "In Rainbows", duration: 200, position: 195, state: "playing")), now: t)
        t = t.addingTimeInterval(5)
        let start2 = Int(t.timeIntervalSince1970)
        let replayStartEv = tracker.observe(.active(NowPlayingState(track: "Nude", artist: "Radiohead", album: "In Rainbows", duration: 200, position: 1, state: "playing")), now: t)
        XCTAssertEqual(replayStartEv, [.updateNowPlaying(ScrobbleTrack(track: "Nude", artist: "Radiohead", album: "In Rainbows", duration: 200))])
        for i in 1...99 {
            t = t.addingTimeInterval(1)
            XCTAssertTrue(tracker.observe(.active(NowPlayingState(track: "Nude", artist: "Radiohead", album: "In Rainbows", duration: 200, position: 1 + i, state: "playing")), now: t).isEmpty)
        }
        t = t.addingTimeInterval(1)
        let stopEv = tracker.observe(.stopped, now: t)
        XCTAssertEqual(stopEv, [.scrobble(PendingScrobble(track: "Nude", artist: "Radiohead", album: "In Rainbows", duration: 200, startedAt: start2, accountID: "acct1"))])
    }

    // MARK: - B5, I1 & I2: Real Unix Socket Framing, Peer Restart During Steady Playback & Rejected Replacement

    func testDiscordFramingPayloadSanitizationRealPeerRestartAndRejectedReplacement() throws {
        // Binary framing round-trip + sanitization / 1-char pad / 128-char clip.
        let pkt = DiscordIPCPacket(opcode: .handshake, payload: Data(#"{"v":1}"#.utf8))
        let wire = try XCTUnwrap(pkt.encode())
        XCTAssertEqual(DiscordIPCPacket.decode(from: wire), pkt)
        XCTAssertNil(DiscordIPCPacket.decode(from: wire.dropLast()))
        let actData = try XCTUnwrap(buildDiscordSetActivityPayload(pid: 9, track: "X", artist: "A\u{1B}[31mB", album: String(repeating: "M", count: 200), startTimestamp: 100, endTimestamp: 300, nonce: "n"))
        let actObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: actData) as? [String: Any])
        let act = try XCTUnwrap((actObj["args"] as? [String: Any])?["activity"] as? [String: Any])
        XCTAssertEqual(act["details"] as? String, "X ")
        XCTAssertEqual(act["state"] as? String, "by AB")
        XCTAssertEqual(((act["assets"] as? [String: Any])?["large_text"] as? String)?.count, 128)

        // I1: REAL Unix peer disconnect during steady playback -> checkHealth() detects EOF, reconnects, and re-sends!
        let shortDir = "/tmp/mt-rpc3-\(String(UUID().uuidString.prefix(8)))"
        try FileManager.default.createDirectory(atPath: shortDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: shortDir) }
        let sockPath = "\(shortDir)/discord-ipc-0"

        let sfd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(sfd, 0)
        defer { Darwin.close(sfd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(sockPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in bytes.enumerated() { buf[i] = b }
        }
        let len = socklen_t(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + bytes.count + 1)
        XCTAssertEqual(withUnsafePointer(to: &addr) { p in p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(sfd, $0, len) } }, 0)
        XCTAssertEqual(Darwin.listen(sfd, 4), 0)

        func readPkt(_ fd: Int32) -> DiscordIPCPacket? {
            func readN(_ n: Int) -> Data? {
                var buf = [UInt8](repeating: 0, count: n); var off = 0
                while off < n {
                    let r = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!.advanced(by: off), n - off) }
                    if r <= 0 { return nil }
                    off += r
                }
                return Data(buf)
            }
            guard let hdr = readN(8) else { return nil }
            let op = hdr.withUnsafeBytes { p -> UInt32 in var v: UInt32 = 0; memcpy(&v, p.baseAddress!, 4); return UInt32(littleEndian: v) }
            let ln = hdr.withUnsafeBytes { p -> UInt32 in var v: UInt32 = 0; memcpy(&v, p.baseAddress!.advanced(by: 4), 4); return UInt32(littleEndian: v) }
            guard let code = DiscordIPCOpcode(rawValue: op), let body = readN(Int(ln)) else { return nil }
            return DiscordIPCPacket(opcode: code, payload: body)
        }
        func writePkt(_ fd: Int32, _ pkt: DiscordIPCPacket) {
            if let d = pkt.encode() { _ = d.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, d.count) } }
        }

        let lock = NSLock()
        var acceptedClients = 0
        var activitiesReceived = 0
        let firstClosed = DispatchSemaphore(value: 0)
        let serverDone = XCTestExpectation(description: "restarted server handled both clients")
        DispatchQueue.global().async {
            defer { serverDone.fulfill() }
            for connIndex in 1...2 {
                let cfd = Darwin.accept(sfd, nil, nil)
                guard cfd >= 0 else { return }
                lock.lock(); acceptedClients += 1; lock.unlock()
                if let hs = readPkt(cfd), hs.opcode == .handshake {
                    writePkt(cfd, DiscordIPCPacket(opcode: .frame, payload: Data(#"{"evt":"READY"}"#.utf8)))
                }
                if let cmd = readPkt(cfd), cmd.opcode == .frame,
                   let obj = try? JSONSerialization.jsonObject(with: cmd.payload) as? [String: Any],
                   let nonce = obj["nonce"] as? String {
                    lock.lock(); activitiesReceived += 1; lock.unlock()
                    writePkt(cfd, DiscordIPCPacket(opcode: .frame, payload: Data(#"{"cmd":"SET_ACTIVITY","nonce":"\#(nonce)"}"#.utf8)))
                }
                if connIndex == 1 {
                    // Abruptly close first client socket (simulating Discord restart).
                    Darwin.close(cfd)
                    firstClosed.signal()
                } else {
                    _ = readPkt(cfd) // CLOSE on stop()
                    Darwin.close(cfd)
                }
            }
        }

        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let realTransport = UnixDiscordIPCTransport(socketPathsProvider: { [sockPath] })
        let worker = DiscordRPCWorker(config: ScrobbleConfig(discordRPC: true, discordClientID: "123456789012345678"),
                                      transport: realTransport, pid: 55, reconnectBackoffSeconds: 5, now: { now })

        // Steady playback tick 1 -> connects & sends activity.
        worker.observe(.active(NowPlayingState(track: "Nude", artist: "Radiohead", album: "In Rainbows", duration: 255, position: 10, state: "playing")), at: now)
        XCTAssertEqual(firstClosed.wait(timeout: .now() + 2.0), .success)

        // Steady playback tick 2 (same track, steady position 20 after 10s) -> real checkHealth() detects peer close, reconnects, and re-sends!
        now = now.addingTimeInterval(10)
        worker.observe(.active(NowPlayingState(track: "Nude", artist: "Radiohead", album: "In Rainbows", duration: 255, position: 20, state: "playing")), at: now)
        worker.stop()
        wait(for: [serverDone], timeout: 3.0)
        XCTAssertEqual(lock.withLock { acceptedClients }, 2, "real transport must detect peer EOF and reconnect")
        XCTAssertEqual(lock.withLock { activitiesReceived }, 2, "worker must re-send current track after real peer restart")

        // I2: Presence A succeeds -> replacement B fails with connected ERROR -> pause MUST still send clearPresence()!
        let mock = MockDiscordTransport()
        let w2 = DiscordRPCWorker(config: ScrobbleConfig(discordRPC: true, discordClientID: "123456789012345678"),
                                  transport: mock, pid: 55, now: { now })
        w2.observe(.active(NowPlayingState(track: "Track A", artist: "Art", album: "", duration: 200, position: 5, state: "playing")), at: now)
        XCTAssertEqual(mock.commands.count, 1)
        mock.failNextSend = true // connected ERROR reply for Track B!
        w2.observe(.active(NowPlayingState(track: "Track B", artist: "Art", album: "", duration: 200, position: 5, state: "playing")), at: now)
        XCTAssertTrue(mock.isConnected)
        XCTAssertEqual(mock.commands.count, 1)
        // Pause now MUST still clear Track A!
        w2.observe(.active(NowPlayingState(track: "Track B", artist: "Art", album: "", duration: 200, position: 5, state: "paused")), at: now)
        XCTAssertEqual(mock.commands.count, 2, "pause after rejected replacement B must still clear Track A (I2)")
        let clearObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: mock.commands.last!) as? [String: Any])
        XCTAssertNil((clearObj["args"] as? [String: Any])?["activity"])
    }

    // MARK: - CLI Subcommands, Auth Merge Race (I5), Piped Approval Failure & Secret Redaction

    func testCLIScrobbleSubcommandsAuthMergePipedFailureAndSecretRedaction() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("musictui-scrobble-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cfgStore = ScrobbleConfigStore(path: dir.appendingPathComponent("scrobble.json").path)
        let qStore = ScrobbleQueueStore(path: dir.appendingPathComponent("scrobble-queue.json").path)

        XCTAssertEqual(ScrobbleDiscord.perform(mode: "on", clientID: "123456789012345678", configStore: cfgStore).exit, 0)

        let fakeClient = LastFMClient { _, body, _ in
            let s = String(data: body, encoding: .utf8) ?? ""
            if s.contains("auth.getToken") {
                return .success(LastFMHTTPResponse(data: Data(#"{"token":"tok-abc"}"#.utf8), statusCode: 200))
            }
            return .success(LastFMHTTPResponse(data: Data(#"{"session":{"name":"anthony","key":"SECRET_SESSION_1234"}}"#.utf8), statusCode: 200))
        }

        // I5: Headless pipe without TTY returns clean error before calling auth.getSession.
        var sessionCalled = false
        let checkClient = LastFMClient { _, body, _ in
            let s = String(data: body, encoding: .utf8) ?? ""
            if s.contains("auth.getSession") { sessionCalled = true }
            return .success(LastFMHTTPResponse(data: Data(#"{"token":"tok-abc"}"#.utf8), statusCode: 200))
        }
        let noTTY = ScrobbleAuth.perform(apiKey: "PUBKEY12345678", apiSecret: "SUPER_SECRET_1234",
                                         configStore: cfgStore, client: checkClient, promptApproval: { _ in false })
        XCTAssertEqual(noTTY.exit, 1)
        XCTAssertFalse(sessionCalled, "auth must not fire getSession when no interactive TTY could wait for approval")

        // Concurrent Discord disable during browser wait is preserved on auth merge!
        let authRes = ScrobbleAuth.perform(
            apiKey: "PUBKEY12345678", apiSecret: "SUPER_SECRET_1234",
            configStore: cfgStore, client: fakeClient,
            promptApproval: { _ in
                _ = ScrobbleDiscord.perform(mode: "off", clientID: nil, configStore: cfgStore)
                return true
            }
        )
        XCTAssertEqual(authRes.exit, 0)
        let saved = cfgStore.loadResult().effectiveConfig
        XCTAssertTrue(saved.isLastFMReady)
        XCTAssertFalse(saved.discordRPC)

        // Status never leaks secrets.
        for asJSON in [false, true] {
            let st = ScrobbleStatus.perform(configStore: cfgStore, queueStore: qStore, json: asJSON)
            XCTAssertEqual(st.exit, 0)
            XCTAssertFalse(st.text.contains("SUPER_SECRET_1234"))
            XCTAssertFalse(st.text.contains("SECRET_SESSION_1234"))
            XCTAssertTrue(st.text.contains("anthony"))
        }

        // I4: Hidden secret input MUST fail closed when not a TTY or when tcgetattr/tcsetattr fails (never echoed readLine).
        var readCalled = false
        XCTAssertEqual(
            readSecretLine(prompt: "Secret: ", isTTY: { false }, readInput: { readCalled = true; return "leak" }, writeOutput: { _ in }),
            .failure(.notATerminal)
        )
        XCTAssertFalse(readCalled)
        XCTAssertEqual(
            readSecretLine(prompt: "Secret: ", isTTY: { true }, getAttr: { _ in -1 }, readInput: { readCalled = true; return "leak" }, writeOutput: { _ in }),
            .failure(.terminalConfigFailed)
        )
        XCTAssertFalse(readCalled)
        XCTAssertEqual(
            readSecretLine(prompt: "Secret: ", isTTY: { true }, getAttr: { $0.pointee.c_lflag = UInt(ECHO); return 0 }, setAttr: { _ in -1 }, readInput: { readCalled = true; return "leak" }, writeOutput: { _ in }),
            .failure(.terminalConfigFailed)
        )
        XCTAssertFalse(readCalled)
        // Successful hidden entry disables ECHO, reads secret, and restores ECHO on exit.
        var flagHistory: [UInt] = []
        let okSecret = readSecretLine(
            prompt: "Secret: ",
            isTTY: { true },
            getAttr: { $0.pointee.c_lflag = UInt(ECHO); return 0 },
            setAttr: { flagHistory.append($0.pointee.c_lflag); return 0 },
            readInput: { "  MY_SECRET  " },
            writeOutput: { _ in }
        )
        XCTAssertEqual(okSecret, .success("MY_SECRET"))
        XCTAssertEqual(flagHistory.count, 2)
        XCTAssertEqual(flagHistory[0] & UInt(ECHO), 0, "ECHO must be cleared before reading")
        XCTAssertNotEqual(flagHistory[1] & UInt(ECHO), 0, "ECHO must be restored after reading")

        // Real controlling-TTY approval helper: piped stdin falls back to /dev/tty and returns false on missing/EOF.
        XCTAssertFalse(waitForBrowserApprovalConfirmation(isStdinTTY: { false }, readStdinLine: { "unused" }, readControllingTTYLine: { nil }))
        XCTAssertTrue(waitForBrowserApprovalConfirmation(isStdinTTY: { false }, readStdinLine: { nil }, readControllingTTYLine: { "\n" }))
        XCTAssertFalse(waitForBrowserApprovalConfirmation(isStdinTTY: { true }, readStdinLine: { nil }, readControllingTTYLine: { "\n" }))
    }

    // MARK: - Tripwire, Corrupt Queue, Account Isolation, Retry-After & Real Discord Protocol Edge Cases

    func testLiveLastFMClientRespectsExternalCallTripwire() {
        ExternalCallTripwire.shared.arm()
        defer { ExternalCallTripwire.shared.disarm() }
        let res = LastFMClient.live.fetchAuthToken(apiKey: "apikey12345678", apiSecret: "secret12345678")
        if case .failure = res {
            let calls = ExternalCallTripwire.shared.recorded
            XCTAssertEqual(calls.count, 1)
            if case .http(let method, let path) = calls.first {
                XCTAssertEqual(method, "POST")
                XCTAssertEqual(path, "https://ws.audioscrobbler.com/2.0/")
            } else {
                XCTFail("expected .http external call record, got \(calls)")
            }
        } else {
            XCTFail("LastFMClient.live must fail when ExternalCallTripwire is active")
        }
    }

    func testQueueCorruptPreservationSymmetricCapAccountIsolationRetryAfterAndAuthFailure() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("musictui-scrobble-qiso-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. Corrupt queue file (explicit 0600 so JSON decoding is actually exercised) is never overwritten.
        let corruptPath = dir.appendingPathComponent("corrupt-queue.json").path
        let rawCorrupt = Data("{not valid json!!!".utf8)
        try rawCorrupt.write(to: URL(fileURLWithPath: corruptPath))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: corruptPath)
        let corruptStore = ScrobbleQueueStore(path: corruptPath)
        if case .corrupt(let reason) = corruptStore.loadResult(now: now) {
            XCTAssertEqual(reason, "malformed queue JSON")
        } else {
            XCTFail("expected .corrupt queue load")
        }
        let sampleItem = PendingScrobble(track: "T", artist: "A", album: "", duration: 200, startedAt: Int(now.timeIntervalSince1970), accountID: "acctA")
        XCTAssertFalse(corruptStore.enqueue(sampleItem, now: now))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: corruptPath)), rawCorrupt,
                       "corrupt queue file must remain untouched")

        // 2. Account A vs Account B isolation + symmetric 512 KiB save cap.
        let isoStore = ScrobbleQueueStore(path: dir.appendingPathComponent("iso-queue.json").path)
        let cfgA = ScrobbleConfig(lastfmEnabled: true, lastfmAPIKey: "apikey11111111", lastfmAPISecret: "secret11111111",
                                  lastfmSessionKey: "sessionA1111111", lastfmUsername: "alice")
        let cfgB = ScrobbleConfig(lastfmEnabled: true, lastfmAPIKey: "apikey22222222", lastfmAPISecret: "secret22222222",
                                  lastfmSessionKey: "sessionB2222222", lastfmUsername: "bob")
        let itemA = PendingScrobble(track: "Alice Song", artist: "Artist", album: "", duration: 200,
                                    startedAt: Int(now.timeIntervalSince1970), accountID: cfgA.lastfmAccountID)
        let itemB = PendingScrobble(track: "Bob Song", artist: "Artist", album: "", duration: 200,
                                    startedAt: Int(now.timeIntervalSince1970) + 10, accountID: cfgB.lastfmAccountID)
        XCTAssertTrue(isoStore.enqueue([itemA, itemB], now: now))

        var bBodies: [String] = []
        let okClient = LastFMClient { _, body, _ in
            bBodies.append(String(data: body, encoding: .utf8) ?? "")
            return .success(LastFMHTTPResponse(data: Data(#"{"scrobbles":{"@attr":{"accepted":1,"ignored":0}}}"#.utf8), statusCode: 200))
        }
        let workerB = LastFMScrobbleWorker(config: cfgB, client: okClient, queueStore: isoStore, now: { now })
        workerB.flushOneBatch()
        XCTAssertEqual(bBodies.count, 1)
        XCTAssertTrue(bBodies[0].contains("Bob%20Song"))
        XCTAssertFalse(bBodies[0].contains("Alice%20Song"))
        XCTAssertEqual(isoStore.load(now: now), [itemA], "Account B must never drain or delete Account A's queued items")

        // 3. Shared Retry-After backoff suppresses both flushOneBatch and sendNowPlaying until window expires.
        var clock = now
        var retryCalls = 0
        let retryClient = LastFMClient { _, _, _ in
            retryCalls += 1
            return .success(LastFMHTTPResponse(data: Data(), statusCode: 429, retryAfterSeconds: 60))
        }
        let retryWorker = LastFMScrobbleWorker(config: cfgA, client: retryClient, queueStore: isoStore, now: { clock })
        retryWorker.flushOneBatch()
        XCTAssertEqual(retryCalls, 1)
        retryWorker.sendNowPlaying(ScrobbleTrack(track: "NP", artist: "Artist", album: "", duration: 200))
        retryWorker.flushOneBatch()
        XCTAssertEqual(retryCalls, 1, "Retry-After backoff must suppress both Now Playing and scrobble retries")
        clock = clock.addingTimeInterval(61)
        retryWorker.flushOneBatch()
        XCTAssertEqual(retryCalls, 2)

        // 4. Auth failure (error 9) keeps queueing new plays offline and aborts error-6 isolation immediately.
        var authCalls = 0
        let authClient = LastFMClient { _, _, _ in
            authCalls += 1
            if authCalls == 1 {
                return .success(LastFMHTTPResponse(data: Data(#"{"error":6,"message":"Invalid params"}"#.utf8), statusCode: 200))
            }
            return .success(LastFMHTTPResponse(data: Data(#"{"error":9,"message":"Invalid session"}"#.utf8), statusCode: 200))
        }
        let extraItemA = PendingScrobble(track: "Alice Song 2", artist: "Artist", album: "", duration: 200,
                                         startedAt: Int(now.timeIntervalSince1970) + 20, accountID: cfgA.lastfmAccountID)
        XCTAssertTrue(isoStore.enqueue(extraItemA, now: now))
        let authWorker = LastFMScrobbleWorker(config: cfgA, client: authClient, queueStore: isoStore, now: { now })
        authWorker.flushOneBatch()
        XCTAssertEqual(authCalls, 2, "error 9 during isolation must abort immediately (not submit remaining items)")
        let offlineItemA = PendingScrobble(track: "Offline After Auth Fail", artist: "Artist", album: "", duration: 200,
                                           startedAt: Int(now.timeIntervalSince1970) + 30, accountID: cfgA.lastfmAccountID)
        XCTAssertTrue(authWorker.persistScrobble(offlineItemA, at: now))
        XCTAssertTrue(isoStore.load(now: now).contains(offlineItemA),
                      "auth failure must still persist new scrobbles offline for delivery after re-auth")

        // 5. Symmetric 512 KiB save cap keeps file readable by loadResult().
        let bigStore = ScrobbleQueueStore(path: dir.appendingPathComponent("cap-queue.json").path)
        let pad = String(repeating: "A", count: 8000)
        let many = (0..<80).map { i in
            PendingScrobble(track: "\(pad)-\(i)", artist: "Artist", album: "Album", duration: 200,
                            startedAt: Int(now.timeIntervalSince1970) + i, accountID: cfgA.lastfmAccountID)
        }
        XCTAssertTrue(bigStore.enqueue(many, now: now))
        let fileSize = (try FileManager.default.attributesOfItem(atPath: bigStore.path)[.size] as? NSNumber)?.intValue ?? 0
        XCTAssertLessThanOrEqual(fileSize, maxScrobbleQueueBytes)
        if case .loaded(let loaded) = bigStore.loadResult(now: now) {
            XCTAssertFalse(loaded.isEmpty)
        } else {
            XCTFail("capped queue file must remain readable")
        }
    }

    func testRealDiscordHandshakeErrorPingPongWrongNonceAndCommandError() throws {
        let shortDir = "/tmp/mt-rpc-proto-\(String(UUID().uuidString.prefix(8)))"
        try FileManager.default.createDirectory(atPath: shortDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: shortDir) }
        let sockPath = "\(shortDir)/discord-ipc-0"

        let sfd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(sfd, 0)
        defer { Darwin.close(sfd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(sockPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in bytes.enumerated() { buf[i] = b }
        }
        let len = socklen_t(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + bytes.count + 1)
        XCTAssertEqual(withUnsafePointer(to: &addr) { p in p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(sfd, $0, len) } }, 0)
        XCTAssertEqual(Darwin.listen(sfd, 4), 0)

        func readPkt(_ fd: Int32) -> DiscordIPCPacket? {
            func readN(_ n: Int) -> Data? {
                var buf = [UInt8](repeating: 0, count: n); var off = 0
                while off < n {
                    let r = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!.advanced(by: off), n - off) }
                    if r <= 0 { return nil }
                    off += r
                }
                return Data(buf)
            }
            guard let hdr = readN(8) else { return nil }
            let op = hdr.withUnsafeBytes { p -> UInt32 in var v: UInt32 = 0; memcpy(&v, p.baseAddress!, 4); return UInt32(littleEndian: v) }
            let ln = hdr.withUnsafeBytes { p -> UInt32 in var v: UInt32 = 0; memcpy(&v, p.baseAddress!.advanced(by: 4), 4); return UInt32(littleEndian: v) }
            guard let code = DiscordIPCOpcode(rawValue: op), let body = readN(Int(ln)) else { return nil }
            return DiscordIPCPacket(opcode: code, payload: body)
        }
        func writePkt(_ fd: Int32, _ pkt: DiscordIPCPacket) {
            if let d = pkt.encode() { _ = d.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, d.count) } }
        }

        let lock = NSLock()
        var sawPong = false
        let done = XCTestExpectation(description: "protocol server done")
        DispatchQueue.global().async {
            defer { done.fulfill() }
            // Client 1: Handshake receives ERROR -> connect() must fail.
            let c1 = Darwin.accept(sfd, nil, nil)
            if c1 >= 0 {
                _ = readPkt(c1)
                writePkt(c1, DiscordIPCPacket(opcode: .frame, payload: Data(#"{"evt":"ERROR","data":{"code":4000}}"#.utf8)))
                Darwin.close(c1)
            }
            // Client 2: Handshake READY, cmd1 gets PING + wrong nonce + matching OK, cmd2 gets matching ERROR.
            let c2 = Darwin.accept(sfd, nil, nil)
            if c2 >= 0 {
                _ = readPkt(c2)
                writePkt(c2, DiscordIPCPacket(opcode: .frame, payload: Data(#"{"evt":"READY"}"#.utf8)))
                if let cmd1 = readPkt(c2),
                   let obj = try? JSONSerialization.jsonObject(with: cmd1.payload) as? [String: Any],
                   let nonce = obj["nonce"] as? String {
                    // Send PING, expect PONG!
                    writePkt(c2, DiscordIPCPacket(opcode: .ping, payload: Data("hi".utf8)))
                    if let pong = readPkt(c2), pong.opcode == .pong, pong.payload == Data("hi".utf8) {
                        lock.withLock { sawPong = true }
                    }
                    // Send unrelated nonce first, then matching OK.
                    writePkt(c2, DiscordIPCPacket(opcode: .frame, payload: Data(#"{"cmd":"SET_ACTIVITY","nonce":"other-nonce"}"#.utf8)))
                    writePkt(c2, DiscordIPCPacket(opcode: .frame, payload: Data(#"{"cmd":"SET_ACTIVITY","nonce":"\#(nonce)"}"#.utf8)))
                }
                if let cmd2 = readPkt(c2),
                   let obj = try? JSONSerialization.jsonObject(with: cmd2.payload) as? [String: Any],
                   let nonce = obj["nonce"] as? String {
                    writePkt(c2, DiscordIPCPacket(opcode: .frame, payload: Data(#"{"cmd":"SET_ACTIVITY","evt":"ERROR","nonce":"\#(nonce)"}"#.utf8)))
                }
                _ = readPkt(c2) // CLOSE
                Darwin.close(c2)
            }
        }

        let transport = UnixDiscordIPCTransport(socketPathsProvider: { [sockPath] })
        XCTAssertFalse(transport.connect(clientID: "123456789012345678"), "handshake ERROR must fail connect()")
        XCTAssertFalse(transport.isConnected)

        XCTAssertTrue(transport.connect(clientID: "123456789012345678"))
        let p1 = try XCTUnwrap(buildDiscordSetActivityPayload(pid: 1, track: "Song 1", artist: "Art", album: "", startTimestamp: 1, endTimestamp: 2, nonce: "n1"))
        XCTAssertTrue(transport.sendCommand(payload: p1, expectedNonce: "n1"))
        XCTAssertTrue(lock.withLock { sawPong }, "transport must reply PONG to intervening PING")

        let p2 = try XCTUnwrap(buildDiscordSetActivityPayload(pid: 1, track: "Song 2", artist: "Art", album: "", startTimestamp: 1, endTimestamp: 2, nonce: "n2"))
        XCTAssertFalse(transport.sendCommand(payload: p2, expectedNonce: "n2"), "matching nonce with evt=ERROR must return false")
        XCTAssertTrue(transport.isConnected, "command-level ERROR must keep socket connected")
        transport.disconnect()
        wait(for: [done], timeout: 3.0)
    }

    // MARK: - Round 3 Regressions: B1 Blocked Handshake Revocation, I1 Stale Isolation, I2 Blocked Drain, I3 Pacing

    func testDiscordBlockedHandshakeRevocationOnLiveOptOutAndShutdown() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("musictui-scrobble-r3b1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cfgStore = ScrobbleConfigStore(path: dir.appendingPathComponent("scrobble.json").path)
        let cfg = ScrobbleConfig(discordRPC: true, discordClientID: "123456789012345678")
        try cfgStore.save(cfg)

        // Case 1: Live opt-out while connect() handshake is in flight -> ZERO SET_ACTIVITY publications!
        let entered1 = DispatchSemaphore(value: 0)
        let release1 = DispatchSemaphore(value: 0)
        let t1 = MockDiscordTransport()
        t1.onConnectBlock = {
            entered1.signal()
            _ = release1.wait(timeout: .now() + 2.0)
        }
        let (loaded1, fp1) = cfgStore.loadWithFingerprint()
        let i1 = PlaybackIntegrations(config: loaded1.effectiveConfig, configStore: cfgStore,
                                      initialFingerprint: fp1, discordTransport: t1)
        i1.observe(.active(NowPlayingState(track: "Secret Track", artist: "Artist", album: "", duration: 200, position: 5, state: "playing")))
        XCTAssertEqual(entered1.wait(timeout: .now() + 2.0), .success)

        // User opts out while handshake is blocked; next poll notices revocation and bumps discordGeneration.
        XCTAssertEqual(ScrobbleDiscord.perform(mode: "off", clientID: nil, configStore: cfgStore).exit, 0)
        i1.observe(.active(NowPlayingState(track: "Secret Track", artist: "Artist", album: "", duration: 200, position: 6, state: "playing")))

        // Release handshake -> connect() finishes, MUST NOT send SET_ACTIVITY!
        release1.signal()
        i1.waitUntilIdle()
        XCTAssertEqual(t1.lock.withLock { t1.commands.count }, 0, "live opt-out during handshake must publish ZERO activities (B1)")
        XCTAssertFalse(t1.lock.withLock { t1.isConnected }, "queued updateConfig() must disconnect after aborted handshake")
        i1.stop()

        // Case 2: stop() while connect() handshake is in flight -> ZERO SET_ACTIVITY publications!
        try cfgStore.save(cfg)
        let entered2 = DispatchSemaphore(value: 0)
        let release2 = DispatchSemaphore(value: 0)
        let t2 = MockDiscordTransport()
        t2.onConnectBlock = {
            entered2.signal()
            _ = release2.wait(timeout: .now() + 2.0)
        }
        let (loaded2, fp2) = cfgStore.loadWithFingerprint()
        let i2 = PlaybackIntegrations(config: loaded2.effectiveConfig, configStore: cfgStore,
                                      initialFingerprint: fp2, discordTransport: t2)
        i2.observe(.active(NowPlayingState(track: "Shutdown Track", artist: "Artist", album: "", duration: 200, position: 5, state: "playing")))
        XCTAssertEqual(entered2.wait(timeout: .now() + 2.0), .success)

        let stopDone = XCTestExpectation(description: "stop completed")
        DispatchQueue.global().async {
            i2.stop(timeout: 1.5)
            stopDone.fulfill()
        }
        // Deterministic state barrier: wait until stop() has set stopped=true and bumped discordGeneration.
        let barrierDeadline = Date().addingTimeInterval(1.0)
        while i2.isEnabled && Date() < barrierDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.002))
        }
        XCTAssertFalse(i2.isEnabled)
        release2.signal()
        wait(for: [stopDone], timeout: 2.0)
        i2.waitUntilIdle()
        XCTAssertEqual(t2.lock.withLock { t2.commands.count }, 0, "shutdown during handshake must publish ZERO activities (B1)")
    }

    func testStaleIsolationAuthErrorNeverTaintsNewAccountAndPacingBoundsBatchAndBlockedDrainShutdown() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("musictui-scrobble-r3i123-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let cfgA = ScrobbleConfig(lastfmEnabled: true, lastfmAPIKey: "apikey11111111", lastfmAPISecret: "secret11111111",
                                  lastfmSessionKey: "sessionA1111111", lastfmUsername: "alice")
        let cfgB = ScrobbleConfig(lastfmEnabled: true, lastfmAPIKey: "apikey22222222", lastfmAPISecret: "secret22222222",
                                  lastfmSessionKey: "sessionB2222222", lastfmUsername: "bob")

        // I1: In-flight isolation item returning error 9 after account switch to B MUST NOT taint B!
        let qStore1 = ScrobbleQueueStore(path: dir.appendingPathComponent("q1.json").path)
        XCTAssertTrue(qStore1.enqueue([
            PendingScrobble(track: "A1", artist: "Art", album: "", duration: 200, startedAt: Int(now.timeIntervalSince1970), accountID: cfgA.lastfmAccountID),
            PendingScrobble(track: "A2", artist: "Art", album: "", duration: 200, startedAt: Int(now.timeIntervalSince1970) + 10, accountID: cfgA.lastfmAccountID),
            PendingScrobble(track: "B1", artist: "Art", album: "", duration: 200, startedAt: Int(now.timeIntervalSince1970) + 20, accountID: cfgB.lastfmAccountID),
        ], now: now))

        let enteredIso = DispatchSemaphore(value: 0)
        let releaseIso = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var callNum = 0
        let isoAuthClient = LastFMClient { _, body, _ in
            let s = String(data: body, encoding: .utf8) ?? ""
            lock.lock(); callNum += 1; let n = callNum; lock.unlock()
            if n == 1 {
                return .success(LastFMHTTPResponse(data: Data(#"{"error":6,"message":"Invalid params"}"#.utf8), statusCode: 200))
            }
            if n == 2 {
                enteredIso.signal()
                _ = releaseIso.wait(timeout: .now() + 2.0)
                // Stale Account A isolated item returns error 9 AFTER switch to B!
                return .success(LastFMHTTPResponse(data: Data(#"{"error":9,"message":"Invalid session"}"#.utf8), statusCode: 200))
            }
            if s.contains("sessionB2222222") {
                return .success(LastFMHTTPResponse(data: Data(#"{"scrobbles":{"@attr":{"accepted":1,"ignored":0}}}"#.utf8), statusCode: 200))
            }
            return .failure(NSError(domain: "test", code: -1))
        }
        let w = LastFMScrobbleWorker(config: cfgA, client: isoAuthClient, queueStore: qStore1, now: { now })
        let aDone = XCTestExpectation(description: "A flush done")
        DispatchQueue.global().async { w.flushOneBatch(expectedGeneration: 0); aDone.fulfill() }
        XCTAssertEqual(enteredIso.wait(timeout: .now() + 2.0), .success)
        w.updateConfig(cfgB, generation: 1)
        releaseIso.signal()
        wait(for: [aDone], timeout: 2.0)

        XCTAssertFalse(w.isAuthFailed, "stale Account A error 9 must never mark Account B authFailed (I1)")
        w.flushOneBatch(expectedGeneration: 1)
        XCTAssertFalse(qStore1.load(now: now).contains(where: { $0.track == "B1" }),
                       "Account B must immediately deliver its own scrobble unaffected by A's stale error 9")

        // I3: Error-6 isolation is paced to <= maxIsolationItemsPerCycle (5) per delivery cycle!
        let qStore2 = ScrobbleQueueStore(path: dir.appendingPathComponent("q2.json").path)
        let tenItems = (0..<10).map { i in
            PendingScrobble(track: "Item \(i)", artist: "Art", album: "", duration: 200,
                            startedAt: Int(now.timeIntervalSince1970) + i * 10, accountID: cfgA.lastfmAccountID)
        }
        XCTAssertTrue(qStore2.enqueue(tenItems, now: now))
        var pacedCalls = 0
        let pacedClient = LastFMClient { _, _, _ in
            pacedCalls += 1
            if pacedCalls == 1 {
                return .success(LastFMHTTPResponse(data: Data(#"{"error":6,"message":"Invalid params"}"#.utf8), statusCode: 200))
            }
            return .success(LastFMHTTPResponse(data: Data(#"{"scrobbles":{"@attr":{"accepted":1,"ignored":0}}}"#.utf8), statusCode: 200))
        }
        let pacedWorker = LastFMScrobbleWorker(config: cfgA, client: pacedClient, queueStore: qStore2, now: { now })
        pacedWorker.flushOneBatch()
        XCTAssertEqual(pacedCalls, 1 + maxIsolationItemsPerCycle,
                       "single delivery cycle must pace isolation to at most \(maxIsolationItemsPerCycle) items (I3)")
        XCTAssertEqual(qStore2.load(now: now).count, 10 - maxIsolationItemsPerCycle)

        // I2: Shutdown stays bounded EVEN WHEN a background drain already holds `bufferDrainGate`!
        let qStore3 = ScrobbleQueueStore(path: dir.appendingPathComponent("q3.json").path)
        let lockPath3 = dir.appendingPathComponent(".q3.json.lock").path
        let extFD = open(lockPath3, O_RDWR | O_CREAT, 0o600)
        XCTAssertGreaterThanOrEqual(extFD, 0)
        XCTAssertEqual(flock(extFD, LOCK_EX), 0)
        defer { _ = flock(extFD, LOCK_UN); Darwin.close(extFD) }

        let bgWorker = LastFMScrobbleWorker(config: cfgA, client: pacedClient, queueStore: qStore3, now: { now })
        let bgAcquiredGate = DispatchSemaphore(value: 0)
        bgWorker.onBufferDrainAcquired = {
            bgWorker.onBufferDrainAcquired = nil
            bgAcquiredGate.signal()
        }
        let bgDone = XCTestExpectation(description: "bg drain done")
        DispatchQueue.global().async {
            // Blocks holding bufferDrainGate while waiting 1.2s on external flock!
            _ = bgWorker.persistScrobble(tenItems[0], at: now, lockTimeoutSeconds: 1.2)
            bgDone.fulfill()
        }
        XCTAssertEqual(bgAcquiredGate.wait(timeout: .now() + 1.0), .success)
        let tStart = Date()
        let drained = bgWorker.drainUnpersistedBuffer(at: now, lockTimeoutSeconds: 0.2)
        let waitElapsed = Date().timeIntervalSince(tStart)
        XCTAssertFalse(drained)
        XCTAssertLessThan(waitElapsed, 0.5, "bufferDrainGate must strictly obey caller's lockTimeoutSeconds (I2)")
        wait(for: [bgDone], timeout: 2.5)
    }

    // MARK: - Round 4 Regressions: Discord-Only Toggle Isolation (I1), Live Parent Dir Permissions (I2), Backoff Buffer Recovery (I3)

    func testDiscordTogglePreservesLastFMCooldownParentDirLiveInvalidationAndBackoffBufferRecovery() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("musictui-scrobble-r4-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }

        let cfgStore = ScrobbleConfigStore(path: dir.appendingPathComponent("scrobble.json").path)
        let qStore = ScrobbleQueueStore(path: dir.appendingPathComponent("queue.json").path)
        let cfg = ScrobbleConfig(
            lastfmEnabled: true, lastfmAPIKey: "apikey11111111", lastfmAPISecret: "secret11111111",
            lastfmSessionKey: "sessionA1111111", lastfmUsername: "alice",
            discordRPC: true, discordClientID: "123456789012345678"
        )
        try cfgStore.save(cfg)

        // I1: Block Last.fm HTTP, toggle Discord OFF alone, release 429 (Retry-After: 300) ->
        // Last.fm generation did NOT change, so 429 cooldown MUST remain effective!
        let lock = NSLock()
        var lfmCalls = 0
        let entered429 = DispatchSemaphore(value: 0)
        let release429 = DispatchSemaphore(value: 0)
        let client = LastFMClient { _, _, _ in
            lock.lock(); lfmCalls += 1; let n = lfmCalls; lock.unlock()
            if n == 1 {
                entered429.signal()
                _ = release429.wait(timeout: .now() + 2.0)
                return .success(LastFMHTTPResponse(data: Data(), statusCode: 429, retryAfterSeconds: 300))
            }
            return .success(LastFMHTTPResponse(data: Data(#"{"nowplaying":{}}"#.utf8), statusCode: 200))
        }
        let discord = MockDiscordTransport()
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let (loaded, fp) = cfgStore.loadWithFingerprint()
        let integrations = PlaybackIntegrations(
            config: loaded.effectiveConfig, configStore: cfgStore, initialFingerprint: fp,
            lastFMClient: client, queueStore: qStore, discordTransport: discord, now: { now }
        )

        integrations.observe(.active(NowPlayingState(track: "Track 1", artist: "Art", album: "", duration: 200, position: 0, state: "playing")))
        XCTAssertEqual(entered429.wait(timeout: .now() + 2.0), .success)

        // Disable Discord ONLY while Last.fm HTTP is in flight.
        XCTAssertEqual(ScrobbleDiscord.perform(mode: "off", clientID: nil, configStore: cfgStore).exit, 0)
        now = now.addingTimeInterval(1)
        integrations.observe(.active(NowPlayingState(track: "Track 1", artist: "Art", album: "", duration: 200, position: 1, state: "playing")))

        // Release Last.fm 429 -> must apply 300s cooldown!
        release429.signal()
        integrations.waitUntilIdle()

        // Next Last.fm tick 5s later must be suppressed by the 300s cooldown (still only 1 HTTP call!).
        now = now.addingTimeInterval(5)
        integrations.observe(.active(NowPlayingState(track: "Track 2", artist: "Art", album: "", duration: 200, position: 0, state: "playing")))
        integrations.waitUntilIdle()
        XCTAssertEqual(lock.withLock { lfmCalls }, 1, "Discord-only toggle must not invalidate Last.fm 429 cooldown (I1)")

        // I2: Live parent directory chmod 0775 immediately disables both integrations; chmod 0700 recovers!
        try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: dir.path)
        now = now.addingTimeInterval(5)
        integrations.observe(.active(NowPlayingState(track: "Track 3", artist: "Art", album: "", duration: 200, position: 0, state: "playing")))
        integrations.waitUntilIdle()
        XCTAssertFalse(integrations.isEnabled, "group-writable parent dir (0775) must immediately disable live integrations (I2)")

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        now = now.addingTimeInterval(5)
        integrations.observe(.active(NowPlayingState(track: "Track 4", artist: "Art", album: "", duration: 200, position: 0, state: "playing")))
        integrations.waitUntilIdle()
        XCTAssertTrue(integrations.isEnabled, "restoring 0700 parent dir must recover live integrations (I2)")
        integrations.stop()

        // I3: Enqueue failure during HTTP 429 backoff recovers to disk on next flushOneBatch() with ZERO extra HTTP!
        let qStore2 = ScrobbleQueueStore(path: dir.appendingPathComponent("q-backoff.json").path)
        let lockPath2 = dir.appendingPathComponent(".q-backoff.json.lock").path
        var backoffCalls = 0
        let backoffClient = LastFMClient { _, _, _ in
            backoffCalls += 1
            return .success(LastFMHTTPResponse(data: Data(), statusCode: 429, retryAfterSeconds: 3600))
        }
        let w = LastFMScrobbleWorker(config: cfg, client: backoffClient, queueStore: qStore2, now: { now })
        // Put worker into 3600s HTTP 429 backoff via Now Playing.
        w.sendNowPlaying(ScrobbleTrack(track: "Seed", artist: "Art", album: "", duration: 200))
        XCTAssertEqual(backoffCalls, 1)

        // Hold external queue lock so immediate persistScrobble buffers in memory.
        let extFD = open(lockPath2, O_RDWR | O_CREAT, 0o600)
        XCTAssertGreaterThanOrEqual(extFD, 0)
        XCTAssertEqual(flock(extFD, LOCK_EX), 0)
        let bufferedItem = PendingScrobble(track: "Recovered Track", artist: "Art", album: "", duration: 200,
                                           startedAt: Int(now.timeIntervalSince1970), accountID: cfg.lastfmAccountID)
        XCTAssertFalse(w.persistScrobble(bufferedItem, at: now, lockTimeoutSeconds: 0.05))
        XCTAssertTrue(qStore2.load(now: now).isEmpty)

        // Release external lock -> next flushOneBatch() drains bufferedItem to disk with ZERO additional HTTP!
        _ = flock(extFD, LOCK_UN)
        Darwin.close(extFD)
        w.flushOneBatch()
        XCTAssertEqual(backoffCalls, 1, "buffer recovery during backoff must make ZERO extra HTTP requests (I3)")
        XCTAssertEqual(qStore2.load(now: now), [bufferedItem],
                       "buffered offline scrobble must recover to disk during HTTP backoff (I3)")

        // Round 5 edge case: buffered play + live Last.fm opt-out + lock release + stop() MUST NOT write queue to disk!
        let cfgStore3 = ScrobbleConfigStore(path: dir.appendingPathComponent("scrobble-r5.json").path)
        let qStore3 = ScrobbleQueueStore(path: dir.appendingPathComponent("queue-r5.json").path)
        let lockPath3 = dir.appendingPathComponent(".queue-r5.json.lock").path
        try cfgStore3.save(cfg)

        let extFD3 = open(lockPath3, O_RDWR | O_CREAT, 0o600)
        XCTAssertGreaterThanOrEqual(extFD3, 0)
        XCTAssertEqual(flock(extFD3, LOCK_EX), 0)
        var clock3 = Date(timeIntervalSince1970: 1_700_020_000)
        let noopClient = LastFMClient { _, _, _ in .failure(NSError(domain: "test", code: -1009)) }
        let (loaded3, fp3) = cfgStore3.loadWithFingerprint()
        let i3 = PlaybackIntegrations(
            config: loaded3.effectiveConfig, configStore: cfgStore3, initialFingerprint: fp3,
            lastFMClient: noopClient, queueStore: qStore3, discordTransport: MockDiscordTransport(), now: { clock3 }
        )
        // Drive an eligible scrobble while `.queue-r5.json.lock` is held -> enters unpersistedBuffer, not on disk.
        i3.observe(.active(NowPlayingState(track: "Buffered Track", artist: "Art", album: "", duration: 100, position: 0, state: "playing")))
        for sec in 1...51 {
            clock3 = clock3.addingTimeInterval(1)
            i3.observe(.active(NowPlayingState(track: "Buffered Track", artist: "Art", album: "", duration: 100, position: sec, state: "playing")))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: qStore3.path))

        // Disable Last.fm, observe the disablement, release lock, then stop() -> queue file MUST stay absent!
        XCTAssertEqual(ScrobbleOff.perform(configStore: cfgStore3, includeDiscord: true).exit, 0)
        clock3 = clock3.addingTimeInterval(1)
        i3.observe(.active(NowPlayingState(track: "Buffered Track", artist: "Art", album: "", duration: 100, position: 52, state: "playing")))
        i3.waitUntilIdle()
        XCTAssertFalse(i3.isEnabled)

        _ = flock(extFD3, LOCK_UN)
        Darwin.close(extFD3)
        i3.stop(timeout: 1.0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: qStore3.path),
                       "stop() must not drain unpersistedBuffer to disk after Last.fm was disabled")
    }
}
