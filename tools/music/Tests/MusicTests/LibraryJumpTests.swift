// tools/music/Tests/MusicTests/LibraryJumpTests.swift
import XCTest
@testable import music

final class LibraryJumpTests: XCTestCase {

    private let idle = NowPlayingSnapshot(outcome: .stopped, history: [], surrounding: [])
    private let frame = shellLayout(width: 100, height: 30)

    private func makeRouting(_ mode: PlaybackMode,
                             transport: @escaping (String, String) throws -> String = { _, _ in
                                 #"{"ok":true,"op":"slice.status","status":{"playback":"idle","contract":3,"authorization":"authorized","capabilities":[]}}"#
                             }) -> (RoutingCoordinator, PlaybackModeStore) {
        let dir = NSTemporaryDirectory() + "jump-mode-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let store = PlaybackModeStore(path: dir + "/mode.json")
        store.set(mode)
        let dataStore = DataProviderStore(path: dir + "/data.json")
        let rc = RoutingCoordinator(
            store: store,
            surface: .tui,
            dataStore: dataStore,
            makeSourceFor: { m in m.networkSourceID == nil ? SourceAppClient(path: "/nonexistent", transport: transport) : .failing(.notPaired) },
            makeDataClient: { SourceAppClient(path: "/nonexistent", transport: transport) },
            starter: NeverStartsMacSpanDAC()
        )
        return (rc, store)
    }

    private func makeNowPlaying(mode: PlaybackMode = .musicApp,
                                status: StatusStore = StatusStore(),
                                jumpToasts: JumpToastTracker = JumpToastTracker()) -> NowPlayingScene {
        let (rc, _) = makeRouting(mode)
        let scene = NowPlayingScene(
            backend: AppleScriptBackend(executable: "/usr/bin/true"),
            appQueue: AppQueueStore(),
            status: status,
            actions: ActionRunner(status: status),
            routing: rc,
            restArtworkAPI: nil,
            kittyEnabled: false
        )
        scene.jumpToasts = jumpToasts
        return scene
    }

    private func makeLibrary(routing: RoutingCoordinator,
                             status: StatusStore,
                             jumpToasts: JumpToastTracker = JumpToastTracker(),
                             artists: [LibraryArtist] = [],
                             albums: [LibraryAlbum] = [],
                             artistAlbums: [String: [LibraryAlbum]] = [:],
                             albumTracks: [String: [String]] = [:],
                             artistsSucceed: Bool = true,
                             albumsSucceed: Bool = true,
                             onArtistsHook: ((([LibraryArtist]) -> Bool) -> Bool)? = nil,
                             onAlbumsHook: ((([LibraryAlbum]) -> Bool) -> Bool)? = nil,
                             makeProvider: @escaping () -> MusicDataProvider? = { nil }) -> LibraryScene {
        let sources = LibraryDataSources(
            onAlbums: { page in
                if let hook = onAlbumsHook { return hook(page) }
                guard albumsSucceed else { return false }
                return albums.isEmpty ? true : page(albums)
            },
            onSongs: { _ in true },
            onArtists: { page in
                if let hook = onArtistsHook { return hook(page) }
                guard artistsSucceed else { return false }
                return artists.isEmpty ? true : page(artists)
            },
            onAlbumTracks: { title, _ in albumTracks[title] ?? [] },
            onArtistAlbums: { artistID in artistAlbums[artistID] ?? [] },
            onAlbumCover: { _ in nil }
        )
        let lib = LibraryScene(
            backend: AppleScriptBackend(executable: "/usr/bin/true"),
            routing: routing,
            sources: sources,
            appQueue: AppQueueStore(),
            status: status,
            actions: ActionRunner(status: status),
            makeProvider: makeProvider,
            warmUpSleep: { _ in },
            resultCache: temporaryResultCache().cache
        )
        lib.jumpToasts = jumpToasts
        return lib
    }

    @discardableResult
    private func settle(_ scene: LibraryScene, timeout: TimeInterval = 3.0, until: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            _ = scene.tick(snapshot: idle)
            if until() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
        _ = scene.tick(snapshot: idle)
        return until()
    }

    // MARK: - Pure Key Resolution & Sanitization

    func testResolveLibraryJumpKeysMetadataAndSanitization() {
        let np = NowPlayingState(track: "Nude", artist: "Radiohead", album: "In Rainbows",
                                 duration: 255, position: 12, state: "playing")

        XCTAssertEqual(resolveLibraryJump(for: .char("a"), active: np), .jump(.artist(name: "Radiohead")))
        XCTAssertEqual(resolveLibraryJump(for: .char("A"), active: np), .jump(.artist(name: "Radiohead")))
        XCTAssertEqual(resolveLibraryJump(for: .char("b"), active: np), .jump(.album(title: "In Rainbows", artist: "Radiohead")))
        XCTAssertEqual(resolveLibraryJump(for: .char("B"), active: np), .jump(.album(title: "In Rainbows", artist: "Radiohead")))

        for other in [KeyPress.char("r"), .char("R"), .char("l"), .char("y"), .char("x"), .enter, .escape] {
            XCTAssertNil(resolveLibraryJump(for: other, active: np))
        }

        XCTAssertEqual(resolveLibraryJump(for: .char("a"), active: nil), .unavailable("Nothing playing."))
        XCTAssertEqual(resolveLibraryJump(for: .char("b"), active: nil), .unavailable("Nothing playing."))
        let emptyTrack = NowPlayingState(track: "   ", artist: "Radiohead", album: "In Rainbows", duration: 200, position: 0, state: "playing")
        XCTAssertEqual(resolveLibraryJump(for: .char("a"), active: emptyTrack), .unavailable("Nothing playing."))
        let noArtist = NowPlayingState(track: "Untitled", artist: " ", album: "In Rainbows", duration: 200, position: 0, state: "playing")
        XCTAssertEqual(resolveLibraryJump(for: .char("a"), active: noArtist), .unavailable("No artist metadata for this track."))
        let noAlbum = NowPlayingState(track: "Single", artist: "Radiohead", album: "", duration: 200, position: 0, state: "playing")
        XCTAssertEqual(resolveLibraryJump(for: .char("b"), active: noAlbum), .unavailable("No album metadata for this track."))

        let evil = LibraryJumpTarget.album(title: "Bad\u{1B}[31mTitle\u{1B}[0m", artist: "Art")
        XCTAssertEqual(evil.notFoundMessage, "'BadTitle' isn't in your library.")
        XCTAssertEqual(evil.ambiguousMessage, "Multiple 'BadTitle' albums in your library — open Library to choose.")
    }

