// tools/music/Tests/MusicTests/LiveFeedbackPolishTests.swift
//
// Comprehensive regression and unit coverage for live-testing polish:
// 1. Playlists view album art (private 0700 session dir, SHA-256 content keys,
//    dedicated coalescing worker, transient retry vs confirmed missing, per-track
//    AppleScript try, and Bridge hero cover staying visible in tracks).
// 2. Radio view (Enter-only playback, background `open -g`, Personal/Live API
//    failures isolated from Favorites, input-capture precedence, search generation
//    cancellation across tab switches and Esc).
// 3. On-device DJ upgrades (directional genre matching across plain/era/mood,
//    residual era-genre recovery + conversational pure-era & bare-negation guards,
//    plain `genreMix`, and local + Companion `albumMix` with exact title/artist
//    identity, control-char sanitization, distinct-album coverage & picker fence).
import XCTest
#if canImport(FoundationModels)
import FoundationModels
#endif
@testable import music

private final class PolishScriptedBackend: DJModelBackend, @unchecked Sendable {
    var result: Result<DJRawCard, DJBackendError>
    init(_ card: DJRawCard) { self.result = .success(card) }
    func currentAvailability() -> DJUnavailable? { nil }
    func classify(_ prompt: String) async throws -> DJRawCard { try result.get() }
}

private final class PolishFixedReader: DJReader, @unchecked Sendable {
    let reading: DJReading
    init(_ reading: DJReading) { self.reading = reading }
    func read(_ prompt: String) async -> DJReading { reading }
}

private struct PolishIdentityShuffle: DJShuffling {
    func shuffled<T>(_ items: [T]) -> [T] { items }
}

private final class PolishRecordingOpener: Opener {
    var opened: [String] = []
    func open(_ url: String) throws { opened.append(url) }
}

private final class PolishFakeCatalogue: DJCatalogue {
    var albumsByArtist: [String: Result<ArtistAlbums, Error>] = [:]
    var tracksByAlbum: [String: Result<[DiscoverItem], Error>] = [:]
    var searchByTerm: [String: CatalogueSearchResults] = [:]
    var browseCalls: [String] = []

    func browseCatalogue(term: String, limit: Int) throws -> CatalogueSearchResults {
        browseCalls.append(term)
        return searchByTerm[term] ?? CatalogueSearchResults(artists: [], albums: [], songs: [],
                                                            artistsServed: true, artistsNote: nil)
    }

    func artistAlbums(artistID: String, limit: Int) throws -> ArtistAlbums {
        guard let res = albumsByArtist[artistID] else { return ArtistAlbums(albums: [], more: false) }
        return try res.get()
    }

    func containerTracks(for item: DiscoverItem) throws -> [DiscoverItem] {
        guard let res = tracksByAlbum[item.id] else { return [] }
        return try res.get()
    }
}

final class LiveFeedbackPolishTests: XCTestCase {

    private let frame = shellLayout(width: 110, height: 30)
    private let idle = NowPlayingSnapshot(outcome: .stopped, history: [], surrounding: [])
    private let fs = "\u{1F}"
    private let rs = "\u{1E}"

    private func pid(_ n: Int) -> String { String(format: "%016X", n) }

    private func artistHit(_ id: String, _ name: String) -> CatalogueHit {
        CatalogueHit(kind: .artist, id: id, title: name, subtitle: nil, album: nil)
    }

    private func albumHit(_ id: String, _ title: String, _ artist: String?) -> CatalogueHit {
        CatalogueHit(kind: .album, id: id, title: title, subtitle: artist, album: nil)
    }

    private func trackItem(_ id: String, _ title: String, _ artist: String, available: Bool = true) -> DiscoverItem {
        DiscoverItem(id: id, name: title, subtitle: artist, url: nil, artworkURL: nil,
                     detail: .song,
                     length: available ? .milliseconds(180_000) : .null)
    }

    private func makeRouting(mode: PlaybackMode, accepted: Bool,
                             dataTransport: ((String, String) throws -> String)? = nil,
                             outputTransport: ((String, String) throws -> String)? = nil) -> RoutingCoordinator {
        let defaultTransport: (String, String) throws -> String = { _, _ in
            #"{"ok":true,"op":"slice.status","status":{"playback":"idle","contract":3,"authorization":"authorized","capabilities":["search.artist","slice.artistAlbums","slice.queue"]}}"#
        }
        let macData = dataTransport ?? defaultTransport
        let out = outputTransport ?? macData
        let dir = NSTemporaryDirectory() + "polish-route-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        let store = PlaybackModeStore(path: dir + "/mode.json")
        store.set(mode)
        let dataStore = DataProviderStore(path: dir + "/data.json")
        if accepted { _ = dataStore.accept() }
        return RoutingCoordinator(
            store: store,
            surface: .tui,
            dataStore: dataStore,
            makeSourceFor: { m in
                m.networkSourceID == nil
                    ? SourceAppClient(path: "/nonexistent-mac", transport: macData)
                    : SourceAppClient(path: "/nonexistent-ios", transport: out)
            },
            makeDataClient: { SourceAppClient(path: "/nonexistent-mac", transport: macData) },
            starter: NeverStartsMacSpanDAC()
        )
    }

    private func makeHost(routing: RoutingCoordinator, reader: DJReader,
                          runScript: @escaping (String, TimeInterval) throws -> String = { _, _ in "" },
                          playedQueues: NSMutableArray? = nil) -> (host: DJHost, status: StatusStore, actions: ActionRunner, queue: AppQueueStore) {
        let status = StatusStore()
        let actions = ActionRunner(status: status)
        let appQueue = AppQueueStore()
        var seams = DJSeams()
        seams.reader = reader
        seams.runScript = runScript
        seams.appQueue = appQueue
        seams.playFirst = { q in playedQueues?.add(q); return true }
        seams.shuffler = PolishIdentityShuffle()
        let host = DJHost(routing: routing, status: status, actions: actions, seams: seams)
        return (host, status, actions, appQueue)
    }

    private func drain(_ actions: ActionRunner, timeout: TimeInterval = 2.0) {
        let done = expectation(description: "drain actions")
        actions.run("fence") { done.fulfill() }
        wait(for: [done], timeout: timeout)
    }

