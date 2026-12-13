import XCTest
@testable import music

/// C3: the Library tab's drill-in, tracks and play, by Bridge ids only — no
/// `(title, artist, album)` join. Uses the shared `BridgeLibraryReadsWire` /
/// `LibraryAppleScriptSpy` / `libraryTestScene` from `BridgeLibraryTestSupport.swift`.
final class BridgeLibraryPlaySceneTests: XCTestCase {

    // >= 138 columns for `.three` zone mode (rail + hero + right pane), so
    // the right pane's track titles are actually rendered — at 100 columns
    // (`.two` mode) the right pane never draws at all, which is not this
    // test's property to prove.
    private let frame = shellLayout(width: 140, height: 30)
    private let idle = NowPlayingSnapshot(outcome: .stopped, history: [], surrounding: [])

    private let albumPage = """
    {"ok":true,"op":"slice.libraryAlbums","generation":3,"total":1,
     "items":[{"id":"al1","title":"In Rainbows","artist":"Radiohead","track_count":3,"kind":"album"}],
     "next_cursor":null}
    """
    private func trackReply(_ ids: [String]) -> String {
        let items = ids.map { "{\"id\":\"\($0)\",\"title\":\"T\($0)\",\"artist\":\"Radiohead\",\"album\":\"In Rainbows\",\"kind\":\"song\"}" }
            .joined(separator: ",")
        return "{\"ok\":true,\"op\":\"slice.libraryAlbumTracks\",\"generation\":3,\"items\":[\(items)]}"
    }
    private static let queued = """
    {"ok":true,"op":"slice.queue","status":{"playback":"playing","title":"T","artist":"A",
     "contract":3,"authorization":"authorized","queue":{"phase":"complete","requested":1,"present":1,"index":0}}}
    """
    /// Addendum U: the same success reply, with `skipped_unavailable` set.
    /// `Self.queued` above (no field at all) is the "absent -> 0, older
    /// Bridge" case, exercised by every test that already uses it unedited.
    private static func queuedReply(skippedUnavailable: Int) -> String {
        """
        {"ok":true,"op":"slice.queue","skipped_unavailable":\(skippedUnavailable),
         "status":{"playback":"playing","title":"T","artist":"A",
         "contract":3,"authorization":"authorized","queue":{"phase":"complete","requested":1,"present":1,"index":0}}}
        """
    }