    // MARK: - B2, I2, I3 & O1: Matching, Exact Duplicate Ambiguity, Unicode & Non-Wrong-Artist Safety

    func testArtistAndAlbumMatchingPrecedenceExactDuplicatesAmbiguityAndUnicode() {
        XCTAssertEqual(primaryArtistName("Daft Punk feat. Pharrell Williams"), "daft punk")
        XCTAssertEqual(primaryArtistName("Disclosure (ft. Sam Smith)"), "disclosure")
        XCTAssertEqual(primaryArtistName("Four Tet [featuring Burial]"), "four tet")
        XCTAssertEqual(primaryArtistName("Little Feat"), "little feat")
        XCTAssertEqual(primaryArtistName("Leftfield"), "leftfield")
        XCTAssertEqual(primaryArtistName("Alice Cooper"), "alice cooper")

        let artists = [
            LibraryArtist(id: "ar-1", name: "Daft Punk"),
            LibraryArtist(id: "ar-2", name: "A\u{00A0}\tTribe  Called  Quest"),
            LibraryArtist(id: "ar-3", name: "Caf\u{00E9} Tacvba"),
            LibraryArtist(id: "ar-4", name: "Bj\u{00F6}rk"),
            LibraryArtist(id: "ar-5", name: "Little Feat"),
        ]
        XCTAssertEqual(matchLibraryArtist(name: "a tribe called quest", in: artists, authoritative: false), .matched(1))
        XCTAssertEqual(matchLibraryArtist(name: "Cafe\u{0301} Tacvba", in: artists, authoritative: false), .matched(2))
        XCTAssertEqual(matchLibraryArtist(name: "Bjork", in: artists, authoritative: true), .notFound)
        XCTAssertEqual(matchLibraryArtist(name: "Little Feat", in: artists, authoritative: true), .matched(4))
        XCTAssertEqual(matchLibraryArtist(name: "Daft Punk feat. Pharrell", in: artists, authoritative: false), .waitForMore)
        XCTAssertEqual(matchLibraryArtist(name: "Daft Punk feat. Pharrell", in: artists, authoritative: true), .matched(0))

        // I2: Multiple exact normalized artist IDs return .ambiguous instead of picking index 0!
        let dupArtists = [
            LibraryArtist(id: "b.ar1", name: "Radiohead"),
            LibraryArtist(id: "b.ar2", name: " radiohead "),
        ]
        XCTAssertEqual(matchLibraryArtist(name: "Radiohead", in: dupArtists, authoritative: false), .ambiguous)
        XCTAssertEqual(matchLibraryArtist(name: "Radiohead", in: dupArtists, authoritative: true), .ambiguous)

        // I2: Multiple exact normalized (title, artist) album IDs return .ambiguous instead of picking index 0!
        let dupExactAlbums = [
            LibraryAlbum(id: "b.al1", name: "In Rainbows", artist: "Radiohead", trackCount: 10),
            LibraryAlbum(id: "b.al2", name: "in  rainbows", artist: "RADIOHEAD", trackCount: 18),
        ]
        XCTAssertEqual(matchLibraryAlbum(title: "In Rainbows", artist: "Radiohead", in: dupExactAlbums, authoritative: false), .ambiguous)
        XCTAssertEqual(matchLibraryAlbum(title: "In Rainbows", artist: "Radiohead", in: dupExactAlbums, authoritative: true), .ambiguous)

        // B2: Single unrelated "Greatest Hits" (ABBA) MUST NOT match Queen!
        let onlyABBA = [LibraryAlbum(id: "abba", name: "Greatest Hits", artist: "ABBA", trackCount: 15)]
        XCTAssertEqual(matchLibraryAlbum(title: "Greatest Hits", artist: "Queen", in: onlyABBA, authoritative: true), .notFound)
        XCTAssertEqual(matchLibraryAlbum(title: "Greatest Hits", artist: "", in: onlyABBA, authoritative: true), .matched(0))

        let dupHits = onlyABBA + [LibraryAlbum(id: "elton", name: "Greatest Hits", artist: "Elton John", trackCount: 12)]
        XCTAssertEqual(matchLibraryAlbum(title: "Greatest Hits", artist: "", in: dupHits, authoritative: true), .ambiguous)
        XCTAssertEqual(matchLibraryAlbum(title: "Greatest Hits", artist: "Queen", in: dupHits, authoritative: true), .ambiguous)

        let soleComp = [LibraryAlbum(id: "comp", name: "Drive OST", artist: "Various Artists", trackCount: 19)]
        XCTAssertEqual(matchLibraryAlbum(title: "Drive OST", artist: "Kavinsky", in: soleComp, authoritative: false), .waitForMore)
        XCTAssertEqual(matchLibraryAlbum(title: "Drive OST", artist: "Kavinsky", in: soleComp, authoritative: true), .matched(0))
        let mixedComp = soleComp + [LibraryAlbum(id: "rem", name: "Drive OST", artist: "R.E.M.", trackCount: 10)]
        XCTAssertEqual(matchLibraryAlbum(title: "Drive OST", artist: "Kavinsky", in: mixedComp, authoritative: true), .ambiguous)

        let bareAlbum = [LibraryAlbum(id: "ram", name: "Random Access Memories", artist: "Daft Punk", trackCount: 13)]
        XCTAssertEqual(matchLibraryAlbum(title: "Random Access Memories", artist: "Daft Punk feat. Pharrell", in: bareAlbum, authoritative: true), .matched(0))
        let otherCollab = [LibraryAlbum(id: "c1", name: "Collab EP", artist: "Daft Punk feat. Julian", trackCount: 4)]
        XCTAssertEqual(matchLibraryAlbum(title: "Collab EP", artist: "Daft Punk feat. Pharrell", in: otherCollab, authoritative: true), .notFound)
    }

    // MARK: - NowPlayingScene Isolation, Unwired Failure & Shared JumpToastTracker Withdrawal (O1)

