import XCTest
@testable import music

/// The Library and Playlists tabs on the two axes (score: data route and
/// output, step 4): the lists follow the DATA selection, plays follow the
/// OUTPUT, and a play of a SpanDAC library row on the MusicTUI output goes to
/// the hand-off.
///
/// Every coordinator here is the production one, composed with a temp
/// mode.json and a temp data.json (never `~/.config/music`) and with counting
/// factories: the DATA client answers from `data`, and every OUTPUT client
/// answers from `output`, so a test can say which side a request reached and
/// whether a client was built at all. The scenes' provider is the shell's own
/// `spanDACDataProvider`. The AppleScript backend is `AppleScriptCallCounter`'s
/// inert script, so nothing reaches Apple's Music app.
final class BridgeLibraryDataRouteTests: XCTestCase {

    private let frame = shellLayout(width: 140, height: 30)
    private let idle = NowPlayingSnapshot(outcome: .stopped, history: [], surrounding: [])

    // MARK: - Fixtures

    private let songPage = """
    {"ok":true,"op":"slice.librarySongs","generation":3,"total":1,
     "items":[{"id":"s1","title":"Nude","artist":"Radiohead","album":"In Rainbows","kind":"song"}],
     "next_cursor":null}
    """
    private let albumPage = """
    {"ok":true,"op":"slice.libraryAlbums","generation":3,"total":1,
     "items":[{"id":"al1","title":"In Rainbows","artist":"Radiohead","track_count":3,"kind":"album"}],
     "next_cursor":null}
    """
    private let artistPage = """
    {"ok":true,"op":"slice.libraryArtists","generation":3,"total":1,
     "items":[{"id":"ar1","title":"Radiohead","kind":"artist"}],"next_cursor":null}
    """
    private let playlistPage = """
    {"ok":true,"op":"slice.libraryPlaylists","generation":3,"total":1,
     "items":[{"id":"pl1","title":"Chill","kind":"playlist"}],"next_cursor":null}
    """
    private let playlistTracks = """
    {"ok":true,"op":"slice.libraryPlaylistTracks","generation":3,"total":2,
     "items":[{"id":"p1","title":"One","artist":"A","kind":"song"},{"id":"p2","title":"Two","artist":"A","kind":"song"}],
     "next_cursor":null,"skipped_videos":0}
    """
    private let queued = """
    {"ok":true,"op":"slice.queue","status":{"playback":"playing","title":"T","artist":"A",
     "contract":3,"authorization":"authorized","queue":{"phase":"complete","requested":1,"present":1,"index":0}}}
    """
    private func containerReply(_ op: String, _ ids: [String]) -> String {
        let items = ids.map { "{\"id\":\"\($0)\",\"title\":\"T\($0)\",\"artist\":\"Radiohead\",\"album\":\"In Rainbows\",\"kind\":\"song\"}" }
            .joined(separator: ",")
        return "{\"ok\":true,\"op\":\"\(op)\",\"generation\":3,\"items\":[\(items)]}"
    }

    // MARK: - Rig

    /// How many clients each factory built, and for which output.
    private final class Built {
        private let lock = NSLock()
        private var dataClients = 0
        private var outputs: [PlaybackMode] = []
        func data() { lock.lock(); dataClients += 1; lock.unlock() }
        func output(_ mode: PlaybackMode) { lock.lock(); outputs.append(mode); lock.unlock() }
        var dataCount: Int { lock.lock(); defer { lock.unlock() }; return dataClients }
        var outputModes: [PlaybackMode] { lock.lock(); defer { lock.unlock() }; return outputs }
    }

    /// Records every hand-off; succeeds unless told to refuse.
    private final class HandoffSpy: MusicTUIHandoff {
        struct Call: Equatable { let ids: [String]; let startAt: Int; let shuffle: Bool; let title: String }
        private let lock = NSLock()
        private var recorded: [Call] = []
        var calls: [Call] { lock.lock(); defer { lock.unlock() }; return recorded }
        /// What every play reports back (nothing skipped unless a test says so).
        var report = HandoffPlayReport()
        /// The `skippedNotInLibrary` each play was handed BEFORE it started, as the
        /// real hand-off receives it (it goes into the report the play confirms under).
        private var handedNotInLibrary: [Int] = []
        var notInLibraryHandedIn: [Int] { lock.lock(); defer { lock.unlock() }; return handedNotInLibrary }
        func playLibrary(rows: [MusicRow], startAt: Int, startRequired: Bool, shuffle: Bool,
                         title: String, skippedVideos: Int, repeatedSongs: Int,
                         skippedNotInLibrary: Int) throws -> HandoffPlayReport {
            lock.lock(); handedNotInLibrary.append(skippedNotInLibrary); lock.unlock()
            var out = try playLibrary(rows: rows, startAt: startAt, startRequired: startRequired, shuffle: shuffle,
                                      title: title)
            out.skippedNotInLibrary = skippedNotInLibrary
            return out
        }
        func playLibrary(rows: [MusicRow], startAt: Int, startRequired: Bool, shuffle: Bool,
                         title: String) throws -> HandoffPlayReport {
            lock.lock()
            recorded.append(Call(ids: rows.map(\.id), startAt: startAt, shuffle: shuffle, title: title))
            let report = self.report
            lock.unlock()
            return report
        }
    }

    private enum DataFile { case accepted, missing }