    private func settleQueued(_ wire: BridgeLibraryReadsWire, seconds: Double = 3.0) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if !wire.sent("slice.queue").isEmpty { return true }
            usleep(5_000)
        }
        return !wire.sent("slice.queue").isEmpty
    }

    // MARK: - Album tracks

    // Named for what the body actually does (drills in via Enter), not
    // "focusing" — the `.three`-zone-mode PROACTIVE preview kick (fired by
    // merely focusing a row while browsing, before any Enter) depends on
    // `ScreenFrame.current()`'s real terminal width, which is test-environment
    // dependent and not this test's to assume; `testAStaleAlbumTracksResult…`
    // below drills in explicitly for the same reason.
    func testDrillingIntoABridgeAlbumSendsLibraryAlbumTracksAndTheSpyIsNeverAsked() {
        let wire = BridgeLibraryReadsWire(["slice.libraryAlbums": [albumPage],
                                          "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3"])]])
        let spy = LibraryAppleScriptSpy()
        let s = libraryTestScene(flag: BridgeSelectedFlag(true), wire: wire, spy: spy)

        goToSubView(s, .albums)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("In Rainbows") })
        _ = s.handle(.enter)   // drill into the album's tracks

        XCTAssertTrue(settleScene(s) { !wire.sent("slice.libraryAlbumTracks").isEmpty })
        XCTAssertEqual(wire.sent("slice.libraryAlbumTracks").first?["id"] as? String, "al1")
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("Tt1") })
        XCTAssertEqual(spy.count("onAlbumTracks"), 0)
        XCTAssertEqual(spy.count("onAlbumCover"), 0, "SpanDAC albums must get the gradient, never a cover fetch")
    }

    // MARK: - Album play

    func testEnterOnATrackSendsLibraryIdsFromThatRowOnwardInOrder() {
        let wire = BridgeLibraryReadsWire(["slice.libraryAlbums": [albumPage],
                                          "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3"])],
                                          "slice.queue": [Self.queued]])
        let s = libraryTestScene(flag: BridgeSelectedFlag(true), wire: wire, spy: LibraryAppleScriptSpy())

        goToSubView(s, .albums)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("In Rainbows") })
        _ = s.handle(.enter)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("Tt2") })
        _ = s.handle(.down)     // row 2 (0-indexed cursor 1)
        _ = s.handle(.enter)    // play from row 2 onward

        XCTAssertTrue(settleQueued(wire))
        let req = wire.sent("slice.queue").first
        XCTAssertEqual(req?["library_ids"] as? [String], ["t2", "t3"])
        XCTAssertNil(req?["rows"], "the join's row shape must never be sent")
        XCTAssertNil(req?["ids"], "the catalogue-id shape must never be sent")
        // Enter on a specific track row is a chosen start point (Codex's
        // review, Bridge-as-built) — `start_required` must be true.
        XCTAssertEqual(req?["start_required"] as? Bool, true)
    }

    func testPOnTheAlbumRailSendsEveryId() {
        let wire = BridgeLibraryReadsWire(["slice.libraryAlbums": [albumPage],
                                          "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3"])],
                                          "slice.queue": [Self.queued]])
        let s = libraryTestScene(flag: BridgeSelectedFlag(true), wire: wire, spy: LibraryAppleScriptSpy())

        goToSubView(s, .albums)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("In Rainbows") })
        _ = s.handle(.char("p"))

        XCTAssertTrue(settleQueued(wire))
        let req = wire.sent("slice.queue").first
        XCTAssertEqual(req?["library_ids"] as? [String], ["t1", "t2", "t3"])
        // `p` on the rail is a whole-collection play, no chosen start row —
        // `start_required` must be sent explicitly as `false` (Codex's
        // review f70150a0: an absent field is now treated as legacy and
        // refused, so omission is no longer valid).
        XCTAssertEqual(req?["start_required"] as? Bool, false)
    }

    func testSOnTheAlbumRailSendsTheSameSetInSomeOrder() {
        let wire = BridgeLibraryReadsWire(["slice.libraryAlbums": [albumPage],
                                          "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3"])],
                                          "slice.queue": [Self.queued]])
        let s = libraryTestScene(flag: BridgeSelectedFlag(true), wire: wire, spy: LibraryAppleScriptSpy())

        goToSubView(s, .albums)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("In Rainbows") })
        _ = s.handle(.char("s"))

        XCTAssertTrue(settleQueued(wire))
        let req = wire.sent("slice.queue").first
        let ids = req?["library_ids"] as? [String] ?? []
        XCTAssertEqual(Set(ids), Set(["t1", "t2", "t3"]))
        // `s` shuffles the whole rail's collection, no chosen start row —
        // `start_required` must be sent explicitly as `false`.
        XCTAssertEqual(req?["start_required"] as? Bool, false)
    }

    // MARK: - Addendum U: unavailable songs (U-R5/U-R6)

    func testPOnAnAlbumWithOneUnavailableSongReducesTheCountAndAppendsTheSingularNotice() {
        let wire = BridgeLibraryReadsWire(["slice.libraryAlbums": [albumPage],
                                          "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3"])],
                                          "slice.queue": [Self.queuedReply(skippedUnavailable: 1)],
                                          "slice.status": [Self.queued]])
        wire.stickyStatus = true   // a play reads SpanDAC's capabilities before it queues
        let status = StatusStore()
        let s = libraryTestScene(flag: BridgeSelectedFlag(true), wire: wire, spy: LibraryAppleScriptSpy(), status: status)

        goToSubView(s, .albums)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("In Rainbows") })
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleQueued(wire))
        // library_ids still carries every row the client sent (U-R3's drop
        // happens on Bridge, not here) — the client only reduces the COUNT
        // it displays and appends the notice.
        XCTAssertEqual(wire.sent("slice.queue").first?["library_ids"] as? [String], ["t1", "t2", "t3"])
        XCTAssertNil(wire.sent("slice.queue").first?["skip_not_in_library"],
                     "a Library album play does not ask the output to skip songs")
        XCTAssertNil(wire.sent("slice.queue").first?["skip_repeated"],
                     "a Library album play does not ask the output to drop repeats")
        XCTAssertTrue(settleScene(s) {
            status.current()?.text == "Playing 'In Rainbows' on \(companionShortName) \u{2014} 2 tracks. 1 song isn't available to \(companionShortName)."
        }, "got: \(String(describing: status.current()?.text))")
        // A song that will not play: the notice stays past any short timeout.
        XCTAssertEqual(status.current(now: Date().addingTimeInterval(3600))?.staysUntilStateChange, true)
    }

    // MARK: - An accepted queue whose follow-up status read fails
    //
    // The queue reply is where the output's skip count lives. When SpanDAC ACCEPTS the queue
    // and the status read after it fails, the play started and is unconfirmed: the footer
    // says so (the playlist play's own words), the count follows it, the accepted queue is
    // never sent again (a status that is `warming` included), and the rows and token stay.

    private let statusRefusedAfterQueue = """
    {"ok":false,"op":"slice.status","error":{"kind":"player_disconnected","detail":"the player stopped answering"}}
    """
    private let statusWarmingAfterQueue = """
    {"ok":false,"op":"slice.status","error":{"kind":"warming","detail":"preparing your library","retry_after":0.5}}
    """
    private let readableStatus = """
    {"ok":true,"op":"slice.status","status":{"playback":"playing","title":"T","artist":"A","contract":3,
     "authorization":"authorized","queue":{"phase":"complete","requested":1,"present":1,"index":0}}}
    """
    private let artistsPage = """
    {"ok":true,"op":"slice.libraryArtists","generation":3,"total":1,
     "items":[{"id":"ar1","title":"Radiohead","kind":"artist"}],"next_cursor":null}
    """
    private let artistAlbumsPage = #"{"ok":true,"op":"slice.libraryArtistAlbums","generation":3,"library_instance":"inst-A","items":[{"id":"al1","title":"In Rainbows","artist":"Radiohead","track_count":4,"kind":"album"}],"stale":false,"refreshing":false}"#
    private let songsListPage = """
    {"ok":true,"op":"slice.librarySongs","generation":3,"total":1,
     "items":[{"id":"s1","title":"Nude","artist":"Radiohead","album":"In Rainbows","kind":"song"}],
     "next_cursor":null}
    """

    private enum UnconfirmedPlay { case album, artist, song }

    /// Plays on a wire whose `slice.status` answers until the queue is served and
    /// `statusAfterQueue` after it. Returns the wire, the footer text, whether it stays,
    /// and the routing coordinator.
    private func playWithStatusFailingAfterTheQueue(
        _ play: UnconfirmedPlay, statusAfterQueue: String, unavailable: Int = 0, file: StaticString = #filePath,
        line: UInt = #line) -> (wire: BridgeLibraryReadsWire, footer: String?, stays: Bool?, routing: RoutingCoordinator) {
        let queueReply = "{\"ok\":true,\"op\":\"slice.queue\",\"queue_token\":\"tok-1\",\"skipped_unavailable\":\(unavailable)}"
        let wire = BridgeLibraryReadsWire(["slice.libraryAlbums": [albumPage],
                                          "slice.libraryArtists": [artistsPage],
                                          "slice.libraryArtistAlbums": [artistAlbumsPage, artistAlbumsPage],
                                          "slice.librarySongs": [songsListPage],
                                          "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3", "t4"])],
                                          "slice.queue": [queueReply]])
        var queueServed = false
        wire.handler = { op, _ in
            if op == "slice.queue" { queueServed = true; return nil }
            guard op == "slice.status" else { return nil }
            return queueServed ? statusAfterQueue : self.readableStatus
        }
        let status = StatusStore()
        let store = PlaybackModeStore(path: NSTemporaryDirectory() + "mode-\(UUID().uuidString).json")
        store.set(.source)
        let routing = RoutingCoordinator(store: store, surface: .tui,
                                         makeSource: { SourceAppClient(path: "/nonexistent", transport: wire.transport) })
        let s = libraryTestScene(flag: BridgeSelectedFlag(true), wire: wire, spy: LibraryAppleScriptSpy(),
                                 status: status, routing: routing)
        switch play {
        case .album:
            goToSubView(s, .albums)
            XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("In Rainbows") }, file: file, line: line)
            _ = s.handle(.char("p"))
        case .artist:
            goToSubView(s, .artists)
            XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("Radiohead") }, file: file, line: line)
            _ = s.handle(.char("p"))
        case .song:
            goToSubView(s, .songs)
            XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("Nude") }, file: file, line: line)
            _ = s.handle(.enter)
        }
        XCTAssertTrue(settleQueued(wire), file: file, line: line)
        _ = settleScene(s) { status.current()?.text.contains(companionShortName) == true }
        return (wire, status.current()?.text,
                status.current(now: Date().addingTimeInterval(3600))?.staysUntilStateChange, routing)
    }

    func testAnAlbumQueueAcceptedWhoseStatusReadFailsKeepsItsUnavailableCountAndSendsTheQueueOnce() {
        let r = playWithStatusFailingAfterTheQueue(.album, statusAfterQueue: statusRefusedAfterQueue, unavailable: 1)
        XCTAssertEqual(r.wire.sent("slice.queue").count, 1, "an accepted queue is never sent again")
        XCTAssertEqual(r.footer, "Play was requested, but \(companionShortName) didn't confirm 'In Rainbows' started."
                       + " 1 song isn't available to \(companionShortName).")
        XCTAssertEqual(r.stays, true, "an unconfirmed play's line stays until something changes")
        XCTAssertEqual(r.routing.spanDACPlay()?.token, "tok-1", "the accepted queue's token is kept")
        XCTAssertEqual(r.routing.spanDACPlay()?.rows.map(\.id), ["t1", "t2", "t3", "t4"], "the rows sent are kept")
    }

    func testAnAlbumQueueAcceptedWhoseStatusIsWarmingDoesNotReplayTheQueue() {
        let r = playWithStatusFailingAfterTheQueue(.album, statusAfterQueue: statusWarmingAfterQueue, unavailable: 2)
        XCTAssertEqual(r.wire.sent("slice.queue").count, 1, "a status that is warming must not re-send an accepted queue")
        XCTAssertEqual(r.footer, "Play was requested, but \(companionShortName) didn't confirm 'In Rainbows' started."
                       + " 2 songs aren't available to \(companionShortName).")
    }

    func testAnArtistQueueAcceptedWhoseStatusReadFailsKeepsItsUnavailableCountAndSendsTheQueueOnce() {
        let r = playWithStatusFailingAfterTheQueue(.artist, statusAfterQueue: statusWarmingAfterQueue, unavailable: 2)
        XCTAssertEqual(r.wire.sent("slice.queue").count, 1, "an accepted queue is never sent again")
        XCTAssertEqual(r.footer, "Play was requested, but \(companionShortName) didn't confirm 'Radiohead' started."
                       + " 2 songs aren't available to \(companionShortName).")
        XCTAssertEqual(r.stays, true)
        XCTAssertEqual(r.routing.spanDACPlay()?.token, "tok-1")
    }

    func testASongQueueAcceptedWhoseStatusIsWarmingSaysItWasRequestedAndSendsTheQueueOnce() {
        let r = playWithStatusFailingAfterTheQueue(.song, statusAfterQueue: statusWarmingAfterQueue)
        XCTAssertEqual(r.wire.sent("slice.queue").count, 1, "a status that is warming must not re-send an accepted queue")
        XCTAssertEqual(r.footer, "Play was requested, but \(companionShortName) didn't confirm 'Nude' started.")
        XCTAssertEqual(r.stays, true)
        XCTAssertEqual(r.routing.spanDACPlay()?.token, "tok-1")
    }

    // MARK: - Up Next after SpanDAC left a song out of a Library play

    /// SpanDAC's `row` indexes the request sent, so a skipped song shifts nothing; but a
    /// status WITHOUT `next_rows` would have the sent order stand in for the player's and
    /// list the skipped song. The play records its sent order as unreliable, so only the
    /// playing row shows.
    private func upNextAfterASkip(_ play: UnconfirmedPlay) throws -> (sentOrderUnreliable: Bool, names: [String]) {
        let r = playWithStatusFailingAfterTheQueue(play, statusAfterQueue: readableStatus, unavailable: 1)
        let noNextRows = """
        {"ok":true,"op":"slice.status","status":{"playback":"playing","title":"Tt1","artist":"Radiohead","contract":3,
         "authorization":"authorized","row":0,"queue_token":"tok-1",
         "queue":{"phase":"complete","requested":4,"present":3,"index":0}}}
        """
        r.wire.handler = { op, _ in op == "slice.status" ? noNextRows : nil }
        let status = try SourceAppClient(path: "/nonexistent", transport: r.wire.transport).control.status()
        let recorded = try XCTUnwrap(r.routing.spanDACPlay())
        let window = spanDACQueueWindow(sent: recorded.rows, token: recorded.token,
                                        sentOrderUnreliable: recorded.sentOrderUnreliable, status: status)
        return (recorded.sentOrderUnreliable, window.entries.map(\.name))
    }

    func testAnAlbumPlayThatSpanDACSkippedASongOfListsNoSkippedSongWhenTheStatusHasNoNextRows() throws {
        let r = try upNextAfterASkip(.album)
        XCTAssertTrue(r.sentOrderUnreliable)
        XCTAssertEqual(r.names, ["Tt1"], "a song SpanDAC may have skipped was listed as queued")
    }

    func testAnArtistPlayThatSpanDACSkippedASongOfListsNoSkippedSongWhenTheStatusHasNoNextRows() throws {
        let r = try upNextAfterASkip(.artist)
        XCTAssertTrue(r.sentOrderUnreliable)
        XCTAssertEqual(r.names, ["Tt1"])
    }

    // A one-song queue SpanDAC skips the song of is refused, not accepted (a queue that keeps
    // nothing), so a song play never carries a skip and records its order as it always did.

    func testAnAlbumPlayNothingWasSkippedFromKeepsItsInOrderUpNext() throws {
        let r = playWithStatusFailingAfterTheQueue(.album, statusAfterQueue: readableStatus, unavailable: 0)
        XCTAssertEqual(r.routing.spanDACPlay()?.sentOrderUnreliable, false)
    }

    func testAReadableStatusAfterTheAlbumQueueStillPostsTheOrdinaryLine() {
        let r = playWithStatusFailingAfterTheQueue(.album, statusAfterQueue: readableStatus, unavailable: 1)
        XCTAssertEqual(r.footer, "Playing 'In Rainbows' on \(companionShortName) \u{2014} 3 tracks. 1 song isn't available to \(companionShortName).")
    }

    func testPOnAnArtistWithTwoUnavailableSongsAppendsThePluralNotice() {
        let artistPage = """
        {"ok":true,"op":"slice.libraryArtists","generation":3,"total":1,
         "items":[{"id":"ar1","title":"Radiohead","kind":"artist"}],"next_cursor":null}
        """
        let albums = #"{"ok":true,"op":"slice.libraryArtistAlbums","generation":3,"library_instance":"inst-A","items":[{"id":"al1","title":"In Rainbows","artist":"Radiohead","track_count":4,"kind":"album"}],"stale":false,"refreshing":false}"#
        let wire = BridgeLibraryReadsWire(["slice.libraryArtists": [artistPage],
                                          "slice.libraryArtistAlbums": [albums, albums],
                                          "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3", "t4"])],
                                          "slice.queue": [Self.queuedReply(skippedUnavailable: 2)],
                                          "slice.status": [Self.queued]])
        wire.stickyStatus = true   // a play reads SpanDAC's capabilities before it queues
        let status = StatusStore()
        let s = libraryTestScene(flag: BridgeSelectedFlag(true), wire: wire, spy: LibraryAppleScriptSpy(), status: status)

        goToSubView(s, .artists)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("Radiohead") })
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleQueued(wire))
        // Artists have no track-level entry point — `p` here is always a
        // whole-collection play, so `start_required` must be sent explicitly
        // as `false`.
        XCTAssertEqual(wire.sent("slice.queue").first?["start_required"] as? Bool, false)
        XCTAssertTrue(settleScene(s) {
            status.current()?.text == "Playing 'Radiohead' on \(companionShortName) \u{2014} 2 tracks. 2 songs aren't available to \(companionShortName)."
        }, "got: \(String(describing: status.current()?.text))")
    }

    /// A reply with NO `skipped_unavailable` field at all (an older Bridge,
    /// or simply nothing to report) reads 0 — the count and the sentence stay
    /// exactly what they were before Addendum U.
    func testAReplyWithNoSkippedUnavailableFieldShowsNoNoticeAndTheFullCount() {
        let wire = BridgeLibraryReadsWire(["slice.libraryAlbums": [albumPage],
                                          "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3"])],
                                          "slice.queue": [Self.queued],
                                          "slice.status": [Self.queued]])
        wire.stickyStatus = true   // a play reads SpanDAC's capabilities before it queues
        let status = StatusStore()
        let s = libraryTestScene(flag: BridgeSelectedFlag(true), wire: wire, spy: LibraryAppleScriptSpy(), status: status)

        goToSubView(s, .albums)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("In Rainbows") })
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleQueued(wire))
        XCTAssertTrue(settleScene(s) {
            status.current()?.text == "Playing 'In Rainbows' on \(companionShortName) \u{2014} 3 tracks."
        }, "got: \(String(describing: status.current()?.text))")
        // Everything plays: a transient status, which still expires.
        XCTAssertEqual(status.current()?.staysUntilStateChange, false)
    }

    // MARK: - Failures

    func testAFailedTracksReadShowsBridgesSentenceInThePane() {
        let noAccess = """
        {"ok":false,"op":"slice.libraryAlbumTracks","error":{"kind":"unauthorized","detail":"no access"}}
        """
        let wire = BridgeLibraryReadsWire(["slice.libraryAlbums": [albumPage], "slice.libraryAlbumTracks": [noAccess]])
        let s = libraryTestScene(flag: BridgeSelectedFlag(true), wire: wire, spy: LibraryAppleScriptSpy())

        goToSubView(s, .albums)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("In Rainbows") })
        _ = s.handle(.enter)

        XCTAssertTrue(settleScene(s) {
            s.render(frame: frame, snapshot: idle).contains("\(companionName) has not been granted Apple Music access")
        }, "the pane never showed \(companionName)'s own sentence")
    }

    func testAnEmptyAlbumRefusesWithNoQueue() {
        let wire = BridgeLibraryReadsWire(["slice.libraryAlbums": [albumPage],
                                          "slice.libraryAlbumTracks": ["""
                                          {"ok":true,"op":"slice.libraryAlbumTracks","generation":3,"items":[]}
                                          """]])
        let status = StatusStore()
        let s = libraryTestScene(flag: BridgeSelectedFlag(true), wire: wire, spy: LibraryAppleScriptSpy(), status: status)

        goToSubView(s, .albums)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("In Rainbows") })
        _ = s.handle(.char("p"))

        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline { usleep(10_000) }
        XCTAssertTrue(wire.sent("slice.queue").isEmpty, "an empty album sent a queue")
    }

    // MARK: - Artist drill-in and play

    func testEnterOnABridgeArtistSendsLibraryArtistAlbumsAndTheSpyIsNeverAsked() {
        let artistPage = """
        {"ok":true,"op":"slice.libraryArtists","generation":3,"total":1,
         "items":[{"id":"ar1","title":"Radiohead","kind":"artist"}],"next_cursor":null}
        """
        let artistAlbums = """
        {"ok":true,"op":"slice.libraryArtistAlbums","generation":3,
         "items":[{"id":"al1","title":"In Rainbows","artist":"Radiohead","track_count":3,"kind":"album"}]}
        """
        let wire = BridgeLibraryReadsWire(["slice.libraryArtists": [artistPage], "slice.libraryArtistAlbums": [artistAlbums]])
        let spy = LibraryAppleScriptSpy()
        let s = libraryTestScene(flag: BridgeSelectedFlag(true), wire: wire, spy: spy)

        goToSubView(s, .artists)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("Radiohead") })
        _ = s.handle(.enter)

        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("In Rainbows") })
        XCTAssertEqual(wire.sent("slice.libraryArtistAlbums").first?["id"] as? String, "ar1")
        XCTAssertEqual(spy.count("onArtistAlbums"), 0)
    }

    /// Ruling 2026-10-27 15:04: an artist plays the albums listed under them, read
    /// album by album, never SpanDAC's own artist-songs list.
    func testPOnABridgeArtistReadsItsAlbumsThenQueuesTheirTracks() {
        let artistPage = """
        {"ok":true,"op":"slice.libraryArtists","generation":3,"total":1,
         "items":[{"id":"ar1","title":"Radiohead","kind":"artist"}],"next_cursor":null}
        """
        let albums = #"{"ok":true,"op":"slice.libraryArtistAlbums","generation":3,"library_instance":"inst-A","items":[{"id":"al1","title":"In Rainbows","artist":"Radiohead","track_count":4,"kind":"album"}],"stale":false,"refreshing":false}"#
        let wire = BridgeLibraryReadsWire(["slice.libraryArtists": [artistPage],
                                          "slice.libraryArtistAlbums": [albums, albums],
                                          "slice.libraryAlbumTracks": [trackReply(["t1", "t2"])],
                                          "slice.queue": [Self.queued]])
        let s = libraryTestScene(flag: BridgeSelectedFlag(true), wire: wire, spy: LibraryAppleScriptSpy())

        goToSubView(s, .artists)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("Radiohead") })
        _ = s.handle(.char("p"))

        XCTAssertTrue(settleQueued(wire))
        XCTAssertEqual(wire.sent("slice.queue").first?["library_ids"] as? [String], ["t1", "t2"])
        XCTAssertEqual(wire.sent("slice.libraryAlbumTracks").first?["id"] as? String, "al1")
        XCTAssertTrue(wire.sent("slice.libraryArtistSongs").isEmpty)
    }

    func testTooLargeReachesTheFooterVerbatimAndNoQueueIsSent() {
        let artistPage = """
        {"ok":true,"op":"slice.libraryArtists","generation":3,"total":1,
         "items":[{"id":"ar1","title":"Radiohead","kind":"artist"}],"next_cursor":null}
        """
        // An album of the artist's that SpanDAC will not list (over its listing bound).
        let tooLarge = """
        {"ok":false,"op":"slice.libraryAlbumTracks",
         "error":{"kind":"too_large","detail":"That has more than 1,000 songs, which is more than SpanDAC will list."}}
        """
        let albums = #"{"ok":true,"op":"slice.libraryArtistAlbums","generation":3,"library_instance":"inst-A","items":[{"id":"al1","title":"In Rainbows","artist":"Radiohead","track_count":4,"kind":"album"}],"stale":false,"refreshing":false}"#
        let wire = BridgeLibraryReadsWire(["slice.libraryArtists": [artistPage],
                                          "slice.libraryArtistAlbums": [albums, albums],
                                          "slice.libraryAlbumTracks": [tooLarge]])
        let status = StatusStore()
        let s = libraryTestScene(flag: BridgeSelectedFlag(true), wire: wire, spy: LibraryAppleScriptSpy(), status: status)

        goToSubView(s, .artists)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("Radiohead") })
        _ = s.handle(.char("p"))

        XCTAssertTrue(settleScene(s) { status.current()?.text != nil })
        XCTAssertEqual(status.current()?.text,
                       "That has more than 1,000 songs, which is more than \(companionName) will list.")
        XCTAssertTrue(wire.sent("slice.queue").isEmpty, "too_large still sent a queue")
    }

    // MARK: - A Bridge refusal reaches the footer in its own words
    // (moved here from BridgeCollectionCallSiteTests, C3 item 8)

    func testABridgeQueueRefusalReachesTheFooterInItsOwnWords() {
        let wire = BridgeLibraryReadsWire(["slice.libraryAlbums": [albumPage],
                                          "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3"])],
                                          "slice.queue": ["""
                                          {"ok":false,"op":"slice.queue","error":{"kind":"repeated_title",
                                           "detail":"another song titled 'T' is playing or queued"}}
                                          """]])
        let status = StatusStore()
        let s = libraryTestScene(flag: BridgeSelectedFlag(true), wire: wire, spy: LibraryAppleScriptSpy(), status: status)

        goToSubView(s, .albums)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("In Rainbows") })
        _ = s.handle(.char("p"))

        XCTAssertTrue(settleScene(s) { status.current()?.text != nil })
        let text = status.current()?.text ?? ""
        XCTAssertTrue(text.contains("another song titled 'T' is playing or queued"),
                      "SpanDAC's own reason was lost; got: \(text)")
        XCTAssertNotEqual(text, "Play failed.")
        XCTAssertEqual(status.current()?.isError, true)
    }

    // MARK: - Provenance at play time

    func testAListFlippedToMusicAppBeforeAnyTickRefusesWithMusicAppSelectedBridgeList() {
        let wire = BridgeLibraryReadsWire(["slice.libraryAlbums": [albumPage],
                                          "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3"])]])
        let spy = LibraryAppleScriptSpy()
        let flag = BridgeSelectedFlag(true)
        let status = StatusStore()
        let s = libraryTestScene(flag: flag, wire: wire, spy: spy, status: status)

        goToSubView(s, .albums)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("In Rainbows") })

        flag.selected = false   // output flips to Music.app, before any further tick
        _ = s.handle(.char("p"))   // dispatch reads `currentAlbumSource`/`makeProvider()` fresh at keypress

        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline { usleep(10_000) }
        XCTAssertTrue(wire.sent("slice.queue").isEmpty, "a play reached SpanDAC after the flip")
        XCTAssertEqual(spy.count("onAlbumTracks") + spy.count("onAlbums"), 0,
                      "a play ran AppleScript instead of refusing")
    }

    // MARK: - Provenance/epoch on the track and artist-albums inboxes
    // (Codex before-push review, 2026-09-23)

    /// An album-tracks fetch kicked while Bridge was selected, gated so it is
    /// still in flight when the output switches away and back, must be
    /// dropped when it finally lands — even though the SAME album id is
    /// reopened under the fresh output and a FRESH fetch for that same id
    /// has already landed by then. Before the epoch tag, `previewInFlight`
    /// (cleared by the provenance reset) let the reopen kick a second fetch
    /// while the abandoned first one was still out there; an id-only guard
    /// could not tell the two apart when they finally both landed.
    func testAStaleAlbumTracksResultIsDroppedAfterAnOutputSwitchEvenForTheSameAlbumId() {
        let staleTracks = trackReply(["stale1", "stale2", "stale3"])
        let freshTracks = trackReply(["fresh1", "fresh2", "fresh3"])
        let wire = BridgeLibraryReadsWire(["slice.libraryAlbums": [albumPage, albumPage],
                                          "slice.libraryAlbumTracks": [staleTracks, freshTracks]])
        wire.gate(op: "slice.libraryAlbumTracks", at: 0)
        let flag = BridgeSelectedFlag(true)
        let s = libraryTestScene(flag: flag, wire: wire, spy: LibraryAppleScriptSpy())

        goToSubView(s, .albums)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("In Rainbows") })
        _ = s.handle(.enter)   // drill in: kicks the FIRST (gated, soon-to-be-stale) fetch
        XCTAssertTrue(settleScene(s) { wire.reached(op: "slice.libraryAlbumTracks", at: 0) },
                      "the first (soon-to-be-stale) tracks request never went out")

        flag.selected = false                                  // output switches away, mid-fetch
        _ = s.tick(snapshot: idle)                             // applyProvenance runs the reset synchronously
        flag.selected = true                                   // ...and back to Bridge
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("In Rainbows") },
                      "Albums never reloaded from SpanDAC after the flip back")
        _ = s.handle(.enter)   // reopen the SAME album: kicks the SECOND, fresh, unblocked fetch
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("Tfresh1") },
                      "the fresh tracks never landed")

        wire.release(op: "slice.libraryAlbumTracks", at: 0)    // now let the STALE fetch land
        // Wait for the stale fetch's thread to END (its post has reached the
        // inbox by then), THEN drain it — `render` alone never calls `tick`, so
        // without this the drain (where the epoch guard lives) never runs and
        // the test would pass vacuously regardless of the fix. Proven
        // red-then-green against this exact test.
        XCTAssertTrue(settleScene(s) { wire.threadEnded(op: "slice.libraryAlbumTracks", at: 0) },
                      "the stale fetch never ended")
        for _ in 0..<10 { _ = s.tick(snapshot: idle) }
        let out = s.render(frame: frame, snapshot: idle)
        XCTAssertFalse(out.contains("Tstale1"), "a stale SpanDAC tracks result landed after an output switch: \(out)")
        XCTAssertTrue(out.contains("Tfresh1"), "the fresh result was overwritten by the stale one")
    }

    /// Same property, for the artist-albums drill-in: a fetch kicked for
    /// artist X, gated so it outlives an output switch away and back, is
    /// dropped when it lands even though artist X is reopened (a fresh drill
    /// re-fetches every time) and its own fresh result has already landed.
    func testAStaleArtistAlbumsResultIsDroppedAfterAnOutputSwitchEvenForTheSameArtistId() {
        let artistPage = """
        {"ok":true,"op":"slice.libraryArtists","generation":3,"total":1,
         "items":[{"id":"ar1","title":"Radiohead","kind":"artist"}],"next_cursor":null}
        """
        let staleAlbums = """
        {"ok":true,"op":"slice.libraryArtistAlbums","generation":3,
         "items":[{"id":"al-stale","title":"Stale Album","artist":"Radiohead","track_count":3,"kind":"album"}]}
        """
        let freshAlbums = """
        {"ok":true,"op":"slice.libraryArtistAlbums","generation":3,
         "items":[{"id":"al-fresh","title":"Fresh Album","artist":"Radiohead","track_count":3,"kind":"album"}]}
        """
        let wire = BridgeLibraryReadsWire(["slice.libraryArtists": [artistPage, artistPage],
                                          "slice.libraryArtistAlbums": [staleAlbums, freshAlbums]])
        wire.gate(op: "slice.libraryArtistAlbums", at: 0)
        let flag = BridgeSelectedFlag(true)
        let s = libraryTestScene(flag: flag, wire: wire, spy: LibraryAppleScriptSpy())

        goToSubView(s, .artists)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("Radiohead") })
        _ = s.handle(.enter)   // drill in: kicks the FIRST (gated, soon-to-be-stale) fetch
        XCTAssertTrue(settleScene(s) { wire.reached(op: "slice.libraryArtistAlbums", at: 0) },
                      "the first artist-albums request never went out")

        flag.selected = false                                  // output switches away, mid-fetch
        _ = s.tick(snapshot: idle)                             // applyProvenance runs the reset synchronously
        flag.selected = true                                   // ...and back to Bridge
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("Radiohead") },
                      "Artists never reloaded from SpanDAC after the flip back")
        _ = s.handle(.enter)   // reopen the SAME artist: kicks the SECOND, fresh, unblocked fetch
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("Fresh Album") },
                      "the fresh artist-albums result never landed")

        wire.release(op: "slice.libraryArtistAlbums", at: 0)   // now let the STALE fetch land
        // Wait for the stale fetch's thread to END (its post has reached the
        // inbox by then), THEN drain it — `render` alone never calls `tick`, so
        // without this the drain (where the epoch guard lives) never runs and
        // the test would pass vacuously regardless of the fix. Proven
        // red-then-green against this exact test.
        XCTAssertTrue(settleScene(s) { wire.threadEnded(op: "slice.libraryArtistAlbums", at: 0) },
                      "the stale fetch never ended")
        for _ in 0..<10 { _ = s.tick(snapshot: idle) }
        let out = s.render(frame: frame, snapshot: idle)
        XCTAssertFalse(out.contains("Stale Album"),
                      "a stale artist-albums result landed after an output switch: \(out)")
        XCTAssertTrue(out.contains("Fresh Album"), "the fresh result was overwritten by the stale one")
    }

    // MARK: - Music.app mode: unaffected

    func testMusicAppModeAlbumPlayReachesTheInjectedResolversAndNeverTheWire() {
        let wire = BridgeLibraryReadsWire()
        let spy = LibraryAppleScriptSpy()
        spy.albums = [LibraryAlbum(id: "al1", name: "In Rainbows", artist: "Radiohead", trackCount: 3)]
        let s = libraryTestScene(flag: BridgeSelectedFlag(false), wire: wire, spy: spy)

        goToSubView(s, .albums)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("In Rainbows") })
        _ = s.handle(.char("p"))

        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline { usleep(10_000) }
        XCTAssertEqual(wire.requestCount, 0, "Music.app mode reached SpanDAC's wire")
    }
}