    func testNowPlayingSceneIsolationUnwiredFailureAndSharedToastWithdrawal() {
        let np = NowPlayingState(track: "Nude", artist: "Radiohead", album: "In Rainbows",
                                 duration: 255, position: 40, state: "playing")
        let snap = NowPlayingSnapshot(outcome: .active(np), history: [], surrounding: [])

        for mode in [PlaybackMode.musicApp, .source, .networkSource("iphone-1")] {
            let status = StatusStore()
            let scene = makeNowPlaying(mode: mode, status: status)
            var jumped: [LibraryJumpTarget] = []
            scene.onLibraryJump = { target in jumped.append(target); return true }
            _ = scene.tick(snapshot: snap)
            XCTAssertEqual(scene.handle(.char("a")), .push(.library))
            XCTAssertEqual(scene.handle(.char("b")), .push(.library))
            XCTAssertEqual(jumped, [.artist(name: "Radiohead"), .album(title: "In Rainbows", artist: "Radiohead")])
        }

        // Unwired callback fails visibly.
        let unwiredStatus = StatusStore()
        let unwired = makeNowPlaying(mode: .musicApp, status: unwiredStatus)
        _ = unwired.tick(snapshot: snap)
        XCTAssertEqual(unwired.handle(.char("a")), .redraw)
        XCTAssertEqual(unwiredStatus.current()?.isError, true)
        XCTAssertEqual(unwiredStatus.current()?.text, "Library jump isn't available.")

        // O1: Shared JumpToastTracker withdraws LibraryScene's deferred miss toast on next Now Playing jump!
        let sharedToasts = JumpToastTracker()
        let sharedStatus = StatusStore()
        let (rc, _) = makeRouting(.musicApp)
        let lib = makeLibrary(routing: rc, status: sharedStatus, jumpToasts: sharedToasts,
                              albums: [LibraryAlbum(id: "al-1", name: "In Rainbows", artist: "Radiohead", trackCount: 10)])
        lib.requestJump(.album(title: "Missing LP", artist: "Nobody"))
        XCTAssertTrue(settle(lib) { sharedStatus.current()?.text == "'Missing LP' isn't in your library." })

        let nowScene = makeNowPlaying(mode: .musicApp, status: sharedStatus, jumpToasts: sharedToasts)
        nowScene.onLibraryJump = { target in
            sharedToasts.withdraw(from: sharedStatus)
            lib.requestJump(target)
            return true
        }
        _ = nowScene.tick(snapshot: snap)
        XCTAssertEqual(nowScene.handle(.char("b")), .push(.library))
        XCTAssertNil(sharedStatus.current(), "shared JumpToastTracker must withdraw Library's deferred miss toast")

        // Works while Control Grid is focused and while Lyrics pane is open; isolated in DJ box & menu.
        var count = 0
        nowScene.onLibraryJump = { _ in count += 1; return true }
        _ = nowScene.render(frame: frame, snapshot: snap)
        XCTAssertEqual(nowScene.handle(.left), .redraw)
        XCTAssertEqual(nowScene.handle(.char("a")), .push(.library))
        XCTAssertEqual(nowScene.handle(.right), .redraw)
        XCTAssertEqual(nowScene.handle(.char("y")), .redraw)
        XCTAssertEqual(nowScene.handle(.char("b")), .push(.library))
        XCTAssertEqual(nowScene.handle(.escape), .redraw)

        let beforeDJ = count
        _ = nowScene.render(frame: frame, snapshot: snap)
        XCTAssertEqual(nowScene.handle(.down), .redraw)
        XCTAssertTrue(nowScene.capturesAllInput)
        XCTAssertEqual(nowScene.handle(.char("a")), .redraw)
        XCTAssertEqual(nowScene.handle(.char("b")), .redraw)
        XCTAssertEqual(count, beforeDJ)
        XCTAssertEqual(nowScene.handle(.escape), .redraw)

        XCTAssertEqual(nowScene.handle(.char("n")), .redraw)
        _ = nowScene.tick(snapshot: snap)
        XCTAssertEqual(nowScene.handle(.char("a")), .none)
        XCTAssertEqual(nowScene.handle(.char("b")), .none)
        XCTAssertEqual(count, beforeDJ)
    }

    // MARK: - Loaded Jump, Deferred Ambiguity Toast, Payloads & Asymmetric Router Unwind (I1, I3)