    private func askAndWait(_ host: DJHost, _ prompt: String, timeout: TimeInterval = 3.0,
                            file: StaticString = #filePath, line: UInt = #line) {
        for ch in prompt { _ = host.handle(.char(ch)) }
        _ = host.handle(.enter)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            _ = host.tick()
            if !host.model.isRequestOut { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        _ = host.tick()
        XCTAssertFalse(host.model.isRequestOut, "DJ request did not reach a terminal stage for '\(prompt)'",
                       file: file, line: line)
    }

    // MARK: - 1. Playlists album art fallback, private temp dir, freshness, retries & Bridge hero

    func testPlaylistArtworkScriptEscapesNameWrapsPerTrackTryAndDistinguishesErrors() {
        let script = playlistArtworkScript(playlistName: #"Jazz "Late" \Night"#, path: "/tmp/pl.img")
        XCTAssertTrue(script.contains(#"playlist "Jazz \"Late\" \\Night""#))
        XCTAssertTrue(script.contains("set hadErr to false"))
        XCTAssertTrue(script.contains("repeat with i from 1 to n\n    try"))
        XCTAssertTrue(script.contains("set hadErr to true"))
        XCTAssertTrue(script.contains(#"if hadErr then return "ERR""#))
        XCTAssertTrue(script.contains("close access fileRef"))
        XCTAssertTrue(script.contains(#"return "OK""#))
    }

    func testPlaylistArtworkSessionDirIsPrivate0700UniqueAndSweptOnDeinit() throws {
        var dirPath = ""
        do {
            let sessionDir = try XCTUnwrap(PlaylistArtworkSessionDir())
            dirPath = sessionDir.path
            let attrs = try FileManager.default.attributesOfItem(atPath: dirPath)
            let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
            XCTAssertEqual(perms, 0o700, "Session temp directory must be owner-only 0700")
            let f1 = sessionDir.freshFilePath()
            let f2 = sessionDir.freshFilePath()
            XCTAssertNotEqual(f1, f2, "Each extraction must use a unique destination filename")
            XCTAssertTrue(f1.hasPrefix(dirPath + "/"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dirPath),
                       "Session temp directory must be removed when session owner deinits")
    }

    func testExtractPlaylistArtworkUsesContentDerivedKeyAndDistinguishesMissingVsTransient() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("polish-extract-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }

        func makeStub(_ name: String, body: String) throws -> AppleScriptBackend {
            let path = dir + "/\(name).sh"
            try body.write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
            return AppleScriptBackend(executable: path)
        }

        // Cover 1 vs Cover 2 under the SAME playlist name must yield DIFFERENT cache keys (I1).
        let p1 = dir + "/a.dat"
        let b1 = try makeStub("c1", body: "#!/bin/sh\nprintf 'COVER-ONE-BYTES' > '\(p1)'\nprintf 'OK\\n'\n")
        let r1 = extractPlaylistArtwork(backend: b1, playlistName: "Late Night", to: p1, timeout: 2.0)

        let p2 = dir + "/b.dat"
        let b2 = try makeStub("c2", body: "#!/bin/sh\nprintf 'COVER-TWO-BYTES' > '\(p2)'\nprintf 'OK\\n'\n")
        let r2 = extractPlaylistArtwork(backend: b2, playlistName: "Late Night", to: p2, timeout: 2.0)

        guard case .found(let id1, _) = r1, case .found(let id2, _) = r2 else {
            return XCTFail("expected .found for both covers, got \(r1) and \(r2)")
        }
        XCTAssertNotEqual(id1, id2, "Updated playlist cover bytes must produce a new cache key")

        // Confirmed NONE -> .missing.
        let p3 = dir + "/c.dat"
        let bNone = try makeStub("none", body: "#!/bin/sh\nprintf 'NONE\\n'\n")
        XCTAssertEqual(extractPlaylistArtwork(backend: bNone, playlistName: "Empty", to: p3, timeout: 2.0), .missing)

        // Script-reported ERR (lookup/artwork/IO error) -> .transientFailure (I1).
        let pErr = dir + "/err.dat"
        let bErr = try makeStub("err", body: "#!/bin/sh\nprintf 'ERR\\n'\n")
        XCTAssertEqual(extractPlaylistArtwork(backend: bErr, playlistName: "MissingOrBusy", to: pErr, timeout: 2.0), .transientFailure)

        // Interpreter execution error -> .transientFailure.
        let p4 = dir + "/d.dat"
        let bFail = try makeStub("fail", body: "#!/bin/sh\nexit 1\n")
        XCTAssertEqual(extractPlaylistArtwork(backend: bFail, playlistName: "Busy", to: p4, timeout: 2.0), .transientFailure)
    }

    func testMusicAppPlaylistsWorkerUsesJobOwnedClosureAcrossEpochResetAndCancelsObsoletePending() throws {
        // B1 + I4: Hold extraction A across a Music.app -> Companion -> Music.app
        // transition with distinct source closures; prove surviving worker invokes
        // closure B (NOT stale closure A). Also prove moving to a cached row
        // cancels obsolete pending work!
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("polish-pl-b1-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }

        let coverFile = dir + "/cover.jpg"
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: URL(fileURLWithPath: coverFile))
        let coverURL = URL(fileURLWithPath: coverFile).absoluteString

        let lock = NSLock()
        let aEntered = DispatchSemaphore(value: 0)
        let aRelease = DispatchSemaphore(value: 0)
        var closureACalls: [String] = []
        var closureBCalls: [String] = []
        var useBridge = false

        let store = PlaybackModeStore(path: dir + "/mode.json")
        store.set(.musicApp)
        let routing = RoutingCoordinator(store: store, surface: .tui, makeSource: { SourceAppClient() })
        let sourcesA = PlaylistDataSources(
            onMeta: { _ in [:] }, onPreview: { _ in nil }, onTracks: { _ in nil }, onArtworkMap: nil,
            onPlaylistCover: { name in
                lock.lock(); closureACalls.append(name); lock.unlock()
                if name == "Alpha" {
                    aEntered.signal()
                    _ = aRelease.wait(timeout: .now() + 5)
                }
                return .found(id: "pl-a.emb", url: coverURL)
            }
        )
        let sourcesB = PlaylistDataSources(
            onMeta: { _ in [:] }, onPreview: { _ in nil }, onTracks: { _ in nil }, onArtworkMap: nil,
            onPlaylistCover: { name in
                lock.lock(); closureBCalls.append(name); lock.unlock()
                return .found(id: "pl-b.emb", url: coverURL)
            }
        )
        let pageJSON = #"{"ok":true,"op":"slice.libraryPlaylists","generation":1,"total":1,"items":[{"id":"pl1","title":"Bridge List","kind":"playlist"}],"next_cursor":null,"library_instance":"inst-A"}"#
        let wire = BridgeLibraryReadsWire(["slice.libraryPlaylists": [pageJSON]])
        let scene = PlaylistsScene(
            backend: AppleScriptBackend(executable: "/usr/bin/true"),
            routing: routing,
            playlists: ["Alpha", "Beta", "Gamma"],
            sources: sourcesA,
            appQueue: AppQueueStore(),
            status: StatusStore(),
            actions: ActionRunner(status: StatusStore()),
            kittyEnabled: false,
            metaCache: temporaryPlaylistMetaCache().cache,
            artwork: ArtworkStore(cacheDir: dir, render: { _, _, h in Array(repeating: "MARK", count: h) }),
            makeProvider: {
                useBridge
                    ? BridgeMusicProvider(control: SourceAppControl(
                        path: "/nonexistent", transport: wire.transport, libraryTransport: wire.transport))
                    : nil
            },
            loadMusicAppPlaylists: { .success(names: ["Beta"], subscription: []) },
            makeSources: { _ in sourcesB }
        )

        // 1) I4: Start extraction on Alpha (held), move to Beta (becomes pending),
        // then move back to Alpha (already in-flight) -> Beta pending must be cancelled!
        _ = scene.tick(snapshot: idle)
        XCTAssertEqual(aEntered.wait(timeout: .now() + 2.0), .success)
        _ = scene.handle(.down) // Beta -> pending
        _ = scene.tick(snapshot: idle)
        _ = scene.handle(.up)   // back to Alpha -> Beta must be cancelled
        _ = scene.tick(snapshot: idle)

        // 2) B1: While worker is STILL blocked in closure A, switch to Companion and back to Music.app!
        useBridge = true
        _ = scene.tick(snapshot: idle) // resets rail to Bridge (epoch +1)
        useBridge = false
        let reloadDeadline = Date().addingTimeInterval(2.0)
        while Date() < reloadDeadline {
            _ = scene.tick(snapshot: idle)
            if scene.render(frame: frame, snapshot: idle).contains("Beta") { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        // Tick once more so new Music.app epoch enqueues Beta using closure B while worker still holds A.
        _ = scene.tick(snapshot: idle)
        aRelease.signal()

        let bDeadline = Date().addingTimeInterval(2.0)
        while Date() < bDeadline {
            _ = scene.tick(snapshot: idle)
            lock.lock(); let bCount = closureBCalls.count; lock.unlock()
            if bCount >= 1 { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        lock.lock()
        XCTAssertEqual(closureACalls, ["Alpha"], "Obsolete closure A must NOT run Beta (cancelled by I4 and superseded by B1)")
        XCTAssertEqual(closureBCalls, ["Beta"], "New epoch's job must invoke closure B, not previous epoch's closure A")
        lock.unlock()
    }

    func testMusicAppPlaylistsSameEpochPendingCancellationDoesNotRunObsoleteRow() throws {
        // O1: Independently verify same-epoch pending cancellation WITHOUT any
        // provenance/epoch reset.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("polish-pl-o1-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }

        let coverFile = dir + "/cover.jpg"
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: URL(fileURLWithPath: coverFile))
        let coverURL = URL(fileURLWithPath: coverFile).absoluteString

        let lock = NSLock()
        let aEntered = DispatchSemaphore(value: 0)
        let aRelease = DispatchSemaphore(value: 0)
        var calls: [String] = []

        let store = PlaybackModeStore(path: dir + "/mode.json")
        store.set(.musicApp)
        let routing = RoutingCoordinator(store: store, surface: .tui, makeSource: { SourceAppClient() })
        let sources = PlaylistDataSources(
            onMeta: { _ in [:] }, onPreview: { _ in nil }, onTracks: { _ in nil }, onArtworkMap: nil,
            onPlaylistCover: { name in
                lock.lock(); calls.append(name); lock.unlock()
                if name == "Alpha" {
                    aEntered.signal()
                    _ = aRelease.wait(timeout: .now() + 5)
                }
                return .found(id: "pl-\(name).emb", url: coverURL)
            }
        )
        let scene = PlaylistsScene(
            backend: AppleScriptBackend(executable: "/usr/bin/true"),
            routing: routing,
            playlists: ["Alpha", "Beta"],
            sources: sources,
            appQueue: AppQueueStore(),
            status: StatusStore(),
            actions: ActionRunner(status: StatusStore()),
            kittyEnabled: false,
            metaCache: temporaryPlaylistMetaCache().cache,
            artwork: ArtworkStore(cacheDir: dir, render: { _, _, h in Array(repeating: "COVER_O1", count: h) })
        )

        // Start Alpha (held), move to Beta (pending), move back to Alpha (cancels Beta).
        _ = scene.tick(snapshot: idle)
        XCTAssertEqual(aEntered.wait(timeout: .now() + 2.0), .success)
        _ = scene.handle(.down)
        _ = scene.tick(snapshot: idle)
        _ = scene.handle(.up)
        _ = scene.tick(snapshot: idle)

        // Release Alpha in the SAME epoch — worker finishes Alpha and exits without running Beta.
        aRelease.signal()
        let deadline = Date().addingTimeInterval(2.0)
        var rendered = ""
        while Date() < deadline {
            _ = scene.tick(snapshot: idle)
            rendered = scene.render(frame: frame, snapshot: idle)
            if rendered.contains("COVER_O1") { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(rendered.contains("COVER_O1"))
        // Give the worker queue a few ticks to prove Beta is never dequeued.
        for _ in 0..<5 { _ = scene.tick(snapshot: idle); Thread.sleep(forTimeInterval: 0.01) }
        lock.lock()
        XCTAssertEqual(calls, ["Alpha"], "Cancelled pending Beta must never be invoked in the same epoch")
        lock.unlock()
    }

    func testMusicAppPlaylistsSceneLocalFallbackNegativeCacheAndTransientRetryRecovery() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("polish-pl-art-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }

        let coverFile = dir + "/local-pl.jpg"
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: URL(fileURLWithPath: coverFile))

        let modePath = dir + "/mode.json"
        let routing = RoutingCoordinator(store: PlaybackModeStore(path: modePath), surface: .tui,
                                         makeSource: { SourceAppClient() })
        let localKey = libraryEmbeddedCoverKey(albumID: "pl-1")
        let localURL = URL(fileURLWithPath: coverFile).absoluteString
        let coverMarker = "LOCALPLCOVER"
        let artwork = ArtworkStore(cacheDir: dir,
                                   render: { _, _, h in Array(repeating: coverMarker, count: h) })
        let lock = NSLock()
        var callCounts: [String: Int] = [:]
        var fakeTime = Date(timeIntervalSince1970: 1_000)

        let sources = PlaylistDataSources(
            onMeta: { _ in [:] },
            onPreview: { _ in nil },
            onTracks: { _ in nil },
            onArtworkMap: { [:] },
            onPlaylistCover: { name in
                lock.lock()
                let n = callCounts[name, default: 0] + 1
                callCounts[name] = n
                lock.unlock()
                if name == "No Art" { return .missing }
                // First call fails transiently; retry recovers with real cover!
                if name == "Flaky" && n == 1 { return .transientFailure }
                return .found(id: localKey, url: localURL)
            }
        )
        let status = StatusStore()
        let scene = PlaylistsScene(
            backend: AppleScriptBackend(executable: "/usr/bin/true"),
            routing: routing,
            playlists: ["Flaky", "No Art"],
            sources: sources,
            appQueue: AppQueueStore(),
            status: status,
            actions: ActionRunner(status: status),
            kittyEnabled: false,
            metaCache: temporaryPlaylistMetaCache().cache,
            artwork: artwork,
            now: { fakeTime }
        )

        // First attempt on "Flaky" returns .transientFailure.
        let deadline1 = Date().addingTimeInterval(2.0)
        while Date() < deadline1 {
            _ = scene.tick(snapshot: idle)
            lock.lock(); let c = callCounts["Flaky", default: 0]; lock.unlock()
            if c == 1 { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        // Drain inbox before backoff elapses; ticks within backoff must not re-fire.
        for _ in 0..<5 { _ = scene.tick(snapshot: idle); Thread.sleep(forTimeInterval: 0.01) }
        lock.lock(); XCTAssertEqual(callCounts["Flaky"], 1); lock.unlock()

        // Advance clock past 5s backoff -> retry succeeds and renders cover!
        fakeTime = fakeTime.addingTimeInterval(6.0)
        let deadline2 = Date().addingTimeInterval(2.0)
        var rendered = ""
        while Date() < deadline2 {
            _ = scene.tick(snapshot: idle)
            rendered = scene.render(frame: frame, snapshot: idle)
            if rendered.contains(coverMarker) { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(rendered.contains(coverMarker),
                      "Transient artwork failure should recover after backoff and render cover")
        lock.lock(); XCTAssertEqual(callCounts["Flaky"], 2); lock.unlock()

        // Move to "No Art" -> confirmed .missing caches negatively across repeated ticks.
        _ = scene.handle(.down)
        let deadline3 = Date().addingTimeInterval(2.0)
        while Date() < deadline3 {
            _ = scene.tick(snapshot: idle)
            lock.lock(); let c = callCounts["No Art", default: 0]; lock.unlock()
            if c == 1 { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        fakeTime = fakeTime.addingTimeInterval(30.0)
        for _ in 0..<10 { _ = scene.tick(snapshot: idle); Thread.sleep(forTimeInterval: 0.01) }
        lock.lock(); XCTAssertEqual(callCounts["No Art"], 1, "Confirmed .missing must stay negative-cached"); lock.unlock()
    }

    func testBridgePlaylistsHeroKeepsFetchedCoverVisibleWhileDrilledIntoTracksWithoutNewFetch() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("polish-bridge-pl-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }

        let clock = LibraryCoverFetcherTests.Clock()
        let lanes = LibraryCoverFetcherTests.Lanes()
        let spandac = LibraryCoverFetcherTests.FakeSpanDAC(clock: clock)
        spandac.covers["playlist|pl1"] = LibraryCoverFetcherTests.payload(40_000)

        let wide = shellLayout(width: 138, height: 30)
        let pageJSON = """
        {"ok":true,"op":"slice.libraryPlaylists","generation":1,"total":1,"stale":false,"refreshing":false,
         "items":[{"id":"pl1","title":"Road Trip","kind":"playlist"}],
         "next_cursor":null,"library_instance":"\(LibraryCoverFetcherTests.instanceA)"}
        """
        let tracksJSON = """
        {"ok":true,"op":"slice.libraryPlaylistTracks","generation":1,"total":1,"stale":false,"refreshing":false,
         "items":[{"id":"t1","title":"Track One","artist":"Artist","album":"Album","kind":"song"}],
         "next_cursor":null,"skipped_videos":0}
        """
        let wire = BridgeLibraryReadsWire([
            "slice.libraryPlaylists": [pageJSON],
            "slice.libraryPlaylistTracks": Array(repeating: tracksJSON, count: 4),
        ])
        let store = PlaybackModeStore(path: dir + "/mode.json")
        store.set(.source)
        let routing = RoutingCoordinator(store: store, surface: .tui,
                                         makeSource: { SourceAppClient(path: "/nonexistent", transport: wire.transport) })
        let fetcher = LibraryCoverFetcher(provider: { spandac }, dataEpoch: { routing.dataEpoch },
                                          cacheDir: dir, now: { clock.date },
                                          queue: { lane, job in lanes.submit(lane, job) })
        fetcher.observeShell(active: .playlists, dataEpoch: routing.dataEpoch)
        let coverMarker = "BRIDGEPLCOVER"
        let artwork = ArtworkStore(cacheDir: dir, fetch: { _ in nil },
                                   render: { _, _, h in Array(repeating: coverMarker, count: h) })
        let scene = PlaylistsScene(
            backend: AppleScriptBackend(executable: "/usr/bin/true"),
            routing: routing,
            playlists: [],
            sources: .empty,
            appQueue: AppQueueStore(),
            status: StatusStore(),
            actions: ActionRunner(status: StatusStore()),
            kittyEnabled: false,
            metaCache: temporaryPlaylistMetaCache().cache,
            libraryCovers: fetcher,
            artwork: artwork,
            makeProvider: {
                BridgeMusicProvider(control: SourceAppControl(
                    path: "/nonexistent", transport: wire.transport, libraryTransport: wire.transport))
            },
            now: { clock.date },
            screenWidth: { 138 }
        )

        XCTAssertTrue(settleScene(scene) {
            scene.render(frame: wide, snapshot: idle).contains("Road Trip")
        }, "Bridge playlist rail should load")

        clock.t = 0.25
        _ = scene.tick(snapshot: idle)
        XCTAssertEqual(spandac.firstRequests.count, 1)
        XCTAssertTrue(settleScene(scene) {
            scene.render(frame: wide, snapshot: idle).contains(coverMarker)
        }, "Bridge playlist cover should render on top-level Playlists rail")

        let callsBeforeDrill = spandac.firstRequests.count
        _ = scene.handle(.right)
        XCTAssertTrue(settleScene(scene) {
            scene.render(frame: wide, snapshot: idle).contains("Track One")
        }, "Playlist tracks should load after drilling in")

        let insideFrame = scene.render(frame: wide, snapshot: idle)
        XCTAssertTrue(insideFrame.contains(coverMarker),
                      "Fetched Bridge playlist cover must remain visible while viewing tracks")
        XCTAssertEqual(spandac.firstRequests.count, callsBeforeDrill,
                       "Drilling into tracks must not fire any new cover fetches")
    }

    // MARK: - 2. Radio view: Enter-only play, background open -g, error & search isolation

    func testSystemOpenerUsesBackgroundFlagToAvoidForegroundingMusicApp() {
        let url = "music://music.apple.com/us/station/ra.978194965"
        XCTAssertEqual(SystemOpener.openArguments(for: url), ["-g", url])
    }

    func testRadioSceneRightArrowDoesNotPlayWhileEnterPlays() throws {
        let dir = NSTemporaryDirectory() + "polish-radio-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }

        let store = StationStore(path: dir + "/stations.json")
        try store.add(Station(id: "ra.1", name: "Apple Music 1",
                              url: "https://music.apple.com/us/station/apple-music-1/ra.1",
                              isLive: true, artworkURL: nil))
        let routing = RoutingCoordinator(store: PlaybackModeStore(path: dir + "/mode.json"), surface: .tui,
                                         makeSource: { SourceAppClient() })
        let opener = PolishRecordingOpener()
        let scene = RadioScene(routing: routing, store: store, catalog: nil, opener: opener, kittyEnabled: false)

        XCTAssertEqual(scene.handle(.right), .none)
        XCTAssertEqual(opener.opened, [])

        XCTAssertEqual(scene.handle(.enter), .redraw)
        XCTAssertEqual(opener.opened.count, 1)
    }

    func testRadioScenePersonal403IsolationInputCapturePrecedenceAndSearchTabCancellation() throws {
        let dir = NSTemporaryDirectory() + "polish-radio-403-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }

        let store = StationStore(path: dir + "/stations.json")
        try store.add(Station(id: "ra.fav1", name: "NTS 1",
                              url: "https://music.apple.com/us/station/nts-1/ra.fav1",
                              isLive: true, artworkURL: nil))
        try store.add(Station(id: "ra.fav2", name: "KEXP 90.3",
                              url: "https://music.apple.com/us/station/kexp/ra.fav2",
                              isLive: true, artworkURL: nil))

        let searchEntered = DispatchSemaphore(value: 0)
        let searchRelease = DispatchSemaphore(value: 0)
        let routing = RoutingCoordinator(store: PlaybackModeStore(path: dir + "/mode.json"), surface: .tui,
                                         makeSource: { SourceAppClient() })
        let catalog = RadioCatalog(
            storefront: "us",
            token: { "dev" },
            fetch: { url in
                if url.contains("filter[identity]") {
                    let body = #"{"errors":[{"title":"Forbidden"}]}"#.data(using: .utf8)!
                    return RadioCatalogResponse(status: 403, data: body)
                }
                if url.contains("/search?") {
                    searchEntered.signal()
                    _ = searchRelease.wait(timeout: .now() + 5)
                    let body = #"{"results":{"stations":{"data":[{"id":"ra.s1","attributes":{"name":"Late Search Hit","url":"https://music.apple.com/us/station/s/ra.s1"}}]}}}"#.data(using: .utf8)!
                    return RadioCatalogResponse(status: 200, data: body)
                }
                let liveBody = #"{"data":[{"id":"ra.live1","attributes":{"name":"Apple Music 1","url":"https://music.apple.com/us/station/am1/ra.live1","isLive":true}}]}"#.data(using: .utf8)!
                return RadioCatalogResponse(status: 200, data: liveBody)
            },
            hasUserToken: { true }
        )
        let scene = RadioScene(routing: routing, store: store, catalog: catalog,
                               opener: PolishRecordingOpener(), kittyEnabled: false)

        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            _ = scene.tick(snapshot: idle)
            if scene.liveLoaded && scene.personalLoaded { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(scene.liveLoaded && scene.personalLoaded)

        // Favorites never shows Personal 403.
        let favFrame = scene.render(frame: frame, snapshot: idle)
        XCTAssertTrue(favFrame.contains("NTS 1"))
        XCTAssertTrue(favFrame.contains("KEXP 90.3"))
        XCTAssertFalse(favFrame.contains("403"))
        XCTAssertFalse(favFrame.contains("Forbidden"))

        // Live never shows Personal 403.
        _ = scene.handle(.char("]"))
        let liveFrame = scene.render(frame: frame, snapshot: idle)
        XCTAssertTrue(liveFrame.contains("Apple Music 1"))
        XCTAssertFalse(liveFrame.contains("403"))

        // Personal shows its own 403 failure.
        _ = scene.handle(.char("]"))
        XCTAssertTrue(scene.render(frame: frame, snapshot: idle).contains("Forbidden (status 403)."))

        // I7: Entering `/` or `a` on Personal MUST hide the 403 underneath the input prompt!
        _ = scene.handle(.char("/"))
        XCTAssertNil(scene.displayedMessage)
        XCTAssertFalse(scene.render(frame: frame, snapshot: idle).contains("Forbidden (status 403)."))
        _ = scene.handle(.escape)
        // Exiting `/` brings back Personal's failure.
        XCTAssertEqual(scene.displayedMessage, "✗ Forbidden (status 403).")

        _ = scene.handle(.char("a"))
        XCTAssertNil(scene.displayedMessage)
        _ = scene.handle(.escape)
        XCTAssertEqual(scene.displayedMessage, "✗ Forbidden (status 403).")

        // I7: Start an in-flight search, switch back to Favorites BEFORE it returns ->
        // late same-stamp response MUST NOT overwrite Favorites!
        _ = scene.handle(.char("/"))
        for ch in "jazz" { _ = scene.handle(.char(ch)) }
        _ = scene.handle(.enter)
        XCTAssertEqual(searchEntered.wait(timeout: .now() + 2.0), .success)
        // Switch from Personal -> Favorites (`]`).
        _ = scene.handle(.char("]"))
        searchRelease.signal()
        let waitOffer = Date().addingTimeInterval(2.0)
        while scene.postsOffered("search") < 1 && Date() < waitOffer { Thread.sleep(forTimeInterval: 0.01) }
        _ = scene.tick(snapshot: idle)
        let afterLateSearch = scene.render(frame: frame, snapshot: idle)
        XCTAssertTrue(afterLateSearch.contains("NTS 1"), "Cancelled search must not replace Favorites")
        XCTAssertFalse(afterLateSearch.contains("Late Search Hit"), "Late cancelled search hit must be dropped")
    }

    func testRadioSceneEpochSwitchClearsDisplayedSearchMessageAndResetsCursorForFavoritesPlay() throws {
        // I2: Search returns 10 results (> 2 saved favorites), user moves cursor to
        // result 6, then switches output/data -> stale search status must disappear,
        // cursor must reset to valid Favorite 0, and Enter must play Favorite 0!
        let dir = NSTemporaryDirectory() + "polish-radio-epoch-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }

        let store = StationStore(path: dir + "/stations.json")
        try store.add(Station(id: "ra.fav1", name: "NTS 1",
                              url: "https://music.apple.com/us/station/nts-1/ra.fav1",
                              isLive: true, artworkURL: nil))
        try store.add(Station(id: "ra.fav2", name: "KEXP 90.3",
                              url: "https://music.apple.com/us/station/kexp/ra.fav2",
                              isLive: true, artworkURL: nil))

        let routing = makeRouting(mode: .musicApp, accepted: false)
        let tenStations = (1...10).map { i in
            #"{"id":"ra.h\#(i)","attributes":{"name":"Hit \#(i)","url":"https://music.apple.com/us/station/h/ra.h\#(i)"}}"#
        }.joined(separator: ",")
        let catalog = RadioCatalog(
            storefront: "us",
            token: { "dev" },
            fetch: { url in
                if url.contains("/search?") {
                    return RadioCatalogResponse(status: 200,
                                                data: Data(#"{"results":{"stations":{"data":[\#(tenStations)]}}}"#.utf8))
                }
                return RadioCatalogResponse(status: 200, data: Data(#"{"data":[]}"#.utf8))
            },
            hasUserToken: { false }
        )
        let opener = PolishRecordingOpener()
        let scene = RadioScene(routing: routing, store: store, catalog: catalog, opener: opener, kittyEnabled: false)

        // Perform search and move cursor to row 6 (index 5, out of bounds for 2 favorites).
        _ = scene.handle(.char("/"))
        for ch in "hit" { _ = scene.handle(.char(ch)) }
        _ = scene.handle(.enter)
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            _ = scene.tick(snapshot: idle)
            if scene.message?.contains("10 result") == true { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(scene.message?.contains("10 result"), true)
        for _ in 0..<5 { _ = scene.handle(.down) }

        // Commit a data-source epoch change -> tick clears displayed searchHits, message, and cursor.
        _ = try routing.acceptSpanDACData(readiness: { .ready })
        _ = scene.tick(snapshot: idle)
        XCTAssertNil(scene.displayedMessage, "Old search-result status must be cleared after epoch switch")
        let rendered = scene.render(frame: frame, snapshot: idle)
        XCTAssertTrue(rendered.contains("NTS 1"))
        XCTAssertFalse(rendered.contains("10 result"))

        // Switch data back to open (still musicApp output) and verify Enter plays Favorite #0 cleanly!
        _ = try routing.stopUsingSpanDACData(pauseOutgoing: { _ in true }, dropQueue: { _ in })
        _ = scene.tick(snapshot: idle)
        _ = scene.handle(.enter)
        XCTAssertEqual(opener.opened.count, 1, "Enter after epoch reset must play the valid reset favorite")
        XCTAssertTrue(opener.opened[0].contains("ra.fav1"))
    }

    func testHelpOverlayRadioTabAdvertisesEnterOnlyForPlay() {
        let sections = helpSections(for: .radio, mode: .musicApp)
        let playEntry = sections.first?.entries.first { $0.action == "Play selected station" }
        XCTAssertEqual(playEntry?.key, "Enter")
    }

    // MARK: - 3. DJ upgrades: directional genre, residual era genre, genreMix, albumMix

    func testDirectionalTokenGenreMatchAcrossPlainEraAndMoodPickers() {
        XCTAssertTrue(djTokenGenreMatches(songGenre: "Jazz Fusion", wanted: "jazz fusion"))
        XCTAssertFalse(djTokenGenreMatches(songGenre: "Jazz", wanted: "jazz fusion"))
        XCTAssertFalse(djTokenGenreMatches(songGenre: "Rock", wanted: "Hard Rock"))
        XCTAssertTrue(djTokenGenreMatches(songGenre: "Trip-Hop", wanted: "trip hop"))
        XCTAssertTrue(djTokenGenreMatches(songGenre: "Vocal Jazz", wanted: "jazz"))
        XCTAssertFalse(djTokenGenreMatches(songGenre: "Trap", wanted: "Rap"))

        // Era picker enforces directional genre matching (generic Jazz excluded from "70s jazz fusion").
        let eraSongs = [
            DJLibraryEraSong(persistentID: pid(1), name: "Birds of Fire", artist: "Mahavishnu", album: "Birds", genre: "Jazz Fusion", year: .year(1973)),
            DJLibraryEraSong(persistentID: pid(2), name: "Plain Jazz", artist: "Miles", album: "X", genre: "Jazz", year: .year(1973)),
        ]
        let eraPick = djPickEra(eraSongs, startYear: 1970, endYear: 1979, genre: "jazz fusion",
                                limit: 50, shuffler: PolishIdentityShuffle())
        XCTAssertEqual(eraPick.picked.map(\.name), ["Birds of Fire"])

        // Mood picker enforces directional genre matching (generic Rock excluded from "workout hard rock").
        let moodSongs = [
            DJLibraryMoodSong(persistentID: pid(1), name: "Heavy Riff", artist: "A", album: "A", genre: "Hard Rock", grouping: "", comment: "", bpm: 130),
            DJLibraryMoodSong(persistentID: pid(2), name: "Generic Rock", artist: "B", album: "B", genre: "Rock", grouping: "", comment: "", bpm: 130),
        ]
        let moodPick = djPickMood(moodSongs, mood: .workout, genre: "Hard Rock",
                                  limit: 50, shuffler: PolishIdentityShuffle())
        XCTAssertEqual(moodPick.picked.map(\.name), ["Heavy Riff"])
    }

    func testResidualEraGenreRecoveryConversationalPureErasAndBareNegations() async {
        // Concise era + genre qualifiers recovered cleanly.
        XCTAssertEqual(djExtractResidualEraGenre(from: "90s trip hop"), "trip hop")
        XCTAssertEqual(djExtractResidualEraGenre(from: "play some 90s trip-hop mix"), "trip-hop")
        XCTAssertEqual(djExtractResidualEraGenre(from: "70s jazz fusion please"), "jazz fusion")
        XCTAssertEqual(djExtractResidualEraGenre(from: "'90s drum & bass"), "drum & bass")
        XCTAssertEqual(djExtractResidualEraGenre(from: "90s rhythm and blues"), "rhythm and blues")
        XCTAssertEqual(djExtractResidualEraGenre(from: "play 90s trip hop and play"), "trip hop")
        XCTAssertEqual(djExtractResidualEraGenre(from: "90s classic rock"), "classic rock")
        XCTAssertEqual(djExtractResidualEraGenre(from: "80s no wave"), "no wave")
        XCTAssertEqual(djExtractResidualEraGenre(from: "90s jam band"), "jam band")

        // Ordinary & conversational pure era requests MUST stay .pureEra (I4).
        for pure in [
            "80s music", "90s", "1994", "early 90s", "late 1980s hits",
            "music from 1990 to 1999", "play hits from the nineties",
            "play something from the 90s",
            "give me a random 80s mix",
            "90s greatest hits",
            "90s music I grew up with",
        ] {
            XCTAssertEqual(djAnalyzeResidualEraGenre(from: pure), .pureEra, "Expected .pureEra for '\(pure)'")
        }

        let reader = DJBackedReader(backend: PolishScriptedBackend(
            DJRawCard(kind: "eraMix", genre: nil, startYear: 1990, endYear: 1999)))

        // Dropped genre recovered.
        let rTrip = await reader.read("90s trip hop")
        XCTAssertEqual(rTrip, .card(DJCard(kind: .eraMix, genre: "trip hop", startYear: 1990, endYear: 1999)))

        // Conversational pure era stays genre == nil.
        let rConv = await reader.read("90s music I grew up with")
        XCTAssertEqual(rConv, .card(DJCard(kind: .eraMix, genre: nil, startYear: 1990, endYear: 1999)))

        // Bare negations after era fail closed as .unsupported (I4).
        let rBareNo = await reader.read("90s no rock")
        XCTAssertEqual(rBareNo, .card(.unsupported))
        let rBareNot = await reader.read("90s not pop")
        XCTAssertEqual(rBareNot, .card(.unsupported))
        let rCommaNeg = await reader.read("90s music, not rock")
        XCTAssertEqual(rCommaNeg, .card(.unsupported))

        // Real genre "80s no wave" is NOT falsely refused!
        let rNoWave = await reader.read("80s no wave")
        XCTAssertEqual(rNoWave, .card(DJCard(kind: .eraMix, genre: "no wave", startYear: 1990, endYear: 1999)))

        // Overlong unparsed qualifier (>5 tokens) fails closed instead of playing generic 90s!
        let rTooLong = await reader.read("90s east coast underground boom bap hip hop")
        XCTAssertEqual(rTooLong, .card(.unsupported))
    }

    func testCardValidationForGenreMixAndAlbumMix() {
        XCTAssertEqual(
            DJCard.validated(DJRawCard(kind: "genreMix", genre: "  Jazz Fusion  ")),
            DJCard(kind: .genreMix, genre: "Jazz Fusion")
        )
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "genreMix", genre: "   ")), .unsupported)
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "genreMix", genre: "Jazz\nFusion")), .unsupported)
        // Multi-genre validation: array, comma-packed single field, dedupe, bounds, control chars.
        XCTAssertEqual(
            DJCard.validated(DJRawCard(kind: "genreMix", genres: ["Jazz", "Fusion", "Rock"])),
            DJCard(kind: .genreMix, genres: ["Jazz", "Fusion", "Rock"])
        )
        XCTAssertEqual(
            DJCard.validated(DJRawCard(kind: "genreMix", genre: "Jazz, Fusion, and Rock")),
            DJCard(kind: .genreMix, genres: ["Jazz", "Fusion", "Rock"])
        )
        XCTAssertEqual(
            DJCard.validated(DJRawCard(kind: "genreMix", genres: ["Jazz", "jazz"])),
            DJCard(kind: .genreMix, genre: "Jazz")
        )
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "genreMix", genres: [])), .unsupported)
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "genreMix",
                                                  genres: ["A", "B", "C", "D", "E", "F"])), .unsupported)
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "genreMix", genre: "Jazz, , Rock")), .unsupported)
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "genreMix", genres: ["Jazz", "Ro\u{1B}ck"])), .unsupported)
        // B1: Incompatible populated `genres` on moodMix / eraMix / genreUnheard never silently disappears!
        XCTAssertEqual(
            DJCard.validated(DJRawCard(kind: "moodMix", genres: ["Jazz", "Soul"], mood: "chill")),
            .unsupported
        )
        XCTAssertEqual(
            DJCard.validated(DJRawCard(kind: "eraMix", genre: "Jazz", genres: ["Jazz", "Soul"],
                                       startYear: 1990, endYear: 1999)),
            .unsupported
        )
        XCTAssertEqual(
            DJCard.validated(DJRawCard(kind: "genreUnheard", genre: "Jazz", genres: ["Jazz", "Soul"])),
            .unsupported
        )
        XCTAssertEqual(
            DJCard.validated(DJRawCard(kind: "moodMix", genres: ["Jazz"], mood: "chill")),
            DJCard(kind: .moodMix, genre: "Jazz", mood: .chill)
        )
        // I1: Unified comma-splitting across BOTH `genre` and `genres`, reconciliation,
        // contradictory scalar+array rejection, and >5 rejection.
        XCTAssertEqual(
            DJCard.validated(DJRawCard(kind: "genreMix", genres: ["Jazz, Rock"])),
            DJCard(kind: .genreMix, genres: ["Jazz", "Rock"])
        )
        XCTAssertEqual(
            DJCard.validated(DJRawCard(kind: "genreMix", genre: "Jazz, Rock", genres: ["Jazz", "Rock"])),
            DJCard(kind: .genreMix, genres: ["Jazz", "Rock"])
        )
        XCTAssertEqual(
            DJCard.validated(DJRawCard(kind: "genreMix", genre: "Jazz", genres: ["Jazz", "Rock"])),
            DJCard(kind: .genreMix, genres: ["Jazz", "Rock"])
        )
        XCTAssertEqual(
            DJCard.validated(DJRawCard(kind: "genreMix", genre: "Jazz Fusion", genres: ["Jazz", "Fusion"])),
            .unsupported
        )
        XCTAssertEqual(
            DJCard.validated(DJRawCard(kind: "genreMix", genre: "Rock", genres: ["Jazz", "Soul"])),
            .unsupported
        )
        XCTAssertEqual(
            DJCard.validated(DJRawCard(kind: "genreMix", genres: ["Jazz, Rock, Soul, Pop, Blues, Funk"])),
            .unsupported
        )
        XCTAssertEqual(
            DJCard.validated(DJRawCard(kind: "genreMix", genre: "Funk", genres: ["Jazz", "Rock", "Soul", "Pop", "Blues"])),
            .unsupported
        )
        // Does not split non-comma genre names like "Rhythm and Blues" or "Drum & Bass".
        XCTAssertEqual(
            DJCard.validated(DJRawCard(kind: "genreMix", genre: "Rhythm and Blues")),
            DJCard(kind: .genreMix, genre: "Rhythm and Blues")
        )

        XCTAssertEqual(
            DJCard.validated(DJRawCard(kind: "albumMix", artist: "Radiohead",
                                       albums: ["In Rainbows", "King of Limbs"])),
            DJCard(kind: .albumMix, artist: "Radiohead", albums: ["In Rainbows", "King of Limbs"])
        )
        XCTAssertEqual(
            DJCard.validated(DJRawCard(kind: "albumMix", artist: "Radiohead",
                                       albums: ["King of Limbs", "The King of Limbs"])),
            DJCard(kind: .albumMix, artist: "Radiohead", albums: ["King of Limbs"])
        )
        // I3: Explicitly qualified edition stays distinct from plain album in card validation.
        XCTAssertEqual(
            DJCard.validated(DJRawCard(kind: "albumMix", artist: "Radiohead",
                                       albums: ["In Rainbows", "In Rainbows (Deluxe Edition)"])),
            DJCard(kind: .albumMix, artist: "Radiohead", albums: ["In Rainbows", "In Rainbows (Deluxe Edition)"])
        )
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "albumMix", albums: [])), .unsupported)
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "albumMix",
                                                  albums: ["A", "B", "C", "D", "E", "F"])), .unsupported)
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "albumMix", artist: "Radio\u{1B}head",
                                                  albums: ["In Rainbows"])), .unsupported)
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "albumMix", albums: ["In\nRainbows"])), .unsupported)
    }

    func testAlbumNormalizationExactNoSubstitutionAlbumArtistAndAmbiguity() {
        // Edition normalization & punctuation-only titles.
        XCTAssertEqual(djNormalizeAlbumTitle("In Rainbows (Deluxe Edition) [Remastered]"), "in rainbows")
        XCTAssertEqual(djNormalizeAlbumTitle("In Rainbows (Disk 2)"), "in rainbows disk 2")
        XCTAssertEqual(djNormalizeAlbumTitle("( )"), "( )")
        XCTAssertEqual(djNormalizeAlbumTitle("The King of Limbs"), "king of limbs")

        // B1: Missing album NEVER substitutes Disk 2 or Kid A Mnesia!
        let onlyDisk2 = [
            DJLibraryCatalogSong(persistentID: pid(1), name: "MK 1", artist: "Radiohead", albumArtist: "Radiohead",
                                 album: "In Rainbows (Disk 2)", genre: "Alternative"),
            DJLibraryCatalogSong(persistentID: pid(2), name: "Everything", artist: "Radiohead", albumArtist: "Radiohead",
                                 album: "Kid A Mnesia", genre: "Alternative"),
        ]
        XCTAssertEqual(djPickAlbumMix(onlyDisk2, artist: "Radiohead", albums: ["In Rainbows"],
                                      shuffler: PolishIdentityShuffle()),
                       .missingAlbum(album: "In Rainbows", artist: "Radiohead"))
        XCTAssertEqual(djPickAlbumMix(onlyDisk2, artist: "Radiohead", albums: ["Kid A"],
                                      shuffler: PolishIdentityShuffle()),
                       .missingAlbum(album: "Kid A", artist: "Radiohead"))

        // B2: albumArtist groups collaborations under the album artist; without artist,
        // identically titled albums by different artists fail closed as .ambiguousAlbum!
        let multiOwnerSongs = [
            DJLibraryCatalogSong(persistentID: pid(1), name: "15 Step", artist: "Radiohead", albumArtist: "Radiohead",
                                 album: "In Rainbows", genre: "Alternative"),
            DJLibraryCatalogSong(persistentID: pid(2), name: "Collab Track", artist: "Radiohead & Guest", albumArtist: "Radiohead",
                                 album: "In Rainbows", genre: "Alternative"),
            DJLibraryCatalogSong(persistentID: pid(3), name: "Bloom", artist: "Radiohead", albumArtist: "Radiohead",
                                 album: "The King of Limbs", genre: "Alternative"),
            DJLibraryCatalogSong(persistentID: pid(4), name: "Bohemian", artist: "Queen", albumArtist: "Queen",
                                 album: "Greatest Hits", genre: "Rock"),
            DJLibraryCatalogSong(persistentID: pid(5), name: "Heroes", artist: "David Bowie", albumArtist: "David Bowie",
                                 album: "Greatest Hits", genre: "Rock"),
        ]
        // Collaboration track with albumArtist="Radiohead" is preserved!
        let rhRes = djPickAlbumMix(multiOwnerSongs, artist: "Radiohead", albums: ["In Rainbows", "King of Limbs"],
                                   limit: 50, shuffler: PolishIdentityShuffle())
        guard case .picked(let rhPicked, let rhMatched) = rhRes else {
            return XCTFail("expected picked, got \(rhRes)")
        }
        XCTAssertEqual(Set(rhPicked.map(\.name)), ["15 Step", "Collab Track", "Bloom"])
        XCTAssertEqual(rhMatched, ["In Rainbows", "The King of Limbs"])

        // "Greatest Hits" without artist across Queen & Bowie fails closed as .ambiguousAlbum!
        XCTAssertEqual(djPickAlbumMix(multiOwnerSongs, artist: nil, albums: ["Greatest Hits"],
                                      shuffler: PolishIdentityShuffle()),
                       .ambiguousAlbum(album: "Greatest Hits"))

        // I3: Directional edition tolerance — unqualified request falls back to Deluxe,
        // but explicit Deluxe request NEVER silently falls back to plain edition!
        let onlyDeluxe = [
            DJLibraryCatalogSong(persistentID: pid(10), name: "15 Step", artist: "Radiohead", albumArtist: "Radiohead",
                                 album: "In Rainbows (Deluxe Edition)", genre: "Alternative"),
        ]
        if case .picked(let songs, _) = djPickAlbumMix(onlyDeluxe, artist: "Radiohead", albums: ["In Rainbows"],
                                                       shuffler: PolishIdentityShuffle()) {
            XCTAssertEqual(songs.map(\.name), ["15 Step"])
        } else {
            XCTFail("Unqualified 'In Rainbows' should accept Deluxe fallback")
        }
        let onlyPlain = [
            DJLibraryCatalogSong(persistentID: pid(11), name: "15 Step", artist: "Radiohead", albumArtist: "Radiohead",
                                 album: "In Rainbows", genre: "Alternative"),
        ]
        XCTAssertEqual(djPickAlbumMix(onlyPlain, artist: "Radiohead", albums: ["In Rainbows (Deluxe Edition)"],
                                      shuffler: PolishIdentityShuffle()),
                       .missingAlbum(album: "In Rainbows (Deluxe Edition)", artist: "Radiohead"))

        // I1: Order-independent edition allocation when BOTH an unqualified and an explicit
        // edition are requested against {Deluxe, Remastered} — BOTH request orders succeed!
        let twoEditions = [
            DJLibraryCatalogSong(persistentID: pid(20), name: "Deluxe Song", artist: "Radiohead", albumArtist: "Radiohead",
                                 album: "In Rainbows (Deluxe Edition)", genre: "Alternative"),
            DJLibraryCatalogSong(persistentID: pid(21), name: "Remaster Song", artist: "Radiohead", albumArtist: "Radiohead",
                                 album: "In Rainbows (Remastered)", genre: "Alternative"),
        ]
        if case .picked(let songs1, let titles1) = djPickAlbumMix(
            twoEditions, artist: "Radiohead",
            albums: ["In Rainbows", "In Rainbows (Deluxe Edition)"],
            shuffler: PolishIdentityShuffle()
        ) {
            XCTAssertEqual(Set(songs1.map(\.name)), ["Deluxe Song", "Remaster Song"])
            XCTAssertEqual(titles1, ["In Rainbows (Remastered)", "In Rainbows (Deluxe Edition)"])
        } else {
            XCTFail("Unqualified-first order must reserve Deluxe for explicit request and Remastered for unqualified")
        }
        if case .picked(let songs2, let titles2) = djPickAlbumMix(
            twoEditions, artist: "Radiohead",
            albums: ["In Rainbows (Deluxe Edition)", "In Rainbows"],
            shuffler: PolishIdentityShuffle()
        ) {
            XCTAssertEqual(Set(songs2.map(\.name)), ["Deluxe Song", "Remaster Song"])
            XCTAssertEqual(titles2, ["In Rainbows (Deluxe Edition)", "In Rainbows (Remastered)"])
        } else {
            XCTFail("Explicit-first order must also succeed")
        }
    }

    func testAlbumDisplayStringsAndRenderedUpNextSanitizeControlSequences() {
        // B2 + B4: Raw metadata containing ESC / newline never reaches display titles,
        // queues, errors, or rendered Up Next timeline rows.
        let evilTrack = "15\u{1B}[31m Step\n"
        let evilAlbum = "In\u{1B}[31m Rainbows\n"
        let evilArtist = "Radio\u{1B}[2Jhead"
        XCTAssertFalse(djAlbumMixTitle(artist: evilArtist, albums: [evilAlbum]).contains("\u{1B}"))
        XCTAssertFalse(djAlbumMixTitle(artist: evilArtist, albums: [evilAlbum]).contains("\n"))
        XCTAssertFalse(djNoAlbumFound(album: evilAlbum, artist: evilArtist).contains("\u{1B}"))
        XCTAssertFalse(djAmbiguousAlbum(album: evilAlbum).contains("\u{1B}"))

        let q = djOpenCatalogQueue([
            DJLibraryCatalogSong(persistentID: pid(1), name: evilTrack, artist: evilArtist,
                                 album: evilAlbum, genre: "Alt")
        ], title: djAlbumMixTitle(artist: evilArtist, albums: [evilAlbum]))
        XCTAssertEqual(q?.contextLabel, "Radio[2Jhead: In[31m Rainbows")
        XCTAssertEqual(q?.tracks.first?.name, "15[31m Step")
        XCTAssertEqual(q?.tracks.first?.artist, "Radio[2Jhead")

        // Render actual Up Next rows through appQueueWindow -> renderTimelineRows (B2).
        if let q {
            let win = appQueueWindow(q)
            let rows = win.tracks.map { t in
                TimelineRow(index: t.index, label: "\(t.name) — \(t.artist)",
                            isCurrent: t.isCurrent, wasPlayed: false)
            }
            var scroll = 0
            let rendered = renderTimelineRows(rows: rows, header: win.name, x: 1, y: 1,
                                              width: 60, visibleHeight: 6, cursorIndex: 0, scrollOffset: &scroll)
            XCTAssertFalse(rendered.contains("\u{1B}[31m"), "Injected ESC color sequence reached Up Next")
            XCTAssertFalse(rendered.contains("\u{1B}[2J"), "Injected ESC clear-screen reached Up Next")
            XCTAssertFalse(rendered.contains("\n"), "Injected newline reached Up Next")
        }
        // Also verify renderTimelineRows itself strips raw control sequences on direct TimelineRow input.
        var directScroll = 0
        let directRendered = renderTimelineRows(
            rows: [TimelineRow(index: 1, label: "Raw\u{1B}[2JBad\nTitle", isCurrent: false, wasPlayed: false)],
            header: "Up Next", x: 1, y: 1, width: 40, visibleHeight: 5, cursorIndex: 0, scrollOffset: &directScroll)
        XCTAssertFalse(directRendered.contains("\u{1B}[2J"))
        XCTAssertFalse(directRendered.contains("\n"))

        // DJBoxModel picker continuation cleans working stage label.
        var box = DJBoxModel()
        _ = box.handle(.char("a"))
        _ = box.handle(.enter)
        _ = box.receive(.pick(artist: "Radiohead",
                              hits: [CatalogueHit(kind: .artist, id: "ar1", title: evilArtist, subtitle: nil, album: nil)],
                              pendingAlbums: [evilAlbum]),
                        requestID: box.requestID)
        _ = box.handle(.enter)
        if case .working(let label) = box.stage {
            XCTAssertFalse(label.contains("\u{1B}"))
            XCTAssertFalse(label.contains("\n"))
        } else {
            XCTFail("expected .working stage, got \(box.stage)")
        }
    }

    func testLibraryCatalogReadParsesSevenColumnsAndRejectsMisalignedTrailingIDs() throws {
        let valid = [
            [pid(1), pid(2)].joined(separator: rs),
            ["15 Step", "Bloom"].joined(separator: rs),
            ["Radiohead & Guest", "Radiohead"].joined(separator: rs),
            ["Radiohead", "Radiohead"].joined(separator: rs),
            ["In Rainbows", "The King of Limbs"].joined(separator: rs),
            ["Alternative", "Alternative"].joined(separator: rs),
            [pid(1), pid(2)].joined(separator: rs),
        ].joined(separator: fs)
        let parsed = try djParseLibraryCatalogRead(valid)
        XCTAssertEqual(parsed.songs.count, 2)
        XCTAssertEqual(parsed.songs[0].albumArtist, "Radiohead")
        XCTAssertEqual(parsed.songs[1].album, "The King of Limbs")

        let reordered = [
            [pid(1), pid(2)].joined(separator: rs),
            ["15 Step", "Bloom"].joined(separator: rs),
            ["Radiohead", "Radiohead"].joined(separator: rs),
            ["Radiohead", "Radiohead"].joined(separator: rs),
            ["In Rainbows", "The King of Limbs"].joined(separator: rs),
            ["Alternative", "Alternative"].joined(separator: rs),
            [pid(2), pid(1)].joined(separator: rs),
        ].joined(separator: fs)
        XCTAssertThrowsError(try djParseLibraryCatalogRead(reordered)) { err in
            XCTAssertEqual(err as? DJLibraryReadError, .misaligned)
        }
    }

    func testCatalogueAlbumMixDistinctCoverageBacktrackingAndArtistIDIsolation() throws {
        // 1) True equal-sized backtracking: 3 albums each of size 2 —
        // Album A: [X, Y], Album B: [X, Z], Album C: [Z, X].
        // Picking X for A forces Z for B, leaving C with [Z, X] both taken ->
        // must backtrack to (A -> Y, B -> X, C -> Z)!
        let cat = PolishFakeCatalogue()
        let rh = artistHit("ar1", "Radiohead")
        cat.albumsByArtist["ar1"] = .success(ArtistAlbums(albums: [
            albumHit("al1", "Album A", nil),
            albumHit("al2", "Album B", "Radiohead"),
            albumHit("al3", "Album C", "Radiohead"),
        ], more: false))
        cat.tracksByAlbum["al1"] = .success([
            trackItem("a1", "X", "Radiohead"),
            trackItem("a2", "Y", "Radiohead"),
            trackItem("a3", "Dead Track", "Radiohead", available: false),
        ])
        cat.tracksByAlbum["al2"] = .success([
            trackItem("b1", "X", "Radiohead"),
            trackItem("b2", "Z", "Radiohead"),
        ])
        cat.tracksByAlbum["al3"] = .success([
            trackItem("c1", "Z", "Radiohead"),
            trackItem("c2", "X", "Radiohead"),
        ])
        let mix = try djBuildCatalogueAlbumMix(artist: rh, albums: ["Album A", "Album B", "Album C"],
                                               catalogue: cat, shuffler: PolishIdentityShuffle(),
                                               isCurrent: { true })
        XCTAssertEqual(mix.albumCount, 3)
        XCTAssertEqual(mix.unavailable, 1)
        XCTAssertEqual(Set(mix.rows.map(\.title)), ["X", "Y", "Z"])
        XCTAssertTrue(mix.ids.contains("a2"))

        // Explicit Companion Deluxe request fails closed when only plain album exists (I3).
        let deluxeCat = PolishFakeCatalogue()
        deluxeCat.albumsByArtist["ar1"] = .success(ArtistAlbums(albums: [
            albumHit("al-plain", "In Rainbows", "Radiohead"),
        ], more: false))
        XCTAssertThrowsError(try djBuildCatalogueAlbumMix(artist: rh, albums: ["In Rainbows (Deluxe Edition)"],
                                                          catalogue: deluxeCat,
                                                          shuffler: PolishIdentityShuffle(),
                                                          isCurrent: { true })) { err in
            XCTAssertEqual(err as? DJAlbumMixError,
                           .albumNotFound(album: "In Rainbows (Deluxe Edition)", artist: "Radiohead", truncatedAt: nil))
        }

        // I1: Companion order-independent edition allocation for BOTH request orders.
        let twoEdCat = PolishFakeCatalogue()
        twoEdCat.albumsByArtist["ar1"] = .success(ArtistAlbums(albums: [
            albumHit("al-deluxe", "In Rainbows (Deluxe Edition)", "Radiohead"),
            albumHit("al-remaster", "In Rainbows (Remastered)", "Radiohead"),
        ], more: false))
        twoEdCat.tracksByAlbum["al-deluxe"] = .success([trackItem("d1", "Bonus Track", "Radiohead")])
        twoEdCat.tracksByAlbum["al-remaster"] = .success([trackItem("r1", "15 Step", "Radiohead")])

        let mixOrder1 = try djBuildCatalogueAlbumMix(
            artist: rh, albums: ["In Rainbows", "In Rainbows (Deluxe Edition)"],
            catalogue: twoEdCat, shuffler: PolishIdentityShuffle(), isCurrent: { true }
        )
        XCTAssertEqual(mixOrder1.albumCount, 2)
        XCTAssertEqual(mixOrder1.artistName, "Radiohead: In Rainbows (Remastered) & In Rainbows (Deluxe Edition)")
        XCTAssertEqual(Set(mixOrder1.ids), ["r1", "d1"])

        let mixOrder2 = try djBuildCatalogueAlbumMix(
            artist: rh, albums: ["In Rainbows (Deluxe Edition)", "In Rainbows"],
            catalogue: twoEdCat, shuffler: PolishIdentityShuffle(), isCurrent: { true }
        )
        XCTAssertEqual(mixOrder2.albumCount, 2)
        XCTAssertEqual(mixOrder2.artistName, "Radiohead: In Rainbows (Deluxe Edition) & In Rainbows (Remastered)")
        XCTAssertEqual(Set(mixOrder2.ids), ["d1", "r1"])

        // 2) I5: Two albums sharing the ONLY playable track ID MUST fail closed (never albumCount == 1)!
        let sharedCat = PolishFakeCatalogue()
        sharedCat.albumsByArtist["ar1"] = .success(ArtistAlbums(albums: [
            albumHit("al1", "Album A", "Artist"),
            albumHit("al2", "Album B", "Artist"),
        ], more: false))
        sharedCat.tracksByAlbum["al1"] = .success([trackItem("shared-1", "Same", "Artist")])
        sharedCat.tracksByAlbum["al2"] = .success([trackItem("shared-1", "Same", "Artist")])
        XCTAssertThrowsError(try djBuildCatalogueAlbumMix(artist: artistHit("ar1", "Artist"),
                                                          albums: ["Album A", "Album B"],
                                                          catalogue: sharedCat,
                                                          shuffler: PolishIdentityShuffle(),
                                                          isCurrent: { true })) { err in
            guard case DJAlbumMixError.conflictingTitles = err else {
                return XCTFail("expected .conflictingTitles, got \(err)")
            }
        }

        // 3) B2: Two identically named artists ("Nirvana" US vs UK) — when the user selects
        // Nirvana UK (`ar-uk`), and ONLY Nirvana US (`ar-us`) has "Nevermind", the builder
        // MUST fail closed as .albumNotFound without falling back to name-based global search!
        let idCat = PolishFakeCatalogue()
        let nirvanaUK = artistHit("ar-uk", "Nirvana")
        idCat.albumsByArtist["ar-uk"] = .success(ArtistAlbums(albums: [
            albumHit("al-uk", "The Story of Simon Simopath", "Nirvana"),
        ], more: false))
        idCat.searchByTerm["Nirvana Nevermind"] = CatalogueSearchResults(
            artists: [], albums: [albumHit("al-us", "Nevermind", "Nirvana")], songs: [],
            artistsServed: true, artistsNote: nil)
        XCTAssertThrowsError(try djBuildCatalogueAlbumMix(artist: nirvanaUK, albums: ["Nevermind"],
                                                          catalogue: idCat,
                                                          shuffler: PolishIdentityShuffle(),
                                                          isCurrent: { true })) { err in
            XCTAssertEqual(err as? DJAlbumMixError, .albumNotFound(album: "Nevermind", artist: "Nirvana", truncatedAt: nil))
        }
        XCTAssertTrue(idCat.browseCalls.isEmpty, "Resolved artist ID lookup must never fall back to global name search")

        // 4) No-artist Companion ambiguity fails closed when 2 distinct artists share exact title.
        let ambigCat = PolishFakeCatalogue()
        ambigCat.searchByTerm["Greatest Hits"] = CatalogueSearchResults(
            artists: [],
            albums: [albumHit("g1", "Greatest Hits", "Queen"), albumHit("g2", "Greatest Hits", "David Bowie")],
            songs: [], artistsServed: true, artistsNote: nil)
        XCTAssertThrowsError(try djBuildCatalogueAlbumMix(artist: nil, albums: ["Greatest Hits"],
                                                          catalogue: ambigCat,
                                                          shuffler: PolishIdentityShuffle(),
                                                          isCurrent: { true })) { err in
            XCTAssertEqual(err as? DJAlbumMixError, .ambiguousAlbum(album: "Greatest Hits"))
        }
    }

    func testDJHostGenreMixAlbumMixAndStalePickerContinuationFence() {
        let catalogPayload = [
            [pid(1), pid(2), pid(3)].joined(separator: rs),
            ["Birds of Fire", "15 Step", "Bloom"].joined(separator: rs),
            ["Mahavishnu", "Radiohead", "Radiohead"].joined(separator: rs),
            ["Mahavishnu", "Radiohead", "Radiohead"].joined(separator: rs),
            ["Birds", "In Rainbows", "The King of Limbs"].joined(separator: rs),
            ["Jazz Fusion", "Alternative", "Alternative"].joined(separator: rs),
            [pid(1), pid(2), pid(3)].joined(separator: rs),
        ].joined(separator: fs)

        // 1) Open Music.app mode: plain genreMix & albumMix.
        let openRouting = makeRouting(mode: .musicApp, accepted: false)
        let played1 = NSMutableArray()
        let h1 = makeHost(routing: openRouting,
                          reader: PolishFixedReader(.card(DJCard(kind: .genreMix, genre: "Jazz Fusion"))),
                          runScript: { _, _ in catalogPayload },
                          playedQueues: played1)
        askAndWait(h1.host, "jazz fusion")
        XCTAssertEqual(h1.host.model.stage, .playing("Jazz Fusion · 1 song"))
        drain(h1.actions)
        XCTAssertEqual((played1.firstObject as? AppQueue)?.tracks.map(\.name), ["Birds of Fire"])

        let played2 = NSMutableArray()
        let h2 = makeHost(routing: openRouting,
                          reader: PolishFixedReader(.card(DJCard(kind: .albumMix, artist: "Radiohead",
                                                                 albums: ["In Rainbows", "King of Limbs"]))),
                          runScript: { _, _ in catalogPayload },
                          playedQueues: played2)
        askAndWait(h2.host, "mix radiohead in rainbows and king of limbs and play")
        XCTAssertEqual(h2.host.model.stage, .playing("Radiohead: In Rainbows & The King of Limbs · 2 songs"))
        drain(h2.actions)
        XCTAssertEqual(Set((played2.firstObject as? AppQueue)?.tracks.map(\.name) ?? []), ["15 Step", "Bloom"])

        // 2) Companion data + Music.app output: honest refusals.
        let spandacMacRouting = makeRouting(mode: .musicApp, accepted: true)
        let h3 = makeHost(routing: spandacMacRouting,
                          reader: PolishFixedReader(.card(DJCard(kind: .genreMix, genre: "Jazz Fusion"))))
        askAndWait(h3.host, "jazz fusion")
        XCTAssertEqual(h3.host.model.stage, .message(djGenreMixNeedsOpenData))

        let h4 = makeHost(routing: spandacMacRouting,
                          reader: PolishFixedReader(.card(DJCard(kind: .albumMix, artist: "Radiohead",
                                                                 albums: ["In Rainbows", "King of Limbs"]))))
        askAndWait(h4.host, "mix radiohead in rainbows and king of limbs")
        XCTAssertEqual(h4.host.model.stage, .message(djAlbumMixSpanDACOnly))

        // 3) Companion data + iPhone output (distinct transports) + I6 stale picker fence!
        let lock = NSLock()
        var queuedIDs: [String] = []
        let macDataTransport: (String, String) throws -> String = { _, payload in
            if payload.contains(#""op":"slice.status""#) {
                return #"{"ok":true,"op":"slice.status","status":{"playback":"idle","contract":3,"authorization":"authorized","capabilities":["search.artist","slice.artistAlbums","slice.queue"]}}"#
            }
            if payload.contains(#""op":"slice.search""#) {
                return #"{"ok":true,"op":"slice.search","records":[{"kind":"artist","id":"ar-rh-1","title":"Radiohead"},{"kind":"artist","id":"ar-rh-2","title":"Radiohead"}]}"#
            }
            if payload.contains(#""op":"slice.artistAlbums""#) {
                return #"{"ok":true,"op":"slice.artistAlbums","more":false,"records":[{"kind":"album","id":"al-ir","title":"In Rainbows","subtitle":"Radiohead"},{"kind":"album","id":"al-kol","title":"The King of Limbs","subtitle":"Radiohead"}]}"#
            }
            if payload.contains(#""op":"slice.containerTracks""#) {
                if payload.contains("al-ir") {
                    return #"{"ok":true,"op":"slice.containerTracks","items":[{"id":"cat-1","name":"15 Step","subtitle":"Radiohead","kind":"song","duration_ms":237000}]}"#
                }
                return #"{"ok":true,"op":"slice.containerTracks","items":[{"id":"cat-2","name":"Bloom","subtitle":"Radiohead","kind":"song","duration_ms":315000}]}"#
            }
            return #"{"ok":false,"error":{"kind":"unknown_op","detail":"unexpected"}}"#
        }
        let iosOutputTransport: (String, String) throws -> String = { _, payload in
            if payload.contains(#""op":"slice.status""#) {
                return #"{"ok":true,"op":"slice.status","status":{"playback":"idle","contract":3,"authorization":"authorized","capabilities":["slice.queue"]}}"#
            }
            if payload.contains(#""op":"slice.queue""#) {
                if let data = payload.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let ids = obj["ids"] as? [String] {
                    lock.lock(); queuedIDs = ids; lock.unlock()
                }
                return #"{"ok":true,"op":"slice.queue","queue_token":"tok-album","skipped_unavailable":0}"#
            }
            return #"{"ok":false,"error":{"kind":"unknown_op","detail":"unexpected"}}"#
        }

        // First: I2 + I6 + O2 stale picker continuation race — switch FULLY to `.consistent(.open, .musicApp)`
        // (returning true from `pauseOutgoing`!) inside `beforePickerContinuation`, wait deterministically
        // for the background continuation worker itself to exit, and assert `.stopped`,
        // `.consistent(data: .open, output: .musicApp)`, ZERO local AppleScript reads, and ZERO plays!
        let raceRouting = makeRouting(
            mode: .networkSource("11111111-2222-3333-4444-555555555555"),
            accepted: true,
            dataTransport: macDataTransport,
            outputTransport: iosOutputTransport
        )
        var localScriptCalls = 0
        let racePlayed = NSMutableArray()
        let hRace = makeHost(routing: raceRouting,
                             reader: PolishFixedReader(.card(DJCard(kind: .albumMix, artist: "Radiohead",
                                                                    albums: ["In Rainbows", "King of Limbs"]))),
                             runScript: { _, _ in
                                 lock.lock(); localScriptCalls += 1; lock.unlock()
                                 return catalogPayload
                             },
                             playedQueues: racePlayed)
        askAndWait(hRace.host, "mix radiohead in rainbows and king of limbs")
        XCTAssertTrue(hRace.host.model.isPicking, "Duplicate Radiohead should enter picker")
        let workerDone = DispatchSemaphore(value: 0)
        hRace.host.backgroundJobFinished = { workerDone.signal() }
        var stopResult: StopUsingSpanDACResult?
        hRace.host.seams.beforePickerContinuation = {
            stopResult = try? raceRouting.stopUsingSpanDACData(pauseOutgoing: { _ in true }, dropQueue: { _ in })
        }
        _ = hRace.host.handle(.enter)
        XCTAssertEqual(stopResult, .stopped, "Output + data switch must commit cleanly")
        XCTAssertEqual(raceRouting.selection, .consistent(data: .open, output: .musicApp),
                       "Regression must actually reach .consistent(data: .open, output: .musicApp)")
        XCTAssertEqual(workerDone.wait(timeout: .now() + 2.0), .success, "Background continuation job must finish")
        let raceDeadline = Date().addingTimeInterval(2.0)
        while Date() < raceDeadline {
            _ = hRace.host.tick()
            if !hRace.host.model.isRequestOut { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(hRace.host.model.isRequestOut, "Continuation must reach terminal state")
        XCTAssertEqual(hRace.host.model.stage, .message(djChangedLine))
        drain(hRace.actions)
        lock.lock()
        let observedLocalCalls = localScriptCalls
        let observedQueued = queuedIDs
        lock.unlock()
        XCTAssertEqual(observedLocalCalls, 0, "Stale Companion picker continuation must NEVER read local Music.app library")
        XCTAssertEqual(racePlayed.count, 0)
        XCTAssertEqual(observedQueued, [])

        // Also cover the `.outputBlocked` variant (pauseOutgoing returns false) with worker sync.
        let blockedRouting = makeRouting(
            mode: .networkSource("11111111-2222-3333-4444-555555555555"),
            accepted: true,
            dataTransport: macDataTransport,
            outputTransport: iosOutputTransport
        )
        var blockedScriptCalls = 0
        let hBlocked = makeHost(routing: blockedRouting,
                                reader: PolishFixedReader(.card(DJCard(kind: .albumMix, artist: "Radiohead",
                                                                       albums: ["In Rainbows", "King of Limbs"]))),
                                runScript: { _, _ in
                                    lock.lock(); blockedScriptCalls += 1; lock.unlock()
                                    return catalogPayload
                                })
        askAndWait(hBlocked.host, "mix radiohead in rainbows and king of limbs")
        let blockedWorkerDone = DispatchSemaphore(value: 0)
        hBlocked.host.backgroundJobFinished = { blockedWorkerDone.signal() }
        hBlocked.host.seams.beforePickerContinuation = {
            _ = try? blockedRouting.stopUsingSpanDACData(pauseOutgoing: { _ in false }, dropQueue: { _ in })
        }
        _ = hBlocked.host.handle(.enter)
        XCTAssertEqual(blockedWorkerDone.wait(timeout: .now() + 2.0), .success)
        let blockedDeadline = Date().addingTimeInterval(2.0)
        while Date() < blockedDeadline {
            _ = hBlocked.host.tick()
            if !hBlocked.host.model.isRequestOut { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(hBlocked.host.model.isRequestOut)
        lock.lock(); XCTAssertEqual(blockedScriptCalls, 0); lock.unlock()

        // Second: normal Companion picker continuation succeeds cleanly on iPhone output.
        let iosRouting = makeRouting(
            mode: .networkSource("11111111-2222-3333-4444-555555555555"),
            accepted: true,
            dataTransport: macDataTransport,
            outputTransport: iosOutputTransport
        )
        let h5 = makeHost(routing: iosRouting,
                          reader: PolishFixedReader(.card(DJCard(kind: .albumMix, artist: "Radiohead",
                                                                 albums: ["In Rainbows", "King of Limbs"]))))
        askAndWait(h5.host, "mix radiohead in rainbows and king of limbs and play")
        XCTAssertTrue(h5.host.model.isPicking)
        _ = h5.host.handle(.enter)
        let okDeadline = Date().addingTimeInterval(2.0)
        while Date() < okDeadline {
            _ = h5.host.tick()
            if !h5.host.model.isRequestOut { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(h5.host.model.stage, .playing("Radiohead: In Rainbows & The King of Limbs · 2 songs from 2 albums"))
        drain(h5.actions)
        lock.lock()
        XCTAssertEqual(Set(queuedIDs), ["cat-1", "cat-2"])
        lock.unlock()
    }

    func testPlaylistsScenePrefersRESTPlaylistImageAndWaitsBeforeLocalAlbumFallback() throws {
        // When REST `onArtworkMap` is configured, PlaylistsScene must wait for it
        // to land before invoking local track-1 album-art fallback: playlists with
        // a REST playlist image use it directly (0 local fallback calls), while
        // playlists absent from REST fall back to local embedded album art.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("polish-pl-rest-first-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }

        let restCoverFile = dir + "/rest-playlist.jpg"
        let localCoverFile = dir + "/local-album.jpg"
        try Data([0xFF, 0xD8, 0xFF, 0xE0]).write(to: URL(fileURLWithPath: restCoverFile))
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: URL(fileURLWithPath: localCoverFile))

        let restGate = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var localFallbackCalls: [String] = []

        let store = PlaybackModeStore(path: dir + "/mode.json")
        store.set(.musicApp)
        let routing = RoutingCoordinator(store: store, surface: .tui, makeSource: { SourceAppClient() })
        let sources = PlaylistDataSources(
            onMeta: { _ in [:] }, onPreview: { _ in nil }, onTracks: { _ in nil },
            onArtworkMap: {
                _ = restGate.wait(timeout: .now() + 5)
                return ["late night": (id: "p.rest1", url: URL(fileURLWithPath: restCoverFile).absoluteString)]
            },
            onPlaylistCover: { name in
                lock.lock(); localFallbackCalls.append(name); lock.unlock()
                return .found(id: "pl-local.emb", url: URL(fileURLWithPath: localCoverFile).absoluteString)
            }
        )
        let artwork = ArtworkStore(cacheDir: dir, render: { path, _, h in
            let bytes = try? Data(contentsOf: URL(fileURLWithPath: path))
            let tag = (bytes == Data([0xFF, 0xD8, 0xFF, 0xE0])) ? "REST_PL_IMAGE" : "LOCAL_ALBUM_ART"
            return Array(repeating: tag, count: h)
        })
        let scene = PlaylistsScene(
            backend: AppleScriptBackend(executable: "/usr/bin/true"),
            routing: routing,
            playlists: ["Late Night", "Smart Mix"],
            sources: sources,
            appQueue: AppQueueStore(),
            status: StatusStore(),
            actions: ActionRunner(status: StatusStore()),
            kittyEnabled: false,
            metaCache: temporaryPlaylistMetaCache().cache,
            artwork: artwork
        )

        // While REST map is still in flight, local fallback must NOT preempt it.
        for _ in 0..<5 { _ = scene.tick(snapshot: idle); Thread.sleep(forTimeInterval: 0.01) }
        lock.lock(); XCTAssertEqual(localFallbackCalls, []); lock.unlock()

        // Release REST map -> "Late Night" renders its REST playlist image with 0 local calls!
        restGate.signal()
        let d1 = Date().addingTimeInterval(2.0)
        var rendered1 = ""
        while Date() < d1 {
            _ = scene.tick(snapshot: idle)
            rendered1 = scene.render(frame: frame, snapshot: idle)
            if rendered1.contains("REST_PL_IMAGE") { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(rendered1.contains("REST_PL_IMAGE"), "REST playlist cover should render first")
        lock.lock(); XCTAssertEqual(localFallbackCalls, [], "Playlist with REST cover must not call local fallback"); lock.unlock()

        // Move to "Smart Mix" (not in REST map) -> falls back to local track-1 album art!
        _ = scene.handle(.down)
        let d2 = Date().addingTimeInterval(2.0)
        var rendered2 = ""
        while Date() < d2 {
            _ = scene.tick(snapshot: idle)
            rendered2 = scene.render(frame: frame, snapshot: idle)
            if rendered2.contains("LOCAL_ALBUM_ART") { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(rendered2.contains("LOCAL_ALBUM_ART"), "Playlist missing from REST map should fall back to album art")
        lock.lock(); XCTAssertEqual(localFallbackCalls, ["Smart Mix"]); lock.unlock()
    }

    func testPlaylistsSceneStaleRESTArtMapNeverOverwritesFreshEpochMap() throws {
        // B1: Epoch A's slow REST artwork fetch completes AFTER Epoch B's fresh
        // REST fetch wrote `artMapInbox`, before the next `tick()`. Stale A must
        // NOT overwrite B; Epoch B's cover must still render cleanly.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("polish-pl-rest-b1-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }

        let coverB = dir + "/rest-b.jpg"
        try Data([0xFF, 0xD8, 0xFF, 0xE2]).write(to: URL(fileURLWithPath: coverB))

        let aEntered = DispatchSemaphore(value: 0)
        let aRelease = DispatchSemaphore(value: 0)
        let aDone = DispatchSemaphore(value: 0)
        let bDone = DispatchSemaphore(value: 0)
        var useBridge = false

        let store = PlaybackModeStore(path: dir + "/mode.json")
        store.set(.musicApp)
        let routing = RoutingCoordinator(store: store, surface: .tui, makeSource: { SourceAppClient() })

        let sourcesA = PlaylistDataSources(
            onMeta: { _ in [:] }, onPreview: { _ in nil }, onTracks: { _ in nil },
            onArtworkMap: {
                aEntered.signal()
                _ = aRelease.wait(timeout: .now() + 5)
                defer { aDone.signal() }
                return [:]
            },
            onPlaylistCover: nil
        )
        let sourcesB = PlaylistDataSources(
            onMeta: { _ in [:] }, onPreview: { _ in nil }, onTracks: { _ in nil },
            onArtworkMap: {
                defer { bDone.signal() }
                return ["fresh list": (id: "p.restB", url: URL(fileURLWithPath: coverB).absoluteString)]
            },
            onPlaylistCover: nil
        )
        let pageJSON = #"{"ok":true,"op":"slice.libraryPlaylists","generation":1,"total":1,"items":[{"id":"pl1","title":"Bridge List","kind":"playlist"}],"next_cursor":null,"library_instance":"inst-A"}"#
        let wire = BridgeLibraryReadsWire(["slice.libraryPlaylists": [pageJSON]])
        let artwork = ArtworkStore(cacheDir: dir, render: { path, _, h in
            let bytes = try? Data(contentsOf: URL(fileURLWithPath: path))
            let tag = (bytes == Data([0xFF, 0xD8, 0xFF, 0xE2])) ? "REST_B_IMAGE" : "OTHER"
            return Array(repeating: tag, count: h)
        })
        let scene = PlaylistsScene(
            backend: AppleScriptBackend(executable: "/usr/bin/true"),
            routing: routing,
            playlists: ["Old List"],
            sources: sourcesA,
            appQueue: AppQueueStore(),
            status: StatusStore(),
            actions: ActionRunner(status: StatusStore()),
            kittyEnabled: false,
            metaCache: temporaryPlaylistMetaCache().cache,
            artwork: artwork,
            makeProvider: {
                useBridge
                    ? BridgeMusicProvider(control: SourceAppControl(
                        path: "/nonexistent", transport: wire.transport, libraryTransport: wire.transport))
                    : nil
            },
            loadMusicAppPlaylists: { .success(names: ["Fresh List"], subscription: []) },
            makeSources: { _ in sourcesB }
        )

        // Start Epoch A's slow REST walk.
        _ = scene.tick(snapshot: idle)
        XCTAssertEqual(aEntered.wait(timeout: .now() + 2.0), .success)

        // Switch Music.app -> Bridge -> Music.app so Epoch B loads "Fresh List" and kicks sourcesB.
        useBridge = true
        _ = scene.tick(snapshot: idle)
        useBridge = false
        let reloadDeadline = Date().addingTimeInterval(2.0)
        while Date() < reloadDeadline {
            _ = scene.tick(snapshot: idle)
            if scene.render(frame: frame, snapshot: idle).contains("Fresh List") { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        // Kick Epoch B's REST walk and wait for B to finish writing `artMapInbox`.
        _ = scene.tick(snapshot: idle)
        XCTAssertEqual(bDone.wait(timeout: .now() + 2.0), .success)
        // NOW release stale Epoch A BEFORE draining `tick()` — A completes AFTER B!
        aRelease.signal()
        XCTAssertEqual(aDone.wait(timeout: .now() + 2.0), .success)
        Thread.sleep(forTimeInterval: 0.02)

        // Drain: Epoch B's REST cover must survive and render!
        let renderDeadline = Date().addingTimeInterval(2.0)
        var rendered = ""
        while Date() < renderDeadline {
            _ = scene.tick(snapshot: idle)
            rendered = scene.render(frame: frame, snapshot: idle)
            if rendered.contains("REST_B_IMAGE") { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(rendered.contains("REST_B_IMAGE"),
                      "Stale Epoch A REST response must not overwrite Epoch B's fresh artwork map")
    }

    func testDJBoxModelCursorMovementMidTextEditingAndViewportWindow() {
        var m = DJBoxModel()
        for ch in "90s trp hop" { _ = m.handle(ch == " " ? .space : .char(ch)) }
        XCTAssertEqual(m.text, "90s trp hop")
        XCTAssertEqual(m.cursor, 11)

        // Move left 5 chars (between 'r' and 'p') and insert 'i' -> "90s trip hop"!
        for _ in 0..<5 { XCTAssertTrue(m.handle(.left).changed) }
        XCTAssertEqual(m.cursor, 6)
        XCTAssertTrue(m.handle(.char("i")).changed)
        XCTAssertEqual(m.text, "90s trip hop")
        XCTAssertEqual(m.cursor, 7)

        // Home (Ctrl-A) and forward-delete (.delete) + Ctrl-D.
        XCTAssertTrue(m.handle(.char("\u{01}")).changed)
        XCTAssertEqual(m.cursor, 0)
        XCTAssertFalse(m.handle(.left).changed)
        XCTAssertTrue(m.handle(.delete).changed) // removes '9'
        XCTAssertEqual(m.text, "0s trip hop")
        XCTAssertEqual(m.cursor, 0)
        XCTAssertTrue(m.handle(.char("8")).changed)
        XCTAssertEqual(m.text, "80s trip hop")

        // End (Ctrl-E), move left 4, Ctrl-K kills to end (" hop").
        XCTAssertTrue(m.handle(.end).changed)
        XCTAssertEqual(m.cursor, 12)
        XCTAssertFalse(m.handle(.right).changed)
        for _ in 0..<4 { _ = m.handle(.left) }
        XCTAssertTrue(m.handle(.char("\u{0B}")).changed)
        XCTAssertEqual(m.text, "80s trip")
        XCTAssertEqual(m.cursor, 8)

        // Ctrl-W deletes previous word ("trip").
        XCTAssertTrue(m.handle(.char("\u{17}")).changed)
        XCTAssertEqual(m.text, "80s ")
        XCTAssertEqual(m.cursor, 4)

        // Ctrl-U kills to start of line.
        XCTAssertTrue(m.handle(.char("\u{15}")).changed)
        XCTAssertEqual(m.text, "")
        XCTAssertEqual(m.cursor, 0)

        // Mid-text editing while a request is in flight cancels the in-flight request,
        // while pure cursor movement does not.
        for ch in "jazz" { _ = m.handle(.char(ch)) }
        _ = m.handle(.enter)
        XCTAssertEqual(m.stage, .reading)
        XCTAssertTrue(m.handle(.left).changed)
        XCTAssertEqual(m.stage, .reading, "Pure cursor movement must not drop an in-flight request")
        XCTAssertTrue(m.handle(.char("\u{04}")).changed) // Ctrl-D deletes 'z'
        XCTAssertEqual(m.text, "jaz")
        XCTAssertEqual(m.stage, .typing, "Forward-delete edit must cancel in-flight request")

        // I1 + Optional #3: Unicode grapheme composition (decomposed accents, mid-text
        // combining mark, ZWJ emoji) must keep cursor strictly valid (never crash Backspace),
        // and C1 controls (U+0080...U+009F) must be rejected.
        var u = DJBoxModel()
        XCTAssertTrue(u.handle(.char("e")).changed)
        XCTAssertTrue(u.handle(.char("\u{0301}")).changed) // combines into "é" (1 grapheme)
        XCTAssertEqual(u.text.count, 1)
        XCTAssertEqual(u.cursor, 1)
        XCTAssertTrue(u.handle(.char("\u{7F}")).changed)   // Backspace must not crash
        XCTAssertEqual(u.text, "")
        XCTAssertEqual(u.cursor, 0)

        // Mid-text composition: "ea", left to 1, insert combining acute -> "éa", cursor 1.
        _ = u.handle(.char("e"))
        _ = u.handle(.char("a"))
        _ = u.handle(.left)
        _ = u.handle(.char("\u{0301}"))
        XCTAssertEqual(u.text.count, 2)
        XCTAssertEqual(u.cursor, 1)
        XCTAssertTrue(u.handle(.delete).changed) // deletes "a"
        XCTAssertEqual(u.text.count, 1)

        // Emoji ZWJ sequence: "👨" + ZWJ + "💻" stays in bounds and backspaces cleanly.
        var em = DJBoxModel()
        _ = em.handle(.char("\u{1F468}"))
        _ = em.handle(.char("\u{200D}"))
        _ = em.handle(.char("\u{1F4BB}"))
        XCTAssertLessThanOrEqual(em.cursor, em.text.count)
        XCTAssertTrue(em.handle(.char("\u{7F}")).changed)
        XCTAssertLessThanOrEqual(em.cursor, em.text.count)

        // C1 control scalar rejected.
        XCTAssertFalse(em.handle(.char("\u{0085}")).changed)
        XCTAssertFalse(em.handle(.char("\u{009B}")).changed)

        // I2 + Optional #1: Viewport window strictly fits within `maxCells` AND shows
        // visible characters on BOTH sides of the caret when editing mid-prompt.
        let longText = "mix radiohead in rainbows and the king of limbs and play"
        for pos in [0, 5, 25, longText.count] {
            let win = DJBoxModel.visibleWindow(text: longText, cursor: pos, maxCells: 20)
            XCTAssertLessThanOrEqual(win.visibleWidth, 20, "Viewport overflowed maxCells at cursor \(pos)")
            XCTAssertEqual(win.visibleWidth, terminalDisplayWidth(win.before) + 1 + terminalDisplayWidth(win.after))
        }
        let midWin = DJBoxModel.visibleWindow(text: longText, cursor: 25, maxCells: 20)
        let beforeChars = midWin.before.replacingOccurrences(of: "\u{2026}", with: "")
        let afterChars = midWin.after.replacingOccurrences(of: "\u{2026}", with: "")
        XCTAssertFalse(beforeChars.isEmpty, "Mid-prompt viewport must show text before the caret")
        XCTAssertFalse(afterChars.isEmpty, "Mid-prompt viewport must show text immediately after the caret")
        let charAt25 = String(Array(longText)[25])
        XCTAssertTrue(afterChars.hasPrefix(charAt25), "Character immediately after caret must be visible")

        // Ultra-narrow viewport (`maxCells == 2`) never overflows its budget.
        let narrowWin = DJBoxModel.visibleWindow(text: "abc", cursor: 1, maxCells: 2)
        XCTAssertLessThanOrEqual(narrowWin.visibleWidth, 2)

        // Wide CJK characters stay within maxCells too.
        let cjkWin = DJBoxModel.visibleWindow(text: "日本語アルバム名テスト", cursor: 5, maxCells: 10)
        XCTAssertLessThanOrEqual(cjkWin.visibleWidth, 10)
    }

    func testTerminalParsesForwardDeleteEscapeSequence() {
        KeyPress.resetInputForTesting()
        defer { KeyPress.resetInputForTesting() }
        let bytes: [UInt8] = [0x1B, 0x5B, 0x33, 0x7E] // ESC [ 3 ~
        var idx = 0
        KeyPress.input = KeyPress.ByteInput(
            next: { guard idx < bytes.count else { return nil }; defer { idx += 1 }; return bytes[idx] },
            nextWithin: { _ in guard idx < bytes.count else { return nil }; defer { idx += 1 }; return bytes[idx] }
        )
        XCTAssertEqual(KeyPress.read(), .delete)
    }

    func testMultiGenrePickerBalancesRareGenresDeduplicatesHybridsAndWorksEndToEnd() async {
        // Negation vs real genre "No Wave" on multi-genre prompts (including I3 quotes, Unicode & polite suffix).
        let okNoWave = DJBackedReader(backend: PolishScriptedBackend(
            DJRawCard(kind: "genreMix", genres: ["Jazz", "No Wave"])))
        let rNoWave = await okNoWave.read("jazz, no wave")
        XCTAssertEqual(rNoWave, .card(DJCard(kind: .genreMix, genres: ["Jazz", "No Wave"])))
        let rNoWavePlease = await okNoWave.read("jazz, no wave please")
        XCTAssertEqual(rNoWavePlease, .card(DJCard(kind: .genreMix, genres: ["Jazz", "No Wave"])))

        let negReader = DJBackedReader(backend: PolishScriptedBackend(
            DJRawCard(kind: "genreMix", genres: ["Jazz", "Fusion"])))
        let rNeg1 = await negReader.read("jazz, fusion, not rock")
        XCTAssertEqual(rNeg1, .card(.unsupported))
        let rNeg2 = await negReader.read("jazz, fusion, no rock")
        XCTAssertEqual(rNeg2, .card(.unsupported))
        let rNegQuoted = await negReader.read("jazz and soul but no \"rock\"")
        XCTAssertEqual(rNegQuoted, .card(.unsupported))
        let rNegUnicode = await negReader.read("jazz and soul no Électro")
        XCTAssertEqual(rNegUnicode, .card(.unsupported))

        // I2: Unambiguous 6-genre comma-separated or conjunction prompt truncated to 5 fails closed,
        // while valid 5-genre prompts with polite framing or compound genre names pass!
        let fiveCard = DJRawCard(kind: "genreMix", genres: ["Jazz", "Rock", "Soul", "Funk", "Blues"])
        let truncReader = DJBackedReader(backend: PolishScriptedBackend(fiveCard))
        let r6Comma = await truncReader.read("jazz, rock, soul, funk, blues, reggae")
        XCTAssertEqual(r6Comma, .card(.unsupported))
        let r6And = await truncReader.read("jazz, rock, soul, funk, blues and reggae")
        XCTAssertEqual(r6And, .card(.unsupported))
        let r6AndPlease = await truncReader.read("jazz, rock, soul, funk, blues and reggae, please")
        XCTAssertEqual(r6AndPlease, .card(.unsupported))
        let r6AndGluedPlease = await truncReader.read("jazz, rock, soul, funk, blues and reggae please")
        XCTAssertEqual(r6AndGluedPlease, .card(.unsupported))
        let r5Trail = await truncReader.read("jazz, rock, soul, funk, blues, please")
        XCTAssertEqual(r5Trail, .card(DJCard(kind: .genreMix, genres: ["Jazz", "Rock", "Soul", "Funk", "Blues"])))
        let r5Lead = await truncReader.read("please, jazz, rock, soul, funk, blues")
        XCTAssertEqual(r5Lead, .card(DJCard(kind: .genreMix, genres: ["Jazz", "Rock", "Soul", "Funk", "Blues"])))
        let rnbReader = DJBackedReader(backend: PolishScriptedBackend(
            DJRawCard(kind: "genreMix", genres: ["Jazz", "Rock", "Soul", "Funk", "Rhythm and Blues"])))
        let r5RnB = await rnbReader.read("jazz, rock, soul, funk, rhythm and blues")
        XCTAssertEqual(r5RnB, .card(DJCard(kind: .genreMix, genres: ["Jazz", "Rock", "Soul", "Funk", "Rhythm and Blues"])))
        let r5RnBPlease = await rnbReader.read("jazz, rock, soul, funk, rhythm and blues please")
        XCTAssertEqual(r5RnBPlease, .card(DJCard(kind: .genreMix, genres: ["Jazz", "Rock", "Soul", "Funk", "Rhythm and Blues"])))

        // Balanced sampling across Jazz (4), Fusion (2), Rock (4) with limit 6 -> 2 of each!
        let songs = [
            DJLibraryCatalogSong(persistentID: pid(1), name: "J1", artist: "A", album: "A", genre: "Jazz"),
            DJLibraryCatalogSong(persistentID: pid(2), name: "J2", artist: "A", album: "A", genre: "Jazz"),
            DJLibraryCatalogSong(persistentID: pid(3), name: "J3", artist: "A", album: "A", genre: "Jazz"),
            DJLibraryCatalogSong(persistentID: pid(4), name: "J4", artist: "A", album: "A", genre: "Jazz"),
            DJLibraryCatalogSong(persistentID: pid(5), name: "F1", artist: "B", album: "B", genre: "Fusion"),
            DJLibraryCatalogSong(persistentID: pid(6), name: "F2", artist: "B", album: "B", genre: "Fusion"),
            DJLibraryCatalogSong(persistentID: pid(7), name: "R1", artist: "C", album: "C", genre: "Rock"),
            DJLibraryCatalogSong(persistentID: pid(8), name: "R2", artist: "C", album: "C", genre: "Rock"),
            DJLibraryCatalogSong(persistentID: pid(9), name: "R3", artist: "C", album: "C", genre: "Rock"),
            DJLibraryCatalogSong(persistentID: pid(10), name: "R4", artist: "C", album: "C", genre: "Rock"),
        ]
        let pick = djPickMultiGenre(songs, genres: ["Jazz", "Fusion", "Rock"],
                                    limit: 6, shuffler: PolishIdentityShuffle())
        guard case .picked(let chosen) = pick else {
            return XCTFail("expected .picked, got \(pick)")
        }
        XCTAssertEqual(chosen.count, 6)
        XCTAssertEqual(Set(chosen.map(\.persistentID)).count, 6, "Must never duplicate tracks")
        XCTAssertEqual(chosen.filter { $0.genre == "Jazz" }.count, 2)
        XCTAssertEqual(chosen.filter { $0.genre == "Fusion" }.count, 2)
        XCTAssertEqual(chosen.filter { $0.genre == "Rock" }.count, 2)
        XCTAssertEqual(djGenreMixLine(genres: ["Jazz", "Fusion", "Rock"], songs: chosen.count),
                       "Jazz, Fusion & Rock · 6 songs")

        // Hybrid track matching both Jazz & Rock never duplicates and still preserves Jazz-only track.
        let hybridSongs = [
            DJLibraryCatalogSong(persistentID: pid(1), name: "Jazz Rock Hybrid", artist: "A", album: "A", genre: "Jazz Rock"),
            DJLibraryCatalogSong(persistentID: pid(2), name: "Pure Jazz", artist: "B", album: "B", genre: "Jazz"),
        ]
        if case .picked(let hChosen) = djPickMultiGenre(hybridSongs, genres: ["Jazz", "Rock"],
                                                        limit: 2, shuffler: PolishIdentityShuffle()) {
            XCTAssertEqual(Set(hChosen.map(\.name)), ["Jazz Rock Hybrid", "Pure Jazz"])
        } else {
            XCTFail("expected .picked for hybrid songs")
        }

        // Missing genre fails closed naming the missing genre.
        XCTAssertEqual(djPickMultiGenre(songs, genres: ["Jazz", "Fusion", "Polka"],
                                        shuffler: PolishIdentityShuffle()),
                       .missingGenre("Polka"))

        // End-to-end DJHost open play for "jazz, fusion, rock".
        let payload = [
            [pid(1), pid(5), pid(7)].joined(separator: rs),
            ["J1", "F1", "R1"].joined(separator: rs),
            ["A", "B", "C"].joined(separator: rs),
            ["A", "B", "C"].joined(separator: rs),
            ["A", "B", "C"].joined(separator: rs),
            ["Jazz", "Fusion", "Rock"].joined(separator: rs),
            [pid(1), pid(5), pid(7)].joined(separator: rs),
        ].joined(separator: fs)
        let openRouting = makeRouting(mode: .musicApp, accepted: false)
        let played = NSMutableArray()
        let h = makeHost(routing: openRouting,
                         reader: PolishFixedReader(.card(DJCard(kind: .genreMix, genres: ["Jazz", "Fusion", "Rock"]))),
                         runScript: { _, _ in payload },
                         playedQueues: played)
        askAndWait(h.host, "jazz, fusion, rock")
        XCTAssertEqual(h.host.model.stage, .playing("Jazz, Fusion & Rock · 3 songs"))
        drain(h.actions)
        XCTAssertEqual(Set((played.firstObject as? AppQueue)?.tracks.map(\.name) ?? []), ["J1", "F1", "R1"])
    }

    #if canImport(FoundationModels)
    func testDJModelSchemaIncludesGenreMixAndAlbumMixAndDecodesGeneratedContent() throws {
        guard #available(macOS 26, *) else { return }
        _ = try DJModelSchema.make()
        XCTAssertTrue(DJModelSchema.kinds.contains("genreMix"))
        XCTAssertTrue(DJModelSchema.kinds.contains("albumMix"))

        let albumContent = try GeneratedContent(json: """
        {"kind":"albumMix","artist":"Radiohead","artists":null,"albums":["In Rainbows","King of Limbs"],"genre":null,"startYear":null,"endYear":null,"mood":null}
        """)
        let decodedAlbum = try DJAppleBackend.decode(albumContent)
        XCTAssertEqual(decodedAlbum.kind, "albumMix")
        XCTAssertEqual(decodedAlbum.artist, "Radiohead")
        XCTAssertEqual(decodedAlbum.albums, ["In Rainbows", "King of Limbs"])

        let genreContent = try GeneratedContent(json: """
        {"kind":"genreMix","artist":null,"artists":null,"albums":null,"genre":"Jazz Fusion","genres":null,"startYear":null,"endYear":null,"mood":null}
        """)
        let decodedGenre = try DJAppleBackend.decode(genreContent)
        XCTAssertEqual(decodedGenre.kind, "genreMix")
        XCTAssertEqual(decodedGenre.genre, "Jazz Fusion")

        let multiGenreContent = try GeneratedContent(json: """
        {"kind":"genreMix","artist":null,"artists":null,"albums":null,"genre":null,"genres":["Jazz","Fusion","Rock"],"startYear":null,"endYear":null,"mood":null}
        """)
        let decodedMultiGenre = try DJAppleBackend.decode(multiGenreContent)
        XCTAssertEqual(decodedMultiGenre.kind, "genreMix")
        XCTAssertEqual(decodedMultiGenre.genres, ["Jazz", "Fusion", "Rock"])
        XCTAssertEqual(DJCard.validated(decodedMultiGenre),
                       DJCard(kind: .genreMix, genres: ["Jazz", "Fusion", "Rock"]))
    }
    #endif

    func testAlbumHallucinationGuardAndMoodResidualGenreRecovery() async {
        // 1. Hallucinated albums not present in the user's prompt fail closed as .unsupported.
        let halluReader = DJBackedReader(backend: PolishScriptedBackend(
            DJRawCard(kind: "albumMix", artist: "Radiohead", albums: ["In Rainbows", "Kid A"])))
        let rHallu = await halluReader.read("a mix of Radiohead albums")
        XCTAssertEqual(rHallu, .card(.unsupported))

        // I2: Self-titled artist-name echo on generic artist-albums prompts fails closed
        // (both with `artist` populated and with `artist == nil`).
        let selfTitledEchoWithArtist = DJBackedReader(backend: PolishScriptedBackend(
            DJRawCard(kind: "albumMix", artist: "Metallica", albums: ["Metallica"])))
        let rSelfEcho1 = await selfTitledEchoWithArtist.read("a mix of Metallica albums")
        XCTAssertEqual(rSelfEcho1, .card(.unsupported))

        let selfTitledEchoNoArtist = DJBackedReader(backend: PolishScriptedBackend(
            DJRawCard(kind: "albumMix", artist: nil, albums: ["Radiohead"])))
        let rSelfEcho2 = await selfTitledEchoNoArtist.read("a mix of Radiohead albums")
        XCTAssertEqual(rSelfEcho2, .card(.unsupported))

        // Round 2 I3: Reversed artist-less self-titled phrasing ("play albums by Metallica",
        // "a mix of albums from Metallica") also fails closed.
        let metallicaNoArtist = DJBackedReader(backend: PolishScriptedBackend(
            DJRawCard(kind: "albumMix", artist: nil, albums: ["Metallica"])))
        let rSelfRev1 = await metallicaNoArtist.read("play albums by Metallica")
        XCTAssertEqual(rSelfRev1, .card(.unsupported))
        let rSelfRev2 = await metallicaNoArtist.read("a mix of albums from Metallica")
        XCTAssertEqual(rSelfRev2, .card(.unsupported))

        // I2: Explicit self-titled or repeated-title album requests still pass!
        let rExplicitSelfTitled = await selfTitledEchoWithArtist.read("play Metallica's self-titled album")
        XCTAssertEqual(rExplicitSelfTitled, .card(DJCard(kind: .albumMix, artist: "Metallica", albums: ["Metallica"])))
        let rRepeatedSelfTitled = await selfTitledEchoWithArtist.read("play Metallica Metallica")
        XCTAssertEqual(rRepeatedSelfTitled, .card(DJCard(kind: .albumMix, artist: "Metallica", albums: ["Metallica"])))

        // Hallucinated edition qualifier not in prompt fails closed.
        let halluEditionReader = DJBackedReader(backend: PolishScriptedBackend(
            DJRawCard(kind: "albumMix", artist: "Radiohead", albums: ["In Rainbows (Deluxe Edition)"])))
        let rHalluEd = await halluEditionReader.read("play In Rainbows")
        XCTAssertEqual(rHalluEd, .card(.unsupported))

        // Grounded albums pass, including leading "The "/"A " (O1), diacritics, apostrophes, "&"/"and", and "( )".
        let groundedReader = DJBackedReader(backend: PolishScriptedBackend(
            DJRawCard(kind: "albumMix", artist: "Radiohead", albums: ["In Rainbows", "The King of Limbs"])))
        let rGrounded = await groundedReader.read("mix radiohead in rainbows and king of limbs and play")
        XCTAssertEqual(rGrounded, .card(DJCard(kind: .albumMix, artist: "Radiohead",
                                               albums: ["In Rainbows", "The King of Limbs"])))

        let leadingAReader = DJBackedReader(backend: PolishScriptedBackend(
            DJRawCard(kind: "albumMix", artist: "Radiohead", albums: ["A Moon Shaped Pool"])))
        let rLeadingA = await leadingAReader.read("play Radiohead Moon Shaped Pool")
        XCTAssertEqual(rLeadingA, .card(DJCard(kind: .albumMix, artist: "Radiohead",
                                               albums: ["A Moon Shaped Pool"])))

        XCTAssertTrue(djAlbumMentionedInPrompt(album: "Ágætis byrjun", prompt: "play Sigur Ros Agaetis Byrjun"))
        XCTAssertTrue(djAlbumMentionedInPrompt(album: "Don't Smile at Me", prompt: "play dont smile at me"))
        XCTAssertTrue(djAlbumMentionedInPrompt(album: "Speakerboxxx & The Love Below",
                                               prompt: "play Speakerboxxx and The Love Below"))
        XCTAssertTrue(djAlbumMentionedInPrompt(album: "( )", prompt: "play ( )"))
        XCTAssertFalse(djAlbumMentionedInPrompt(album: "( )", prompt: "play Sigur Ros albums"))

        // 2. Mood residual genre recovery catches dropped genres without touching pure mood/activity prompts.
        let lateNightReader = DJBackedReader(backend: PolishScriptedBackend(
            DJRawCard(kind: "moodMix", mood: "lateNight")))
        let rMoodJazz = await lateNightReader.read("chill late night jazz")
        XCTAssertEqual(rMoodJazz, .card(DJCard(kind: .moodMix, genre: "jazz", mood: .lateNight)))

        let upbeatReader = DJBackedReader(backend: PolishScriptedBackend(
            DJRawCard(kind: "moodMix", mood: "upbeat")))
        let rMoodElec = await upbeatReader.read("upbeat workout electronic")
        XCTAssertEqual(rMoodElec, .card(DJCard(kind: .moodMix, genre: "electronic", mood: .upbeat)))

        // I1 + Round 2 O1: Reader-to-picker consistency for ampersand & slash genres ("R&B", "R&B/Soul", "Drum & Bass")!
        let rMoodRnB = await lateNightReader.read("late night R&B")
        XCTAssertEqual(rMoodRnB, .card(DJCard(kind: .moodMix, genre: "R&B", mood: .lateNight)))
        let rMoodRnBSoul = await lateNightReader.read("late night R&B/Soul")
        XCTAssertEqual(rMoodRnBSoul, .card(DJCard(kind: .moodMix, genre: "R&B/Soul", mood: .lateNight)))
        let workoutReader = DJBackedReader(backend: PolishScriptedBackend(
            DJRawCard(kind: "moodMix", mood: "workout")))
        let rMoodDnB = await workoutReader.read("workout drum & bass")
        XCTAssertEqual(rMoodDnB, .card(DJCard(kind: .moodMix, genre: "Drum & Bass", mood: .workout)))

        let ampersandMoodSongs = [
            DJLibraryMoodSong(persistentID: pid(1), name: "Smooth Track", artist: "A", album: "A",
                              genre: "R&B", grouping: "", comment: "", bpm: nil),
            DJLibraryMoodSong(persistentID: pid(2), name: "Soulful Track", artist: "B", album: "B",
                              genre: "R&B/Soul", grouping: "", comment: "", bpm: nil),
            DJLibraryMoodSong(persistentID: pid(3), name: "Spelled Track", artist: "C", album: "C",
                              genre: "R and B", grouping: "", comment: "", bpm: nil),
            DJLibraryMoodSong(persistentID: pid(4), name: "DnB Amp", artist: "D", album: "D",
                              genre: "Drum & Bass", grouping: "", comment: "", bpm: nil),
            DJLibraryMoodSong(persistentID: pid(5), name: "DnB And", artist: "E", album: "E",
                              genre: "Drum and Bass", grouping: "", comment: "", bpm: nil),
        ]
        if case .card(let rnbCard) = rMoodRnB, let mood = rnbCard.mood {
            let pickedRnB = djPickMood(ampersandMoodSongs, mood: mood, genre: rnbCard.genre,
                                       shuffler: PolishIdentityShuffle())
            XCTAssertEqual(Set(pickedRnB.picked.map(\.name)), ["Smooth Track", "Soulful Track", "Spelled Track"])
        } else {
            XCTFail("Expected recovered R&B mood card")
        }
        if case .card(let dnbCard) = rMoodDnB, let mood = dnbCard.mood {
            let pickedDnB = djPickMood(ampersandMoodSongs, mood: mood, genre: dnbCard.genre,
                                       shuffler: PolishIdentityShuffle())
            XCTAssertEqual(Set(pickedDnB.picked.map(\.name)), ["DnB Amp", "DnB And"])
        } else {
            XCTFail("Expected recovered Drum & Bass mood card")
        }

        // Preserves compound "soft rock", trims boundary conjunctions, tolerates trailing ", please".
        XCTAssertEqual(djRecoverResidualMoodGenre(from: "chill, soft rock"), "soft rock")
        XCTAssertEqual(djRecoverResidualMoodGenre(from: "chill and mellow jazz"), "jazz")
        XCTAssertEqual(djRecoverResidualMoodGenre(from: "chill late night jazz, please"), "jazz")
        XCTAssertEqual(djRecoverResidualMoodGenre(from: "chill jazz fusion"), "jazz fusion")

        // Pure mood / activity prompts stay .pureMood (never fabricate fake genres).
        let chillReader = DJBackedReader(backend: PolishScriptedBackend(
            DJRawCard(kind: "moodMix", mood: "chill")))
        let rPureFocus = await chillReader.read("mellow focus")
        XCTAssertEqual(rPureFocus, .card(DJCard(kind: .moodMix, genre: nil, mood: .chill)))
        let rPureStudy = await chillReader.read("chill music for studying")
        XCTAssertEqual(rPureStudy, .card(DJCard(kind: .moodMix, genre: nil, mood: .chill)))
        let rPureRainy = await chillReader.read("sad rainy day songs")
        XCTAssertEqual(rPureRainy, .card(DJCard(kind: .moodMix, genre: nil, mood: .chill)))
        XCTAssertEqual(djAnalyzeResidualMoodGenre(from: "chillout music"), .pureMood)

        // I3 + Round 2 I1/I2: Multi-genre mood prompts fail closed at the reader level as .unsupported
        // even when the model retains one genre or when unknown framing clauses appear before/after.
        let rMultiMoodComma = await chillReader.read("chill jazz, rock")
        XCTAssertEqual(rMultiMoodComma, .card(.unsupported))
        let rMultiMoodAnd = await lateNightReader.read("chill late night jazz and soul")
        XCTAssertEqual(rMultiMoodAnd, .card(.unsupported))
        let rMultiMoodMixed = await chillReader.read("chill jazz, fusion and rock")
        XCTAssertEqual(rMultiMoodMixed, .card(.unsupported))
        let rMultiMoodCompound = await chillReader.read("chill jazz and rhythm and blues")
        XCTAssertEqual(rMultiMoodCompound, .card(.unsupported))
        let rMultiMoodLeadingFraming = await chillReader.read("yo friend, chill jazz, rock")
        XCTAssertEqual(rMultiMoodLeadingFraming, .card(.unsupported))
        let rMultiMoodTrailingFraming = await chillReader.read("chill jazz, rock, cheers")
        XCTAssertEqual(rMultiMoodTrailingFraming, .card(.unsupported))
        let rMultiMoodThanks = await chillReader.read("chill jazz, rock, thanks")
        XCTAssertEqual(rMultiMoodThanks, .card(.unsupported))

        // Round 2 I1: Partially populated model card retaining only one genre still fails closed!
        let partialMoodReader = DJBackedReader(backend: PolishScriptedBackend(
            DJRawCard(kind: "moodMix", genre: "Jazz", mood: "chill")))
        let rPartialMultiMood = await partialMoodReader.read("chill jazz and soul")
        XCTAssertEqual(rPartialMultiMood, .card(.unsupported))
        let rPartialMultiComma = await partialMoodReader.read("chill jazz, rock, cheers")
        XCTAssertEqual(rPartialMultiComma, .card(.unsupported))

        // Existing model-supplied genre is preserved untouched on valid single-genre mood prompts.
        let explicitMoodReader = DJBackedReader(backend: PolishScriptedBackend(
            DJRawCard(kind: "moodMix", genre: "Bossa Nova", mood: "chill")))
        let rExplicit = await explicitMoodReader.read("chill late night jazz")
        XCTAssertEqual(rExplicit, .card(DJCard(kind: .moodMix, genre: "Bossa Nova", mood: .chill)))
    }

    func testTrialReminderTextAndOutputTabRendering() {
        // Days 1-10: silent (`text` empty).
        let earlyTrial = SpanDACLicenceInfo(status: ["licence": ["serving": true, "state": "trial", "text": ""]])
        XCTAssertNil(earlyTrial?.trialReminderText)

        // Days 11-14: subtle reminder carried cleanly, ANSI/control sanitized.
        let lateTrial = SpanDACLicenceInfo(status: [
            "licence": ["serving": true, "state": "trial", "text": "Trial: 3 days left"]
        ])
        XCTAssertEqual(lateTrial?.trialReminderText, "Trial: 3 days left")

        let dirtyTrial = SpanDACLicenceInfo(status: [
            "licence": ["serving": true, "state": "trial", "text": "\u{1B}[31mTrial:\n 2\tdays left\u{1B}[0m"]
        ])
        XCTAssertEqual(dirtyTrial?.trialReminderText, "Trial: 2 days left")

        // Licensed and expired states never emit a trial reminder.
        let licensed = SpanDACLicenceInfo(status: [
            "licence": ["serving": true, "state": "licensed", "text": "Licensed"]
        ])
        XCTAssertNil(licensed?.trialReminderText)
        let expired = SpanDACLicenceInfo(status: [
            "licence": ["serving": false, "state": "trial_expired", "text": "Your 14-day trial ended."]
        ])
        XCTAssertNil(expired?.trialReminderText)

        // Round 2 I1: Non-serving expired-trial messages also sanitize ANSI escapes and newlines
        // (both through SpanDACLicenceInfo(status:) and direct spanDACNotLicensedLine(_:)).
        let dirtyExpired = SpanDACLicenceInfo(status: [
            "licence": ["serving": false, "state": "trial_expired",
                        "text": "\u{1B}[31mYour 14-day trial ended.\n\u{1B}]0;evil\u{07}Activate in Companion.\u{1B}[0m"]
        ])
        XCTAssertEqual(dirtyExpired?.text, "Your 14-day trial ended. Activate in Companion.")
        let notLicensedLine = spanDACNotLicensedLine("\u{1B}[31mTrial ended.\n\tEnter key.\u{1B}[0m")
        XCTAssertFalse(notLicensedLine.contains("\u{1B}"))
        XCTAssertFalse(notLicensedLine.contains("\n"))
        XCTAssertTrue(notLicensedLine.hasSuffix("Trial ended. Enter key."))

        let onlyEscapesExpired = SpanDACLicenceInfo(status: [
            "licence": ["serving": false, "state": "trial_expired", "text": "\u{1B}[31m\n\u{1B}[0m"]
        ])
        XCTAssertEqual(onlyEscapesExpired?.text, SpanDACLicenceInfo.unreadableText)

        // SpeakersScene Output tab renders the days 11-14 reminder under This Mac,
        // and clears it cleanly once licensed (or silent days 1-10).
        let routing = makeRouting(mode: .musicApp, accepted: true)
        let status = StatusStore()
        let scene = SpeakersScene(
            backend: AppleScriptBackend(executable: "/usr/bin/true"),
            status: status,
            actions: ActionRunner(status: status),
            routing: routing,
            confirmMusicAppPaused: { true },
            macName: "Studio Mac",
            fetchSpeakers: { [] },
            fetchEQ: { _ in EQSnapshot(enabled: false, current: nil, presets: []) },
            macSocketExists: { false }
        )
        let snap = NowPlayingSnapshot(outcome: .stopped, history: [], surrounding: [])
        let frame = shellLayout(width: 100, height: 30)

        scene.deliverMacStatusForTest(readiness: .ready, output: nil, trialReminder: "Trial: 3 days left")
        XCTAssertTrue(scene.tick(snapshot: snap))
        let renderedTrial = scene.render(frame: frame, snapshot: snap)
        XCTAssertTrue(renderedTrial.contains("Trial: 3 days left"),
                      "Output tab should show the subtle days 11-14 trial reminder under This Mac")

        scene.deliverMacStatusForTest(readiness: .ready, output: nil, trialReminder: nil)
        XCTAssertTrue(scene.tick(snapshot: snap))
        let renderedLicensed = scene.render(frame: frame, snapshot: snap)
        XCTAssertFalse(renderedLicensed.contains("Trial: 3 days left"),
                       "Output tab must clear the trial reminder once licensed or silent")

        // I2: At 80 columns with active Mac DAC route evidence occupying `secondLine`,
        // the trial reminder renders on its own dim line so neither message truncates away!
        let narrowRouting = makeRouting(mode: .musicApp, accepted: true)
        narrowRouting.macRouteStore.set(true)
        let narrowScene = SpeakersScene(
            backend: AppleScriptBackend(executable: "/usr/bin/true"),
            status: status,
            actions: ActionRunner(status: status),
            routing: narrowRouting,
            confirmMusicAppPaused: { true },
            macName: "Anthony's MacBook!",
            fetchSpeakers: { [] },
            fetchEQ: { _ in EQSnapshot(enabled: false, current: nil, presets: []) },
            macSocketExists: { false }
        )
        narrowScene.macRouteEvidenceLine = { "converted to 192 kHz: DAC limit — rate unconfirmed" }
        narrowScene.deliverMacStatusForTest(readiness: .ready,
                                            output: SourceOutputInfo(dac: .connected, name: "SSL 2+", maxRateHz: 192000),
                                            trialReminder: "Trial: 3 days left")
        XCTAssertTrue(narrowScene.tick(snapshot: snap))
        let renderedNarrow = narrowScene.render(frame: shellLayout(width: 80, height: 30), snapshot: snap)
        XCTAssertTrue(renderedNarrow.contains("converted to 192 kHz"),
                      "Active DAC evidence must stay visible at 80 columns")
        XCTAssertTrue(renderedNarrow.contains("Trial: 3 days left"),
                      "Trial reminder must stay visible on its own dim line at 80 columns alongside long DAC evidence")
    }
}