    private struct Rig {
        let routing: RoutingCoordinator
        let data: BridgeLibraryReadsWire
        let output: BridgeLibraryReadsWire
        let built: Built
        let counter: AppleScriptCallCounter
        let handoff: HandoffSpy
        let status: StatusStore
        /// The scene's action queue, kept so a test can wait for every queued
        /// play to have run to its end (`waitUntilIdle`).
        let actions: ActionRunner
    }

    private func rig(output mode: PlaybackMode, data file: DataFile) -> Rig {
        let dir = NSTemporaryDirectory() + "data-route-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let modes = PlaybackModeStore(path: dir + "/mode.json")
        XCTAssertTrue(modes.set(mode))
        let dataStore = DataProviderStore(path: dir + "/data.json")
        if file == .accepted { XCTAssertTrue(dataStore.accept()) }
        let data = BridgeLibraryReadsWire()
        let output = BridgeLibraryReadsWire()
        let built = Built()
        let routing = RoutingCoordinator(
            store: modes, surface: .tui, outputLock: nil, dataStore: dataStore,
            makeSourceFor: { mode in
                built.output(mode)
                return SourceAppClient(path: "/nonexistent", transport: output.transport,
                                       libraryTransport: output.transport)
            },
            makeDataClient: {
                built.data()
                return SourceAppClient(path: "/nonexistent", transport: data.transport,
                                       libraryTransport: data.transport)
            },
            starter: NeverStartsMacSpanDAC())
        let status = StatusStore()
        return Rig(routing: routing, data: data, output: output, built: built,
                   counter: AppleScriptCallCounter(), handoff: HandoffSpy(), status: status,
                   actions: ActionRunner(status: status))
    }

    private func libraryScene(_ r: Rig, spy: LibraryAppleScriptSpy = LibraryAppleScriptSpy(),
                              appQueue: AppQueueStore = AppQueueStore(),
                              resolved: AlbumResolution? = nil) -> LibraryScene {
        let routing = r.routing
        return LibraryScene(backend: r.counter.backend, routing: routing, sources: spy.sources(),
                            appQueue: appQueue, status: r.status, actions: r.actions,
                            resolveAlbum: { backend, title, artist in
                                resolved ?? resolveAlbumPlaybackTracks(backend: backend, title: title, artist: artist)
                            },
                            makeProvider: { spanDACDataProvider(routing: routing) },
                            handoff: r.handoff,
                            warmUpSleep: { _ in },
                            resultCache: temporaryResultCache().cache)
    }