    func testLoadedJumpDeferredAmbiguityPayloadsAndAsymmetricRouterUnwind() {
        let (rc, _) = makeRouting(.musicApp)
        let status = StatusStore()
        let artists = [
            LibraryArtist(id: "ar-1", name: "Boards of Canada"),
            LibraryArtist(id: "ar-2", name: "Radiohead"),
        ]
        let albums = [
            LibraryAlbum(id: "al-1", name: "Geogaddi", artist: "Boards of Canada", trackCount: 23),
            LibraryAlbum(id: "al-2", name: "In Rainbows", artist: "Radiohead", trackCount: 10),
            LibraryAlbum(id: "al-3", name: "Greatest Hits", artist: "ABBA", trackCount: 15),
            LibraryAlbum(id: "al-4", name: "Greatest Hits", artist: "Elton John", trackCount: 14),
        ]
        let lib = makeLibrary(
            routing: rc, status: status,
            artists: artists, albums: albums,
            artistAlbums: ["ar-2": [albums[1]]],
            albumTracks: ["In Rainbows": ["15 Step", "Bodysnatchers", "Nude"]]
        )

        // Deferred ambiguity toast on first lazy Album load!
        lib.requestJump(.album(title: "Greatest Hits", artist: "Queen"))
        XCTAssertTrue(settle(lib) {
            lib.pendingJumpForTest == nil
                && status.current()?.text == "Multiple 'Greatest Hits' albums in your library — open Library to choose."
        }, "deferred ambiguity must post distinct ambiguous toast")
        XCTAssertEqual(lib.navForTest.current, .albumList)

        // Precheck on loaded Albums agrees!
        XCTAssertTrue(lib.albumsLoadedForTest)
        XCTAssertEqual(lib.precheckJump(.album(title: "Greatest Hits", artist: "Queen")),
                       .ambiguousInLoadedLibrary("Multiple 'Greatest Hits' albums in your library — open Library to choose."))
        XCTAssertEqual(lib.precheckJump(.album(title: "Unknown LP", artist: "Nobody")),
                       .notInLoadedLibrary("'Unknown LP' isn't in your library."))

        // Artist jump resets tier, drills in, AND loads Radiohead's albums.
        _ = lib.handle(.char("[")) // to Artists
        XCTAssertTrue(settle(lib) { lib.artistsLoadedForTest })
        _ = lib.handle(.char("a"))
        XCTAssertEqual(lib.artistFilterForTest, .epOr12)
        lib.requestJump(.artist(name: "Radiohead"))
        lib.becameActive()
        XCTAssertTrue(settle(lib) {
            lib.navForTest.current == .artistAlbums(artistID: "ar-2", artistName: "Radiohead")
                && lib.artistAlbumsCountForTest == 1
        })
        XCTAssertEqual(lib.artistFilterForTest, .all)
        XCTAssertEqual(lib.handle(.escape), .redraw)
        XCTAssertEqual(lib.navCursorForTest, 1)
        XCTAssertEqual(lib.handle(.escape), .pop)

        // Album jump drills in AND loads tracks.
        lib.requestJump(.album(title: "In Rainbows", artist: "Radiohead"))
        lib.becameActive()
        XCTAssertTrue(settle(lib) {
            lib.navForTest.current == .tracks(albumID: "al-2", albumTitle: "In Rainbows", artist: "Radiohead")
                && lib.drilledTracksCountForTest == 3
        })
        XCTAssertEqual(lib.handle(.escape), .redraw)
        XCTAssertEqual(lib.navCursorForTest, 1)
        XCTAssertEqual(lib.handle(.escape), .pop)

        // I1: Asymmetric Router behavior — BOTH starting roots work cleanly!
        // Root A: Now root -> repeated Now -> Library (push) -> play -> Now (unwind) stays bounded at depth <= 2.
        let rNow = Router(root: .nowPlaying)
        for _ in 0..<5 {
            rNow.push(.library)
            XCTAssertEqual(rNow.stack, [.nowPlaying, .library])
            rNow.pushUnwindingIfUnderneath(.nowPlaying) // Library play returning to Now
            XCTAssertEqual(rNow.stack, [.nowPlaying])
        }
        // Root B: Library root (tab 3) -> play -> [Library, Now] -> quick jump b (push, NOT unwind!) -> [Library, Now, Library]
        // -> Esc from Library pops BACK TO NOW ([Library, Now]), AND play from there unwinds back to [Library, Now]!
        let rLib = Router(root: .library)
        rLib.pushUnwindingIfUnderneath(.nowPlaying) // Library play -> [Library, Now]
        XCTAssertEqual(rLib.stack, [.library, .nowPlaying])
        rLib.push(.library) // quick jump from Now keeps Now as immediate Back target!
        XCTAssertEqual(rLib.stack, [.library, .nowPlaying, .library])
        rLib.pop() // second Esc in Library returns to Now!
        XCTAssertEqual(rLib.active, .nowPlaying)
        XCTAssertEqual(rLib.stack, [.library, .nowPlaying])
        // Repeat play-from-jumped-Library cycles stay bounded at depth <= 3!
        for _ in 0..<5 {
            rLib.push(.library)
            XCTAssertEqual(rLib.stack, [.library, .nowPlaying, .library])
            rLib.pushUnwindingIfUnderneath(.nowPlaying)
            XCTAssertEqual(rLib.stack, [.library, .nowPlaying])
        }
        // Root C: Playlists reciprocal push/pop is completely untouched!
        let rPl = Router(root: .playlists)
        rPl.push(.nowPlaying)
        rPl.push(.playlists)
        XCTAssertEqual(rPl.stack, [.playlists, .nowPlaying, .playlists])
    }

    // MARK: - B2 & I3: Bridge Stale Freshness, Exhausted Stale Honesty, Warming ("not_ready") & Terminal Failure