    private func wait(seconds: Double = 3.0, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            usleep(5_000)
        }
        return condition()
    }

    // MARK: - Reads follow data

    func testLibraryReadsFollowDataNotOutput() {
        // SpanDAC data with the MusicTUI output: the list is SpanDAC on this
        // Mac's, read through the DATA client; no output client is built and
        // AppleScript's library read is never asked.
        let spanDAC = rig(output: .musicApp, data: .accepted)
        spanDAC.data.script("slice.librarySongs", [songPage])
        let spanDACSpy = LibraryAppleScriptSpy()
        let s1 = libraryScene(spanDAC, spy: spanDACSpy)
        goToSubView(s1, .songs)
        XCTAssertTrue(settleScene(s1) { s1.songsForTest.map(\.id) == ["s1"] })
        XCTAssertEqual(spanDAC.data.sent("slice.librarySongs").count, 1)
        XCTAssertEqual(spanDACSpy.count("onSongs"), 0, "\(companionName) data read the AppleScript library")
        XCTAssertEqual(spanDAC.output.requestCount, 0)
        XCTAssertEqual(spanDAC.built.outputModes, [], "a read built an OUTPUT client")

        // The same MusicTUI output with MusicTUI's own data: AppleScript, and
        // no SpanDAC client of either kind is ever built.
        let open = rig(output: .musicApp, data: .missing)
        let openSpy = LibraryAppleScriptSpy()
        openSpy.songs = [LibrarySong(id: "a1", title: "Old", artist: "X", album: "Y")]
        let s2 = libraryScene(open, spy: openSpy)
        goToSubView(s2, .songs)
        XCTAssertTrue(settleScene(s2) { s2.songsForTest.map(\.id) == ["a1"] })
        XCTAssertGreaterThan(openSpy.count("onSongs"), 0)
        XCTAssertEqual(open.data.requestCount, 0)
        XCTAssertEqual(open.built.dataCount, 0, "open data built a \(companionName) data client")
        XCTAssertEqual(open.built.outputModes, [])
    }

    func testPlaylistsReadFromTheMacWhenTheOutputIsAnIPhone() {
        let r = rig(output: .networkSource("0E6A3F6C-4B51-4D1B-9E1E-5C2A8D3B7F10"), data: .accepted)
        r.data.script("slice.libraryPlaylists", [playlistPage])
        r.data.script("slice.libraryPlaylistTracks", [playlistTracks])
        r.output.script("slice.queue", [queued])
        r.output.script("slice.status", [queued])
        let routing = r.routing
        let s = PlaylistsScene(backend: r.counter.backend, routing: routing, playlists: [], sources: .empty,
                               appQueue: AppQueueStore(), status: r.status, actions: ActionRunner(status: r.status),
                               metaCache: temporaryPlaylistMetaCache().cache,
                               makeProvider: { spanDACDataProvider(routing: routing) },
                               handoff: r.handoff, warmUpSleep: { _ in },
                               screenWidth: { 120 })   // two-zone: no automatic preview read
        XCTAssertTrue(settleScene(s) { s.railNamesForTest == ["Chill"] })
        XCTAssertEqual(r.data.sent("slice.libraryPlaylists").count, 1, "the rail was not read from the Mac")
        XCTAssertEqual(r.output.requestCount, 0, "the iPhone's library was read")

        _ = s.handle(.char("p"))
        XCTAssertTrue(wait { !r.output.sent("slice.queue").isEmpty }, "the play never reached the iPhone")
        XCTAssertEqual(r.output.sent("slice.queue").first?["library_ids"] as? [String], ["p1", "p2"])
        XCTAssertEqual(r.data.sent("slice.libraryPlaylistTracks").count, 1, "the tracks were not read from the Mac")
        XCTAssertTrue(r.data.sent("slice.queue").isEmpty, "the play went to the Mac, not the selected output")
        XCTAssertEqual(r.output.sent("slice.libraryPlaylists").count + r.output.sent("slice.libraryPlaylistTracks").count, 0)
        XCTAssertEqual(r.built.outputModes, [.networkSource("0E6A3F6C-4B51-4D1B-9E1E-5C2A8D3B7F10")])
        XCTAssertEqual(r.handoff.calls, [])
        XCTAssertEqual(r.counter.callCount, 0)
    }

    // MARK: - Plays follow the output

    func testLibraryPlayOnMusicTUIOutputGoesToTheHandoff() {
        let r = rig(output: .musicApp, data: .accepted)
        r.data.script("slice.libraryAlbums", [albumPage])
        // Twice: a proactive preview may read the tracks before the play does.
        r.data.script("slice.libraryAlbumTracks", [containerReply("slice.libraryAlbumTracks", ["t1", "t2", "t3"]),
                                                   containerReply("slice.libraryAlbumTracks", ["t1", "t2", "t3"])])
        r.data.script("slice.librarySongs", [songPage])
        let s = libraryScene(r)

        goToSubView(s, .albums)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("In Rainbows") })
        _ = s.handle(.char("p"))
        XCTAssertTrue(wait { !r.handoff.calls.isEmpty }, "the album never reached the hand-off")
        XCTAssertEqual(r.handoff.calls.first,
                       HandoffSpy.Call(ids: ["t1", "t2", "t3"], startAt: 1, shuffle: false, title: "In Rainbows"))
        XCTAssertTrue(settleScene(s) { r.status.current()?.text == LibraryProvenance.playingOnMusicTUI("In Rainbows") },
                      "got: \(String(describing: r.status.current()?.text))")

        // A song: the row SpanDAC gave, by its id.
        goToSubView(s, .songs)
        XCTAssertTrue(settleScene(s) { s.songsForTest.map(\.id) == ["s1"] })
        _ = s.handle(.enter)
        XCTAssertTrue(wait { r.handoff.calls.count == 2 })
        XCTAssertEqual(r.handoff.calls.last, HandoffSpy.Call(ids: ["s1"], startAt: 1, shuffle: false, title: "Nude"))

        XCTAssertTrue(r.data.sent("slice.queue").isEmpty, "a \(companionName) queue was sent for the MusicTUI output")
        XCTAssertEqual(r.output.requestCount, 0)
        XCTAssertEqual(r.built.outputModes, [], "the MusicTUI output built a \(companionName) output client")
        XCTAssertEqual(r.counter.callCount, 0, "the scene itself reached AppleScript (the hand-off's to do)")
    }

    /// A SpanDAC playlist on the MusicTUI output whose hand-off skipped a song
    /// that is no longer available: the footer says it is playing and how
    /// many were skipped (ruling, 2026-09-24). The live shape, at the scene.
    func testAPlaylistHandOffThatSkippedASongSaysSoOnTheFooter() {
        let r = rig(output: .musicApp, data: .accepted)
        r.data.script("slice.libraryPlaylists", [playlistPage])
        r.data.script("slice.libraryPlaylistTracks", [playlistTracks])
        r.handoff.report = HandoffPlayReport(skippedUnavailable: 1)
        let routing = r.routing
        let s = PlaylistsScene(backend: r.counter.backend, routing: routing, playlists: [], sources: .empty,
                               appQueue: AppQueueStore(), status: r.status, actions: ActionRunner(status: r.status),
                               metaCache: temporaryPlaylistMetaCache().cache,
                               makeProvider: { spanDACDataProvider(routing: routing) },
                               handoff: r.handoff, warmUpSleep: { _ in },
                               screenWidth: { 120 })
        XCTAssertTrue(settleScene(s) { s.railNamesForTest == ["Chill"] })
        _ = s.handle(.char("p"))
        XCTAssertTrue(wait { !r.handoff.calls.isEmpty }, "the playlist never reached the hand-off")
        XCTAssertEqual(r.handoff.calls.first?.ids, ["p1", "p2"])
        let expected = LibraryProvenance.playingOnMusicTUI("Chill") + " 1 song isn't available to \(companionShortName)."
        XCTAssertTrue(settleScene(s) { r.status.current()?.text == expected },
                      "got: \(String(describing: r.status.current()?.text))")
        XCTAssertEqual(r.status.current(now: Date().addingTimeInterval(3600))?.staysUntilStateChange, true,
                       "a skipped song will not play: the notice stays")
        XCTAssertTrue(r.data.sent("slice.queue").isEmpty)
        XCTAssertEqual(r.built.outputModes, [])
    }

    private let playlistTracksWithMissingSongs = """
    {"ok":true,"op":"slice.libraryPlaylistTracks","generation":3,"total":2,
     "items":[{"id":"p1","title":"One","artist":"A","kind":"song"},{"id":"p2","title":"Two","artist":"A","kind":"song"}],
     "next_cursor":null,"skipped_videos":0,"skipped_not_in_library":3,"list_rev":"rev-1"}
    """

    private func playlistsScene(_ r: Rig, width: Int = 120) -> PlaylistsScene {
        let routing = r.routing
        return PlaylistsScene(backend: r.counter.backend, routing: routing, playlists: [], sources: .empty,
                              appQueue: AppQueueStore(), status: r.status, actions: ActionRunner(status: r.status),
                              metaCache: temporaryPlaylistMetaCache().cache,
                              makeProvider: { spanDACDataProvider(routing: routing) },
                              handoff: r.handoff, warmUpSleep: { _ in },
                              screenWidth: { width })
    }

    private func missingSongsPage(_ missing: Int) -> String {
        """
        {"ok":true,"op":"slice.libraryPlaylistTracks","generation":3,"total":2,
         "items":[{"id":"p1","title":"One","artist":"A","kind":"song"},{"id":"p2","title":"Two","artist":"A","kind":"song"}],
         "next_cursor":null,"skipped_videos":0,"skipped_not_in_library":\(missing),"list_rev":"rev-1"}
        """
    }

    /// The count belongs to the read that produced the rows. A preview of the same
    /// playlist (three-zone) that reports a DIFFERENT count must not change what a
    /// play of the displayed drill-in rows announces, whichever lands last.
    private func playDisplayedRowsAfterAPreviewAndADrillIn(previewLandsLast: Bool,
                                                           file: StaticString = #filePath, line: UInt = #line) {
        let r = rig(output: .musicApp, data: .accepted)
        r.data.script("slice.libraryPlaylists", [playlistPage])
        // Arrival order: the preview's read is the first, the drill-in's the second.
        r.data.script("slice.libraryPlaylistTracks", [missingSongsPage(7), missingSongsPage(3)])
        let held = previewLandsLast ? 0 : 1
        r.data.gate(op: "slice.libraryPlaylistTracks", at: held)
        let s = playlistsScene(r, width: 160)
        let idleSnapshot = NowPlayingSnapshot(outcome: .stopped, history: [], surrounding: [])
        let wide = shellLayout(width: 160, height: 30)
        XCTAssertTrue(settleScene(s) { s.railNamesForTest == ["Chill"] }, file: file, line: line)
        // The preview's read is issued first, by the focused rail row.
        XCTAssertTrue(settleScene(s) { r.data.reached(op: "slice.libraryPlaylistTracks", at: 0) },
                      "the preview never asked", file: file, line: line)
        if !previewLandsLast {
            XCTAssertTrue(settleScene(s) { s.previewTitlesForTest("pl1") != nil },
                          "the preview never landed", file: file, line: line)
        }
        _ = s.handle(.enter)   // drill in: the second read
        if previewLandsLast {
            XCTAssertTrue(settleScene(s) { s.render(frame: wide, snapshot: idleSnapshot).contains("Tracks 2") },
                          "the drill-in rows never showed", file: file, line: line)
            r.data.release(op: "slice.libraryPlaylistTracks", at: held)
            XCTAssertTrue(settleScene(s) { s.previewTitlesForTest("pl1") != nil },
                          "the delayed preview never landed", file: file, line: line)
        } else {
            XCTAssertTrue(settleScene(s) { r.data.reached(op: "slice.libraryPlaylistTracks", at: 1) },
                          "the drill-in never asked", file: file, line: line)
            r.data.release(op: "slice.libraryPlaylistTracks", at: held)
            XCTAssertTrue(settleScene(s) { s.render(frame: wide, snapshot: idleSnapshot).contains("Tracks 2") },
                          "the drill-in rows never showed", file: file, line: line)
        }
        for _ in 0..<30 { _ = s.tick(snapshot: idleSnapshot); usleep(2_000) }
        _ = s.handle(.char("p"))
        XCTAssertTrue(wait { !r.handoff.calls.isEmpty }, "the displayed rows never reached the hand-off",
                      file: file, line: line)
        XCTAssertEqual(r.handoff.notInLibraryHandedIn, [3],
                       "the play announced a count that is not the displayed rows' own", file: file, line: line)
        let expected = "Skipped 3 not in your library \u{00B7} " + LibraryProvenance.playingOnMusicTUI("Chill")
        XCTAssertTrue(settleScene(s) { r.status.current()?.text == expected },
                      "got: \(String(describing: r.status.current()?.text))", file: file, line: line)
    }

    func testADelayedPreviewWithADifferentCountDoesNotChangeTheDisplayedRowsCount() {
        playDisplayedRowsAfterAPreviewAndADrillIn(previewLandsLast: true)
    }

    func testAPreviewThatLandedFirstDoesNotChangeTheDisplayedRowsCount() {
        playDisplayedRowsAfterAPreviewAndADrillIn(previewLandsLast: false)
    }

    /// Songs SpanDAC skipped because they are not in the library, on a FRESH read
    /// for a hand-off: the count is handed to the hand-off before it starts (so its
    /// confirmation lines carry it), the posted line leads with it and stays, and
    /// every read asked for the skip.
    func testAFreshPlaylistHandOffCarriesTheNotInLibraryCountIntoTheHandoff() {
        let r = rig(output: .musicApp, data: .accepted)
        r.data.script("slice.libraryPlaylists", [playlistPage])
        r.data.script("slice.libraryPlaylistTracks", [playlistTracksWithMissingSongs])
        let s = playlistsScene(r)
        XCTAssertTrue(settleScene(s) { s.railNamesForTest == ["Chill"] })
        _ = s.handle(.char("p"))
        XCTAssertTrue(wait { !r.handoff.calls.isEmpty }, "the playlist never reached the hand-off")
        XCTAssertEqual(r.handoff.notInLibraryHandedIn, [3], "the count was not in the hand-off's report")
        let expected = "Skipped 3 not in your library \u{00B7} " + LibraryProvenance.playingOnMusicTUI("Chill")
        XCTAssertTrue(settleScene(s) { r.status.current()?.text == expected },
                      "got: \(String(describing: r.status.current()?.text))")
        XCTAssertEqual(r.status.current(now: Date().addingTimeInterval(3600))?.staysUntilStateChange, true)
        let reads = r.data.sent("slice.libraryPlaylistTracks")
        XCTAssertFalse(reads.isEmpty)
        XCTAssertTrue(reads.allSatisfy { $0["skip_not_in_library"] as? Bool == true },
                      "a TUI playlist read did not ask to skip")
    }

    /// The rows already on screen (the drill-in's own read) keep the count they were
    /// read with, so `p` at the tracks pane plays them with no second read and still
    /// says what was skipped.
    func testADisplayedPlaylistKeepsItsNotInLibraryCountForTheHandoff() {
        let r = rig(output: .musicApp, data: .accepted)
        r.data.script("slice.libraryPlaylists", [playlistPage])
        r.data.script("slice.libraryPlaylistTracks", [playlistTracksWithMissingSongs])
        let s = playlistsScene(r)
        XCTAssertTrue(settleScene(s) { s.railNamesForTest == ["Chill"] })
        _ = s.handle(.enter)   // drill in: the feed reads the tracks
        let idleSnapshot = NowPlayingSnapshot(outcome: .stopped, history: [], surrounding: [])
        XCTAssertTrue(settleScene(s) {
            s.render(frame: shellLayout(width: 160, height: 30), snapshot: idleSnapshot).contains("Tracks 2")
        }, "the tracks pane never showed its loaded header")
        for _ in 0..<20 { _ = s.tick(snapshot: idleSnapshot); usleep(2_000) }
        let readsBefore = r.data.sent("slice.libraryPlaylistTracks").count
        _ = s.handle(.char("p"))
        XCTAssertTrue(wait { !r.handoff.calls.isEmpty }, "the displayed playlist never reached the hand-off")
        XCTAssertEqual(r.handoff.notInLibraryHandedIn, [3], "the displayed rows lost the count they were read with")
        XCTAssertEqual(r.data.sent("slice.libraryPlaylistTracks").count, readsBefore, "a second read was sent")
        let expected = "Skipped 3 not in your library \u{00B7} " + LibraryProvenance.playingOnMusicTUI("Chill")
        XCTAssertTrue(settleScene(s) { r.status.current()?.text == expected },
                      "got: \(String(describing: r.status.current()?.text))")
    }

    /// An owned song on the MusicTUI output with SpanDAC data and no DAC on
    /// this Mac: it plays by persistent ID through the hand-off. Nothing asks
    /// for a DAC, and nothing is sent to any SpanDAC to play.
    func testOwnedSongPlaysOnMusicTUIOutputWithoutADAC() {
        let r = rig(output: .musicApp, data: .accepted)
        r.data.script("slice.status", Array(repeating: noDACStatus, count: 8))
        r.data.script("slice.librarySongs", [songPage])
        let s = libraryScene(r)

        goToSubView(s, .songs)
        XCTAssertTrue(settleScene(s) { s.songsForTest.map(\.id) == ["s1"] })
        _ = s.handle(.enter)
        XCTAssertTrue(wait { !r.handoff.calls.isEmpty }, "the song never reached the hand-off")
        XCTAssertEqual(r.handoff.calls.first, HandoffSpy.Call(ids: ["s1"], startAt: 1, shuffle: false, title: "Nude"))
        XCTAssertFalse(r.status.current()?.text.contains("DAC") ?? false,
                       "got: \(String(describing: r.status.current()?.text))")
        XCTAssertTrue(r.data.sent("slice.queue").isEmpty)
        XCTAssertEqual(r.output.requestCount, 0)
        XCTAssertEqual(r.built.outputModes, [])
    }

    func testTheShellsDefaultHandoffRefusesAndPlaysNothing() {
        let r = rig(output: .musicApp, data: .accepted)
        r.data.script("slice.librarySongs", [songPage])
        let routing = r.routing
        let s = LibraryScene(backend: r.counter.backend, routing: routing, sources: LibraryAppleScriptSpy().sources(),
                             appQueue: AppQueueStore(), status: r.status, actions: ActionRunner(status: r.status),
                             makeProvider: { spanDACDataProvider(routing: routing) },
                             handoff: RefusingHandoff(), warmUpSleep: { _ in },
                             resultCache: temporaryResultCache().cache)
        goToSubView(s, .songs)
        XCTAssertTrue(settleScene(s) { s.songsForTest.map(\.id) == ["s1"] })
        _ = s.handle(.enter)
        XCTAssertTrue(wait { r.status.current()?.text == pickASpanDACOutput },
                      "got: \(String(describing: r.status.current()?.text))")
        XCTAssertTrue(r.data.sent("slice.queue").isEmpty)
        XCTAssertEqual(r.output.requestCount, 0)
        XCTAssertEqual(r.counter.callCount, 0)
    }

    // MARK: - Provenance and the stamp

    func testAListFromBeforeTheSwitchReloadsAndRefusesPlay() throws {
        let r = rig(output: .musicApp, data: .missing)
        r.data.script("slice.librarySongs", [songPage])
        let spy = LibraryAppleScriptSpy()
        spy.songs = [LibrarySong(id: "a1", title: "Old", artist: "X", album: "Y")]
        let s = libraryScene(r, spy: spy)
        goToSubView(s, .songs)
        XCTAssertTrue(settleScene(s) { s.songsForTest.map(\.id) == ["a1"] })

        // The person accepts SpanDAC as the data source (the Output tab's
        // switch screen) while this list is on screen; Enter lands before the
        // Library tab ticks again.
        XCTAssertEqual(try r.routing.acceptSpanDACData(readiness: { .ready }), .switched(to: .spandacMac))
        _ = s.handle(.enter)
        XCTAssertTrue(wait { r.status.current()?.text == listFromBeforeSpanDACSwitch },
                      "got: \(String(describing: r.status.current()?.text))")
        XCTAssertEqual(r.counter.callCount, 0, "a list from before the switch reached AppleScript")
        XCTAssertEqual(r.handoff.calls, [])
        XCTAssertEqual(r.built.outputModes, [])

        // The next tick reloads the list from SpanDAC on this Mac.
        XCTAssertTrue(settleScene(s) { s.songsForTest.map(\.id) == ["s1"] }, "the list did not reload from \(companionName)")
        XCTAssertEqual(r.data.sent("slice.librarySongs").count, 1)
    }

    func testAPlayWhoseReadCrossedASwitchPlaysNothing() throws {
        let r = rig(output: .source, data: .accepted)
        r.data.script("slice.libraryArtists", [artistPage])
        r.data.script("slice.libraryArtistAlbums", [#"{"ok":true,"op":"slice.libraryArtistAlbums","generation":3,"library_instance":"inst-A","items":[{"id":"al1","title":"In Rainbows","artist":"Radiohead","track_count":4,"kind":"album"}],"stale":false,"refreshing":false}"#])
        r.data.script("slice.libraryAlbumTracks", [containerReply("slice.libraryAlbumTracks", ["t1", "t2"])])
        r.data.gate(op: "slice.libraryArtistAlbums", at: 0)
        r.output.script("slice.queue", [queued])
        let s = libraryScene(r)

        goToSubView(s, .artists)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("Radiohead") })
        _ = s.handle(.char("p"))
        XCTAssertTrue(wait { r.data.reached(op: "slice.libraryArtistAlbums", at: 0) }, "the play never read the albums")

        // The output moves while the play's read is in flight.
        let switched = try r.routing.switchMode(to: .networkSource("0E6A3F6C-4B51-4D1B-9E1E-5C2A8D3B7F10"), readiness: { .ready },
                                                pauseOutgoing: { _ in true }, dropQueue: { _ in })
        XCTAssertEqual(switched, .switched(to: .networkSource("0E6A3F6C-4B51-4D1B-9E1E-5C2A8D3B7F10")))
        r.data.release(op: "slice.libraryArtistAlbums")

        XCTAssertTrue(wait { r.status.current()?.text == sourceChangedNothingPlayed },
                      "got: \(String(describing: r.status.current()?.text))")
        XCTAssertTrue(r.output.sent("slice.queue").isEmpty, "a play whose read crossed a switch reached an output")
        XCTAssertTrue(r.data.sent("slice.queue").isEmpty)
        XCTAssertEqual(r.handoff.calls, [])
        XCTAssertEqual(r.built.outputModes, [], "an output client was built for a play that must not run")
    }

    /// Codex 117, finding 1: an output switch that lands while `slice.listRev` is
    /// in flight is refused with `perform`'s own sentence. The fallback listing read
    /// is never started (it would answer `too_large` here), and no output client is
    /// built for the stale play.
    private func switchWhileTheRevisionIsHeld(kind: String, listingOp: String, listingPage: String,
                                              listingReply: String, scene scenePicker: (LibraryScene) -> Void) throws {
        let r = rig(output: .source, data: .accepted)
        r.data.stickyStatus = true
        r.data.script("slice.status", [#"{"ok":true,"op":"slice.status","status":{"playback":"idle","contract":3,"authorization":"authorized","capabilities":["play.library"]}}"#])
        r.data.script(kind == "album" ? "slice.libraryAlbums" : "slice.libraryArtists", [listingPage])
        r.data.script("slice.listRev", [#"{"ok":true,"op":"slice.listRev","kind":"\#(kind)","list_rev":"rev-1","count":1001}"#])
        r.data.gate(op: "slice.listRev", at: 0)
        r.data.script(listingOp, [listingReply])
        let s = libraryScene(r)
        goToSubView(s, kind == "album" ? .albums : .artists)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains(kind == "album" ? "In Rainbows" : "Radiohead") })
        let listingReadsBefore = r.data.sent(listingOp).count   // an album's preview may have read it already
        _ = s.handle(.char("p"))
        XCTAssertTrue(wait { r.data.reached(op: "slice.listRev", at: 0) }, "the play never asked for the revision")

        let switched = try r.routing.switchMode(to: .networkSource("0E6A3F6C-4B51-4D1B-9E1E-5C2A8D3B7F10"), readiness: { .ready },
                                                pauseOutgoing: { _ in true }, dropQueue: { _ in })
        XCTAssertEqual(switched, .switched(to: .networkSource("0E6A3F6C-4B51-4D1B-9E1E-5C2A8D3B7F10")))
        r.data.release(op: "slice.listRev")

        XCTAssertTrue(wait { r.status.current()?.text != nil && r.status.current()?.text != "" && r.status.current()?.isError == true },
                      "got: \(String(describing: r.status.current()?.text))")
        XCTAssertEqual(r.status.current()?.text, sourceChangedNothingPlayed,
                       "the stale play showed the fallback read's sentence instead")
        XCTAssertEqual(r.data.sent(listingOp).count, listingReadsBefore, "a fallback listing read started after the switch")
        XCTAssertEqual(r.data.sent("slice.listRev").count, 1)
        XCTAssertTrue(r.output.sent("slice.queue").isEmpty)
        XCTAssertTrue(r.output.sent("slice.playLibrary").isEmpty)
        XCTAssertEqual(r.built.outputModes, [], "an output client was built for a play that must not run")
    }

    func testAnAlbumPlayWhoseRevisionReadCrossedASwitchIsRefusedBeforeAnyFallbackRead() throws {
        try switchWhileTheRevisionIsHeld(
            kind: "album", listingOp: "slice.libraryAlbumTracks", listingPage: albumPage,
            listingReply: #"{"ok":false,"op":"slice.libraryAlbumTracks","error":{"kind":"too_large","detail":"Too many songs to list."}}"#,
            scene: { _ in })
    }

    // MARK: - Blocked and open data

    func testBlockedStateLibraryIsTheShippedPathAndPlaysNothing() {
        // A stored SpanDAC output with no data.json at all: C-REPAIR.
        let r = rig(output: .source, data: .missing)
        XCTAssertEqual(r.routing.selection, .outputBlocked(stored: .source))
        let spy = LibraryAppleScriptSpy()
        spy.songs = [LibrarySong(id: "a1", title: "Old", artist: "X", album: "Y")]
        let s = libraryScene(r, spy: spy)

        goToSubView(s, .songs)
        XCTAssertTrue(settleScene(s) { s.songsForTest.map(\.id) == ["a1"] })
        XCTAssertGreaterThan(spy.count("onSongs"), 0, "blocked reads must run the shipped AppleScript read")

        _ = s.handle(.enter)
        XCTAssertTrue(wait { r.status.current()?.text == finishSwitchingToSpanDAC },
                      "got: \(String(describing: r.status.current()?.text))")
        s.playAlbum(title: "Album", artist: "A", shuffle: false)
        XCTAssertTrue(wait { r.status.current()?.text == finishSwitchingToSpanDAC })
        // The first refusal already put that text up, so the wait above says
        // nothing about the second play: wait for the action queue to run both
        // to their ends, then assert nothing got past the refusal.
        r.actions.waitUntilIdle()

        XCTAssertEqual(r.counter.callCount, 0, "a blocked play reached AppleScript")
        XCTAssertEqual(r.built.dataCount, 0, "blocked built a \(companionName) data client")
        XCTAssertEqual(r.built.outputModes, [], "blocked built a \(companionName) output client")
        XCTAssertEqual(r.data.requestCount + r.output.requestCount, 0)
        XCTAssertEqual(r.handoff.calls, [])
    }

    func testOpenDataLibraryIsTheShippedAppleScriptPath() {
        let r = rig(output: .musicApp, data: .missing)
        let queue = AppQueueStore()
        let tracks = (1...3).map { TrackListEntry(index: $0, name: "T\($0)", artist: "A", isCurrent: false, album: "Album") }
        let spy = LibraryAppleScriptSpy()
        spy.songs = [LibrarySong(id: "a1", title: "Old", artist: "X", album: "Y")]
        let s = libraryScene(r, spy: spy, appQueue: queue, resolved: AlbumResolution(tracks: tracks, matched: 3))

        goToSubView(s, .songs)
        XCTAssertTrue(settleScene(s) { s.songsForTest.map(\.id) == ["a1"] })
        XCTAssertGreaterThan(spy.count("onSongs"), 0)

        // The shipped album body: the app-owned queue, then AppleScript.
        // Wait on the rig's action runner, not a clock: the first exec of the
        // counter's freshly written fake costs 1.5-2.3 s under the system temp
        // folder on the Studio (measured 2026-11-03), which raced the old 3 s wait.
        s.playAlbum(title: "Album", artist: "A", shuffle: false)
        r.actions.waitUntilIdle()
        XCTAssertEqual(queue.read()?.displayName, "Album", "the shipped album body did not run")
        XCTAssertEqual(queue.read()?.tracks.count, 3)
        XCTAssertGreaterThan(r.counter.callCount, 0, "the shipped body never reached AppleScript")

        // A song row plays through the shipped AppleScript resolution too.
        let before = r.counter.callCount
        _ = s.handle(.enter)
        r.actions.waitUntilIdle()
        XCTAssertGreaterThan(r.counter.callCount, before, "the shipped song path never reached AppleScript")

        XCTAssertEqual(r.built.dataCount, 0, "open data built a \(companionName) data client")
        XCTAssertEqual(r.built.outputModes, [], "open data built a \(companionName) output client")
        XCTAssertEqual(r.data.requestCount + r.output.requestCount, 0)
        XCTAssertEqual(r.handoff.calls, [])
    }

    // MARK: - A saturated cooperative pool

    /// The shipped AppleScript plays must not depend on Swift's cooperative
    /// thread pool. They used to: `syncRun` parked the caller on a semaphore
    /// and ran the subprocess in a new `Task`, so with every pool thread busy
    /// the play's AppleScript never started (the app queue was set at once, the
    /// AppleScript call did not happen for as long as the pool stayed full).
    /// This occupies every pool thread for a few seconds, then plays an album
    /// and a song row and requires each to reach AppleScript within the usual
    /// 3-second wait, while the pool is still full.
    func testShippedAppleScriptPlaysDoNotWaitOnASaturatedCooperativePool() {
        let r = rig(output: .musicApp, data: .missing)
        let queue = AppQueueStore()
        let tracks = (1...3).map { TrackListEntry(index: $0, name: "T\($0)", artist: "A", isCurrent: false, album: "Album") }
        let spy = LibraryAppleScriptSpy()
        spy.songs = [LibrarySong(id: "a1", title: "Old", artist: "X", album: "Y")]
        let s = libraryScene(r, spy: spy, appQueue: queue, resolved: AlbumResolution(tracks: tracks, matched: 3))

        goToSubView(s, .songs)
        XCTAssertTrue(settleScene(s) { s.songsForTest.map(\.id) == ["a1"] })

        // Run the counter's fake interpreter once, here, before the pool is
        // held. The first exec of a freshly written script costs macOS a
        // one-time check of the new file (measured 1.6 to 2.9 s on the Studio,
        // and 8.6 s once under heavy machine load; a
        // second exec of the same file takes about 20 ms). Paid inside the
        // 3-second wait below, that cost alone turned this test red with the
        // pool doing nothing wrong. This call blocks the test's own thread,
        // not the pool, and the pool is not yet saturated.
        _ = try? r.counter.backend.runBlocking("warm-up")
        XCTAssertEqual(r.counter.callCount, 1, "the warm-up never reached the fake interpreter")

        withSaturatedCooperativePool {
            let before = r.counter.callCount
            s.playAlbum(title: "Album", artist: "A", shuffle: false)
            XCTAssertTrue(wait { queue.read()?.displayName == "Album" }, "the shipped album body did not run")
            XCTAssertTrue(wait { r.counter.callCount > before },
                          "with the cooperative pool full, the album play never reached AppleScript")
        }

        withSaturatedCooperativePool {
            let before = r.counter.callCount
            _ = s.handle(.enter)
            XCTAssertTrue(wait { r.counter.callCount > before },
                          "with the cooperative pool full, the song row never reached AppleScript")
        }

        XCTAssertEqual(r.built.dataCount, 0)
        XCTAssertEqual(r.built.outputModes, [])
        XCTAssertEqual(r.handoff.calls, [])
    }

    /// Fill every cooperative-pool thread with a blocker, run `body` while they
    /// are all held, then release and join every blocker before returning, so
    /// nothing leaks into the next test, including when an assertion here or
    /// in `body` fails.
    ///
    /// The pool's width is measured, not assumed: it starts one blocker per
    /// active processor, then adds one at a time until an added blocker cannot
    /// start, which is the evidence the pool is full. Each blocker waits on a
    /// release semaphore that is signalled only after `body`, so the pool stays
    /// full for all of `body`'s waits; the 10-second bound on that wait is only
    /// a safety net should the release never come.
    private func withSaturatedCooperativePool(_ body: () -> Void) {
        let release = ReleaseGate()
        let joined = DispatchGroup()
        let started = AtomicCounter()
        var blockers: [Task<Void, Never>] = []
        func addBlocker() {
            joined.enter()
            blockers.append(Task.detached {
                started.increment()
                release.hold(atMost: 10)
                joined.leave()
            })
        }
        defer {
            // One signal per blocker, including one still queued for a thread:
            // it takes its signal once a released blocker frees one.
            release.open(blockers.count)
            if joined.wait(timeout: .now() + 15) == .timedOut {
                blockers.forEach { $0.cancel() }
                XCTFail("the saturating tasks did not finish after release")
            }
        }

        let initial = ProcessInfo.processInfo.activeProcessorCount
        for _ in 0..<initial { addBlocker() }
        guard wait(seconds: 2, { started.value == initial }) else {
            return XCTFail("only \(started.value) of \(initial) blockers started")
        }
        var saturated = false
        for _ in 0..<(initial * 4) {
            let before = started.value
            addBlocker()
            if !wait(seconds: 0.3, { started.value > before }) { saturated = true; break }
        }
        guard saturated else {
            return XCTFail("\(started.value) blockers all started; the pool is not saturated")
        }
        body()
    }

    /// The blockers' release, behind sync methods: a blocking semaphore wait
    /// written directly in a `Task` body is flagged in an async context.
    private final class ReleaseGate: @unchecked Sendable {
        private let semaphore = DispatchSemaphore(value: 0)
        func hold(atMost seconds: Double) { _ = semaphore.wait(timeout: .now() + seconds) }
        func open(_ count: Int) { for _ in 0..<count { semaphore.signal() } }
    }

    private final class AtomicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.lock(); count += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    }
}