    func testBridgeStaleFreshnessExhaustionWarmingRecoveryAndFailure() {
        // 1. Stale Album snapshot has "Greatest Hits" (Various Artists) and misses Queen -> waits for fresh re-ask, then opens Queen!
        let lock = NSLock()
        var albumCalls = 0
        let allowReask = DispatchSemaphore(value: 0)
        let enteredReask = DispatchSemaphore(value: 0)
        let staleAlbums = """
        {"ok":true,"op":"slice.libraryAlbums","generation":1,"total":1,"stale":true,"items":[
          {"id":"b.comp","title":"Greatest Hits","artist":"Various Artists","track_count":10,"kind":"album"}],
         "next_cursor":null}
        """
        let freshAlbums = """
        {"ok":true,"op":"slice.libraryAlbums","generation":2,"total":2,"items":[
          {"id":"b.comp","title":"Greatest Hits","artist":"Various Artists","track_count":10,"kind":"album"},
          {"id":"b.queen","title":"Greatest Hits","artist":"Queen","track_count":17,"kind":"album"}],
         "next_cursor":null}
        """
        let queenTracks = """
        {"ok":true,"op":"slice.libraryAlbumTracks","generation":2,"items":[
          {"id":"b.t1","title":"Bohemian Rhapsody","artist":"Queen","album":"Greatest Hits","kind":"song"}]}
        """
        let t1: (String, String) throws -> String = { _, line in
            if line.contains("slice.libraryAlbumTracks") { return queenTracks }
            if line.contains("slice.libraryAlbums") {
                lock.lock(); albumCalls += 1; let n = albumCalls; lock.unlock()
                if n == 1 { return staleAlbums }
                if n == 2 { enteredReask.signal(); _ = allowReask.wait(timeout: .now() + 2.0) }
                return freshAlbums
            }
            return #"{"ok":true,"op":"slice.status","status":{"playback":"idle","contract":3,"authorization":"authorized","capabilities":["play.library"]}}"#
        }
        let (rc1, _) = makeRouting(.source, transport: t1)
        let st1 = StatusStore()
        let lib1 = makeLibrary(routing: rc1, status: st1, makeProvider: {
            BridgeMusicProvider(control: SourceAppControl(path: "/nonexistent", transport: t1))
        })
        lib1.requestJump(.album(title: "Greatest Hits", artist: "Queen"))
        _ = lib1.tick(snapshot: idle)
        XCTAssertEqual(enteredReask.wait(timeout: .now() + 2.0), .success)
        _ = lib1.tick(snapshot: idle)
        XCTAssertEqual(lib1.navForTest.current, .albumList)
        XCTAssertNotNil(lib1.pendingJumpForTest)
        allowReask.signal()
        XCTAssertTrue(settle(lib1) {
            lib1.navForTest.current == .tracks(albumID: "b.queen", albumTitle: "Greatest Hits", artist: "Queen")
        })

        // 2. B2: Exhausted stale snapshot MUST NOT claim absence OR pick a stale fallback, AND precheck MUST NOT reject against it!
        //    Exact match on that same stale snapshot STILL succeeds!
        let alwaysStaleAlbums = """
        {"ok":true,"op":"slice.libraryAlbums","generation":1,"total":2,"stale":true,"items":[
          {"id":"b.comp","title":"Drive OST","artist":"Various Artists","track_count":10,"kind":"album"},
          {"id":"b.exact","title":"In Rainbows","artist":"Radiohead","track_count":10,"kind":"album"}],
         "next_cursor":null}
        """
        let t2: (String, String) throws -> String = { _, line in
            if line.contains("slice.libraryAlbumTracks") { return queenTracks }
            if line.contains("slice.libraryAlbums") { return alwaysStaleAlbums }
            return #"{"ok":true,"op":"slice.status","status":{"playback":"idle","contract":3,"authorization":"authorized","capabilities":["play.library"]}}"#
        }
        let (rc2, _) = makeRouting(.source, transport: t2)
        let st2 = StatusStore()
        let lib2 = makeLibrary(routing: rc2, status: st2, makeProvider: {
            BridgeMusicProvider(control: SourceAppControl(path: "/nonexistent", transport: t2))
        })
        lib2.requestJump(.album(title: "Drive OST", artist: "Kavinsky")) // would hit compilation fallback ONLY if wrongly treated authoritative!
        XCTAssertTrue(settle(lib2) {
            lib2.pendingJumpForTest == nil && st2.current()?.text == LibraryJumpTarget.staleLibraryMessage
        }, "exhausted stale snapshot must post honest freshness message, not open stale fallback or claim absence (B2)")
        XCTAssertEqual(lib2.navForTest.current, .albumList)
        XCTAssertEqual(lib2.precheckJump(.album(title: "Unknown LP", artist: "Nobody")), .readyToSwitch,
                       "precheck must never reject against a known-stale snapshot (B2)")
        // Exact match STILL works on the stale snapshot!
        lib2.requestJump(.album(title: "In Rainbows", artist: "Radiohead"))
        XCTAssertTrue(settle(lib2) {
            lib2.navForTest.current == .tracks(albumID: "b.exact", albumTitle: "In Rainbows", artist: "Radiohead")
        })

        // 3. I3: Real Bridge warming ("warming") waits through warming, then recovers and drills in!
        let warmLock = NSLock()
        var warmCalls = 0
        let enteredWarmRetry = DispatchSemaphore(value: 0)
        let releaseWarmRetry = DispatchSemaphore(value: 0)
        let t3: (String, String) throws -> String = { _, line in
            if line.contains("slice.libraryAlbumTracks") { return queenTracks }
            if line.contains("slice.libraryAlbums") {
                warmLock.lock(); warmCalls += 1; let n = warmCalls; warmLock.unlock()
                if n == 1 {
                    return #"{"ok":false,"op":"slice.libraryAlbums","error":{"kind":"warming","detail":"preparing your library","retry_after":1.0}}"#
                }
                if n == 2 {
                    enteredWarmRetry.signal()
                    _ = releaseWarmRetry.wait(timeout: .now() + 2.0)
                }
                return freshAlbums
            }
            return #"{"ok":true,"op":"slice.status","status":{"playback":"idle","contract":3,"authorization":"authorized","capabilities":["play.library"]}}"#
        }
        let (rc3, _) = makeRouting(.source, transport: t3)
        let st3 = StatusStore()
        let lib3 = makeLibrary(routing: rc3, status: st3, makeProvider: {
            BridgeMusicProvider(control: SourceAppControl(path: "/nonexistent", transport: t3))
        })
        lib3.requestJump(.album(title: "Greatest Hits", artist: "Queen"))
        _ = lib3.tick(snapshot: idle)
        XCTAssertEqual(enteredWarmRetry.wait(timeout: .now() + 2.0), .success)
        _ = lib3.tick(snapshot: idle)
        XCTAssertNotNil(lib3.pendingJumpForTest, "jump must wait while Bridge library is warming")
        XCTAssertNil(st3.current(), "warming must not post a false absence toast")
        releaseWarmRetry.signal()
        XCTAssertTrue(settle(lib3) {
            lib3.navForTest.current == .tracks(albumID: "b.queen", albumTitle: "Greatest Hits", artist: "Queen")
        }, "Bridge warming must recover and complete the pending jump")

        // 4. Terminal Bridge failure ("unauthorized") clears pendingJump WITHOUT posting false absence toast.
        let t4: (String, String) throws -> String = { _, line in
            if line.contains("slice.libraryAlbums") {
                return #"{"ok":false,"op":"slice.libraryAlbums","error":{"kind":"unauthorized","detail":"no access"}}"#
            }
            return #"{"ok":true,"op":"slice.status","status":{"playback":"idle","contract":3,"authorization":"authorized","capabilities":[]}}"#
        }
        let (rc4, _) = makeRouting(.source, transport: t4)
        let st4 = StatusStore()
        let lib4 = makeLibrary(routing: rc4, status: st4, makeProvider: {
            BridgeMusicProvider(control: SourceAppControl(path: "/nonexistent", transport: t4))
        })
        lib4.requestJump(.album(title: "In Rainbows", artist: "Radiohead"))
        XCTAssertTrue(settle(lib4) { lib4.pendingJumpForTest == nil })
        XCTAssertNotEqual(st4.current()?.text, "'In Rainbows' isn't in your library.")
    }

    // MARK: - B1 (Round 2): Undrained Music.app Rows Across Provenance Switch & Same-Provider dataEpoch Change

    func testUndrainedMusicAppRowsNeverLeakAcrossProvenanceSwitchOrSameProviderDataEpoch() throws {
        // 1. Albums: Music.app worker posts a row into albumsPending BEFORE Library ticks again,
        //    then provenance switches to Companion -> that stale Music.app row MUST NOT leak or open!
        let postedAlbum = DispatchSemaphore(value: 0)
        let bridgeAlbums = """
        {"ok":true,"op":"slice.libraryAlbums","generation":1,"total":1,"items":[
          {"id":"b.only","title":"Companion Only","artist":"Companion Artist","track_count":8,"kind":"album"}],
         "next_cursor":null}
        """
        let bridgeTracks = """
        {"ok":true,"op":"slice.libraryAlbumTracks","generation":1,"items":[
          {"id":"b.t1","title":"T1","artist":"Companion Artist","album":"Companion Only","kind":"song"}]}
        """
        let transport: (String, String) throws -> String = { _, line in
            if line.contains("slice.libraryAlbumTracks") { return bridgeTracks }
            if line.contains("slice.libraryAlbums") { return bridgeAlbums }
            if line.contains("slice.libraryArtists") {
                return """
                {"ok":true,"op":"slice.libraryArtists","generation":1,"total":1,"items":[
                  {"id":"b.arOnly","title":"Companion Artist","kind":"artist"}],
                 "next_cursor":null}
                """
            }
            return #"{"ok":true,"op":"slice.status","status":{"playback":"idle","contract":3,"authorization":"authorized","capabilities":["play.library"]}}"#
        }

        let (rcA, _) = makeRouting(.musicApp, transport: transport)
        let stA = StatusStore()
        var useBridgeA = false
        let libA = makeLibrary(
            routing: rcA, status: stA,
            onAlbumsHook: { page in
                let ok = page([LibraryAlbum(id: "m.stale", name: "MusicApp Leak", artist: "Leak Artist", trackCount: 10)])
                postedAlbum.signal()
                return ok
            },
            makeProvider: {
                useBridgeA ? BridgeMusicProvider(control: SourceAppControl(path: "/nonexistent", transport: transport)) : nil
            }
        )
        // Tick once on Albums to kick Music.app read; do NOT tick again until worker has posted!
        libA.requestJump(.album(title: "Other", artist: "Other"))
        _ = libA.tick(snapshot: idle)
        XCTAssertEqual(postedAlbum.wait(timeout: .now() + 2.0), .success)
        // Switch provenance to Companion BEFORE tick drains albumsPending!
        useBridgeA = true
        libA.requestJump(.album(title: "MusicApp Leak", artist: "Leak Artist"))
        XCTAssertTrue(settle(libA) { libA.pendingJumpForTest == nil && libA.albumsLoadedForTest })
        XCTAssertEqual(libA.navForTest.current, .albumList, "undrained Music.app album row must NOT leak into Companion list (B1)")
        XCTAssertEqual(stA.current()?.text, "'MusicApp Leak' isn't in your library.")

        // 2. Artists: Same gated undrained-post race for Artists!
        let postedArtist = DispatchSemaphore(value: 0)
        let (rcB, _) = makeRouting(.musicApp, transport: transport)
        let stB = StatusStore()
        var useBridgeB = false
        let libB = makeLibrary(
            routing: rcB, status: stB,
            onArtistsHook: { page in
                let ok = page([LibraryArtist(id: "m.arLeak", name: "Leaked Artist")])
                postedArtist.signal()
                return ok
            },
            makeProvider: {
                useBridgeB ? BridgeMusicProvider(control: SourceAppControl(path: "/nonexistent", transport: transport)) : nil
            }
        )
        libB.requestJump(.artist(name: "Other"))
        _ = libB.tick(snapshot: idle)
        XCTAssertEqual(postedArtist.wait(timeout: .now() + 2.0), .success)
        useBridgeB = true
        libB.requestJump(.artist(name: "Leaked Artist"))
        XCTAssertTrue(settle(libB) { libB.pendingJumpForTest == nil && libB.artistsLoadedForTest })
        XCTAssertEqual(libB.navForTest.current, .artistList, "undrained Music.app artist row must NOT leak into Companion list (B1)")
        XCTAssertEqual(stB.current()?.text, "'Leaked Artist' isn't in your library.")

        // 3. Same-provider dataEpoch change (Music.app -> accept -> stopUsing -> still Music.app, dataEpoch +2):
        //    invalidates precheck and reloads fresh Music.app rows!
        let (rcC, _) = makeRouting(.musicApp, transport: transport)
        let stC = StatusStore()
        let epochLock = NSLock()
        var readRound = 0
        let libC = makeLibrary(
            routing: rcC, status: stC,
            onAlbumsHook: { page in
                epochLock.lock(); readRound += 1; let r = readRound; epochLock.unlock()
                if r == 1 {
                    return page([LibraryAlbum(id: "m.1", name: "Old Album", artist: "Artist", trackCount: 8)])
                }
                return page([LibraryAlbum(id: "m.2", name: "Fresh Album", artist: "Artist", trackCount: 8)])
            }
        )
        libC.requestJump(.album(title: "Old Album", artist: "Artist"))
        XCTAssertTrue(settle(libC) { libC.albumsLoadedForTest })
        XCTAssertEqual(libC.precheckJump(.album(title: "Fresh Album", artist: "Artist")),
                       .notInLoadedLibrary("'Fresh Album' isn't in your library."))

        // Advance routing.dataEpoch while ending on the SAME provider (.musicApp)!
        try rcC.acceptSpanDACData(readiness: { .ready })
        try rcC.stopUsingSpanDACData(pauseOutgoing: { _ in true }, dropQueue: { _ in })
        XCTAssertEqual(libC.precheckJump(.album(title: "Fresh Album", artist: "Artist")), .readyToSwitch,
                       "same-provider dataEpoch move must invalidate stale precheck")
        libC.requestJump(.album(title: "Fresh Album", artist: "Artist"))
        XCTAssertTrue(settle(libC) {
            libC.navForTest.current == .tracks(albumID: "m.2", albumTitle: "Fresh Album", artist: "Artist")
        })
    }

    // MARK: - I1: Per-List Music.app Failure Isolation, Retry Recovery & Exhaustion

    func testMusicAppFailureOnDifferentListDoesNotDiscardAlbumJumpAndScheduledRetryRecovers() {
        let (rc1, _) = makeRouting(.musicApp)
        let status1 = StatusStore()
        let lib1 = makeLibrary(
            routing: rc1, status: status1,
            albums: [LibraryAlbum(id: "al-2", name: "In Rainbows", artist: "Radiohead", trackCount: 10)],
            artistsSucceed: false,
            albumsSucceed: true
        )
        _ = lib1.tick(snapshot: idle)
        XCTAssertTrue(settle(lib1) { lib1.artistsLoadedForTest })
        lib1.requestJump(.album(title: "In Rainbows", artist: "Radiohead"))
        XCTAssertTrue(settle(lib1) {
            lib1.navForTest.current == .tracks(albumID: "al-2", albumTitle: "In Rainbows", artist: "Radiohead")
        })

        let lock = NSLock()
        var attempts = 0
        let (rc2, _) = makeRouting(.musicApp)
        let status2 = StatusStore()
        let lib2 = makeLibrary(
            routing: rc2, status: status2,
            onAlbumsHook: { page in
                lock.lock(); attempts += 1; let n = attempts; lock.unlock()
                if n == 1 { return false }
                return page([LibraryAlbum(id: "al-2", name: "In Rainbows", artist: "Radiohead", trackCount: 10)])
            }
        )
        lib2.requestJump(.album(title: "In Rainbows", artist: "Radiohead"))
        XCTAssertTrue(settle(lib2, timeout: 4.0) {
            lib2.navForTest.current == .tracks(albumID: "al-2", albumTitle: "In Rainbows", artist: "Radiohead")
        })

        let (rc3, _) = makeRouting(.musicApp)
        let status3 = StatusStore()
        let lib3 = makeLibrary(routing: rc3, status: status3, albumsSucceed: false)
        lib3.requestJump(.album(title: "In Rainbows", artist: "Radiohead"))
        XCTAssertTrue(settle(lib3, timeout: 6.0) { lib3.pendingJumpForTest == nil })
        XCTAssertNotEqual(status3.current()?.text, "'In Rainbows' isn't in your library.")

        // Round 3 race: Artists fails (scheduling 0.5s retry), user jumps to Albums whose read is slow
        // and spans PAST the 0.5s Artists retry deadline -> wantsRestart MUST NOT reopen the in-flight
        // Albums read or duplicate its rows!
        let raceLock = NSLock()
        var albumInvocations = 0
        let albumsEntered = DispatchSemaphore(value: 0)
        let releaseAlbums = DispatchSemaphore(value: 0)
        let (rc4, _) = makeRouting(.musicApp)
        let status4 = StatusStore()
        let lib4 = makeLibrary(
            routing: rc4, status: status4,
            artistsSucceed: false,
            onAlbumsHook: { page in
                raceLock.lock(); albumInvocations += 1; raceLock.unlock()
                albumsEntered.signal()
                _ = releaseAlbums.wait(timeout: .now() + 3.0)
                return page([LibraryAlbum(id: "al-2", name: "In Rainbows", artist: "Radiohead", trackCount: 10)])
            }
        )
        _ = lib4.tick(snapshot: idle) // kicks failing Artists read (schedules 0.5s retry)
        XCTAssertTrue(settle(lib4) { lib4.artistsLoadedForTest })

        // Jump to Albums immediately, start slow Albums read, and hold it across the 0.5s Artists retry tick!
        lib4.requestJump(.album(title: "In Rainbows", artist: "Radiohead"))
        _ = lib4.tick(snapshot: idle)
        XCTAssertEqual(albumsEntered.wait(timeout: .now() + 2.0), .success)
        let retryPassDeadline = Date().addingTimeInterval(0.75)
        while Date() < retryPassDeadline {
            _ = lib4.tick(snapshot: idle)
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        releaseAlbums.signal()
        XCTAssertTrue(settle(lib4) {
            lib4.navForTest.current == .tracks(albumID: "al-2", albumTitle: "In Rainbows", artist: "Radiohead")
                && lib4.albumsLoadedForTest
        })
        XCTAssertEqual(raceLock.withLock { albumInvocations }, 1,
                       "Artists' scheduled retry must never start a duplicate Albums read while one is in flight")
        XCTAssertEqual(lib4.precheckJump(.album(title: "In Rainbows", artist: "Radiohead")), .readyToSwitch,
                       "non-duplicated single album must match uniquely, never falsely report .ambiguous")
    }

    // MARK: - Narrow Manual Cancellation & Departure Cancellation

    func testManualLibraryActionsAndDepartureCancelPendingJumpWhileNoOpKeyPreservesIt() {
        let (rc, _) = makeRouting(.musicApp)
        let status = StatusStore()
        let gate = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        let lib = makeLibrary(
            routing: rc, status: status,
            onAlbumsHook: { page in
                entered.signal()
                _ = gate.wait(timeout: .now() + 2.0)
                return page([
                    LibraryAlbum(id: "al-1", name: "Kid A", artist: "Radiohead", trackCount: 10),
                    LibraryAlbum(id: "al-2", name: "In Rainbows", artist: "Radiohead", trackCount: 10),
                ])
            }
        )
        lib.requestJump(.album(title: "In Rainbows", artist: "Radiohead"))
        _ = lib.tick(snapshot: idle)
        XCTAssertEqual(entered.wait(timeout: .now() + 2.0), .success)

        XCTAssertEqual(lib.handle(.char("w")), .none)
        XCTAssertNotNil(lib.pendingJumpForTest)
        XCTAssertEqual(lib.handle(.down), .redraw)
        XCTAssertNil(lib.pendingJumpForTest)

        gate.signal()
        XCTAssertTrue(settle(lib) { lib.albumsLoadedForTest })
        XCTAssertEqual(lib.navForTest.current, .albumList)

        for action in [KeyPress.char("/"), .char("]"), .escape] {
            let (rcX, _) = makeRouting(.musicApp)
            let gX = DispatchSemaphore(value: 0)
            let eX = DispatchSemaphore(value: 0)
            let lX = makeLibrary(routing: rcX, status: StatusStore(), onAlbumsHook: { page in
                eX.signal(); _ = gX.wait(timeout: .now() + 1.0); return page([])
            })
            lX.requestJump(.album(title: "X", artist: "Y"))
            _ = lX.tick(snapshot: idle)
            XCTAssertEqual(eX.wait(timeout: .now() + 1.0), .success)
            _ = lX.handle(action)
            XCTAssertNil(lX.pendingJumpForTest)
            gX.signal()
        }
        let (rcD, _) = makeRouting(.musicApp)
        let lD = makeLibrary(routing: rcD, status: StatusStore())
        lD.requestJump(.album(title: "X", artist: "Y"))
        lD.resignedActive()
        XCTAssertNil(lD.pendingJumpForTest)
    }

    // MARK: - Gated Back After Parent Replacement (Moved & Removed Row) + Bidirectional Switch (I3)

    func testGatedBackAfterParentReplacementMovedAndRemovedAndBidirectionalSwitch() {
        // Case 1: Gated re-ask moves b.al1 from index 1 -> 0 AFTER initial drill & saved returnCursors=[1] are positively observed!
        let lock1 = NSLock()
        var seq1 = 0
        let enteredReask1 = DispatchSemaphore(value: 0)
        let releaseReask1 = DispatchSemaphore(value: 0)
        let bridgeAlbums1 = """
        {"ok":true,"op":"slice.libraryAlbums","generation":1,"total":2,"stale":true,"items":[
          {"id":"b.al0","title":"Alpha","artist":"A","track_count":5,"kind":"album"},
          {"id":"b.al1","title":"Companion Album","artist":"Companion Artist","track_count":8,"kind":"album"}],
         "next_cursor":null}
        """
        let bridgeAlbumsMoved = """
        {"ok":true,"op":"slice.libraryAlbums","generation":2,"total":2,"items":[
          {"id":"b.al1","title":"Companion Album","artist":"Companion Artist","track_count":8,"kind":"album"},
          {"id":"b.al0","title":"Alpha","artist":"A","track_count":5,"kind":"album"}],
         "next_cursor":null}
        """
        let bridgeTracks = """
        {"ok":true,"op":"slice.libraryAlbumTracks","generation":1,"items":[
          {"id":"b.t1","title":"Track 1","artist":"Companion Artist","album":"Companion Album","kind":"song"}]}
        """
        let t1: (String, String) throws -> String = { _, line in
            if line.contains("slice.libraryAlbumTracks") { return bridgeTracks }
            if line.contains("slice.libraryAlbums") {
                lock1.lock(); seq1 += 1; let n = seq1; lock1.unlock()
                if n == 1 { return bridgeAlbums1 }
                if n == 2 { enteredReask1.signal(); _ = releaseReask1.wait(timeout: .now() + 2.0) }
                return bridgeAlbumsMoved
            }
            return #"{"ok":true,"op":"slice.status","status":{"playback":"idle","contract":3,"authorization":"authorized","capabilities":["play.library"]}}"#
        }
        let (rc1, _) = makeRouting(.source, transport: t1)
        var useBridge1 = true
        let lib1 = makeLibrary(
            routing: rc1, status: StatusStore(),
            albums: [LibraryAlbum(id: "m.al1", name: "MusicApp Album", artist: "MusicApp Artist", trackCount: 9)],
            makeProvider: {
                useBridge1 ? BridgeMusicProvider(control: SourceAppControl(path: "/nonexistent", transport: t1)) : nil
            }
        )

        lib1.requestJump(.album(title: "Companion Album", artist: "Companion Artist"))
        _ = lib1.tick(snapshot: idle)
        XCTAssertEqual(enteredReask1.wait(timeout: .now() + 2.0), .success)
        // Positively observe initial drill at returnCursors == [1] BEFORE replacement lands!
        XCTAssertTrue(settle(lib1) {
            lib1.navForTest.current == .tracks(albumID: "b.al1", albumTitle: "Companion Album", artist: "Companion Artist")
                && lib1.navForTest.returnCursors == [1]
        })
        releaseReask1.signal()
        XCTAssertTrue(settle(lib1) { lib1.albumsLoadedForTest })
        XCTAssertEqual(lib1.handle(.escape), .redraw)
        XCTAssertEqual(lib1.navForTest.current, .albumList)
        XCTAssertEqual(lib1.navCursorForTest, 0, "Back after gated replacement must follow b.al1 by ID to index 0")

        // Switch Companion -> Music.app -> drills into MusicApp Album!
        useBridge1 = false
        XCTAssertEqual(lib1.precheckJump(.album(title: "MusicApp Album", artist: "MusicApp Artist")), .readyToSwitch)
        lib1.requestJump(.album(title: "MusicApp Album", artist: "MusicApp Artist"))
        XCTAssertTrue(settle(lib1) {
            lib1.navForTest.current == .tracks(albumID: "m.al1", albumTitle: "MusicApp Album", artist: "MusicApp Artist")
        })

        // Case 2: Gated replacement REMOVES the drilled row (2 -> 1 rows) -> Esc Back clamps safely to index 0!
        let lock2 = NSLock()
        var seq2 = 0
        let enteredReask2 = DispatchSemaphore(value: 0)
        let releaseReask2 = DispatchSemaphore(value: 0)
        let bridgeAlbumsRemoved = """
        {"ok":true,"op":"slice.libraryAlbums","generation":2,"total":1,"items":[
          {"id":"b.al0","title":"Alpha","artist":"A","track_count":5,"kind":"album"}],
         "next_cursor":null}
        """
        let t2: (String, String) throws -> String = { _, line in
            if line.contains("slice.libraryAlbumTracks") { return bridgeTracks }
            if line.contains("slice.libraryAlbums") {
                lock2.lock(); seq2 += 1; let n = seq2; lock2.unlock()
                if n == 1 { return bridgeAlbums1 }
                if n == 2 { enteredReask2.signal(); _ = releaseReask2.wait(timeout: .now() + 2.0) }
                return bridgeAlbumsRemoved
            }
            return #"{"ok":true,"op":"slice.status","status":{"playback":"idle","contract":3,"authorization":"authorized","capabilities":["play.library"]}}"#
        }
        let (rc2, _) = makeRouting(.source, transport: t2)
        let lib2 = makeLibrary(routing: rc2, status: StatusStore(), makeProvider: {
            BridgeMusicProvider(control: SourceAppControl(path: "/nonexistent", transport: t2))
        })
        lib2.requestJump(.album(title: "Companion Album", artist: "Companion Artist"))
        _ = lib2.tick(snapshot: idle)
        XCTAssertEqual(enteredReask2.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(settle(lib2) {
            lib2.navForTest.current == .tracks(albumID: "b.al1", albumTitle: "Companion Album", artist: "Companion Artist")
                && lib2.navForTest.returnCursors == [1]
        })
        releaseReask2.signal()
        XCTAssertTrue(settle(lib2) { lib2.albumsLoadedForTest })
        XCTAssertEqual(lib2.handle(.escape), .redraw)
        XCTAssertEqual(lib2.navForTest.current, .albumList)
        XCTAssertEqual(lib2.navCursorForTest, 0, "Back after drilled row removal must clamp cleanly to valid row 0")
    }

    // MARK: - Help Overlay Advertisement

    func testHelpOverlayListsLibraryQuickJumpsAcrossAllOutputModes() {
        for mode in [PlaybackMode.musicApp, .source, .networkSource("ipad-1")] {
            let entries = helpSections(for: .nowPlaying, mode: mode)[0].entries
            XCTAssertTrue(entries.contains { $0.key == "a / b" && $0.action.contains("Library") },
                          "Help overlay must list a / b jump in mode \(mode)")
        }
    }
}
