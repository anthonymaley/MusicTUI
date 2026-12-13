// tools/music/Tests/MusicTests/SpanDACWholePlaySceneTests.swift
import XCTest
@testable import music

/// Album, artist and playlist plays when SpanDAC lists `play.library`: the
/// scene sends ONE `slice.playLibrary` naming the container and the start row,
/// with no page walk and no id list, and keeps the rows it showed with the
/// reply's queue token. Without the capability, today's id-list path is
/// unchanged (the older tests in `BridgeLibraryPlaySceneTests` and
/// `BridgePlaylistsPlaySceneTests` pin it).
///
/// Fakes only. Every SpanDAC answer is canned through the real
/// `SourceAppControl`; the AppleScript backend is `/usr/bin/true`.
final class SpanDACWholePlaySceneTests: XCTestCase {

    private let frame = shellLayout(width: 140, height: 30)
    private let twoZone = shellLayout(width: 120, height: 30)   // no automatic playlist preview read
    private let threeZone = shellLayout(width: 160, height: 30) // draws the tracks pane
    private let idle = NowPlayingSnapshot(outcome: .stopped, history: [], surrounding: [])

    // MARK: - canned replies

    private static let capable = #"{"ok":true,"op":"slice.status","status":{"playback":"idle","contract":3,"authorization":"authorized","capabilities":["slice.shuffle","play.library"]}}"#
    private static let incapable = #"{"ok":true,"op":"slice.status","status":{"playback":"idle","contract":3,"authorization":"authorized","capabilities":["slice.shuffle"]}}"#

    /// `notInLibrary`: sent only when more than 0, as SpanDAC sends it (2026-11-07).
    private static func playReply(queued: Int, requested: Int? = nil, unavailable: Int = 0, videos: Int = 0,
                                  notInLibrary: Int = 0, token: String = "qa-1") -> String {
        let missing = notInLibrary > 0 ? #","skipped_not_in_library":\#(notInLibrary)"# : ""
        return #"""
        {"ok":true,"op":"slice.playLibrary","status":{"playback":"playing","title":"T","artist":"A","contract":3,"authorization":"authorized","queue":{"phase":"complete","requested":\#(requested ?? queued),"present":\#(queued),"index":0},"queue_token":"\#(token)"},"queued":\#(queued),"skipped_unavailable":\#(unavailable),"skipped_videos":\#(videos)\#(missing),"queue_token":"\#(token)"}
        """#
    }

    /// `slice.listRev`'s answer: the list's revision and count, no rows.
    private static func revReply(_ kind: String, _ rev: String, count: Int = 3) -> String {
        #"{"ok":true,"op":"slice.listRev","kind":"\#(kind)","list_rev":"\#(rev)","count":\#(count)}"#
    }
    /// A listing read over SpanDAC's 1,000-song bound.
    private static let tooLarge = #"{"ok":false,"op":"slice.libraryAlbumTracks","error":{"kind":"too_large","detail":"That has more than 1,000 songs, which is more than SpanDAC will list."}}"#
    private static let unknownOp = #"{"ok":false,"op":"slice.listRev","error":{"kind":"unknown_op","detail":"unknown op"}}"#

    private static func refusal(_ kind: String, _ detail: String) -> String {
        #"{"ok":false,"op":"slice.playLibrary","error":{"kind":"\#(kind)","detail":"\#(detail)"}}"#
    }

    private let albumPage = """
    {"ok":true,"op":"slice.libraryAlbums","generation":3,"total":1,
     "items":[{"id":"al1","title":"In Rainbows","artist":"Radiohead","track_count":3,"kind":"album"}],
     "next_cursor":null}
    """
    private let artistPage = """
    {"ok":true,"op":"slice.libraryArtists","generation":3,"total":1,
     "items":[{"id":"ar1","title":"Radiohead","kind":"artist"}],"next_cursor":null}
    """
    private func trackReply(_ ids: [String], listRev: String? = "rev-al1") -> String {
        let items = ids.map { "{\"id\":\"\($0)\",\"title\":\"T\($0)\",\"artist\":\"Radiohead\",\"album\":\"In Rainbows\",\"kind\":\"song\",\"alias\":\"-\($0.dropFirst())\"}" }
            .joined(separator: ",")
        let rev = listRev.map { ",\"list_rev\":\"\($0)\"" } ?? ""
        return "{\"ok\":true,\"op\":\"slice.libraryAlbumTracks\",\"generation\":3,\"items\":[\(items)]\(rev)}"
    }
    private let onePlaylistPage = """
    {"ok":true,"op":"slice.libraryPlaylists","generation":3,"total":1,
     "items":[{"id":"pl1","title":"Chill","kind":"playlist"}],"next_cursor":null}
    """
    private func playlistTracks(_ ids: [String], skippedVideos: Int = 0, listRev: String? = "rev-pl1") -> String {
        let rev = listRev.map { ",\"list_rev\":\"\($0)\"" } ?? ""
        let rows = ids.map { "{\"id\":\"\($0)\",\"title\":\"P\($0)\",\"artist\":\"Art\",\"kind\":\"song\"}" }.joined(separator: ",")
        return """
        {"ok":true,"op":"slice.libraryPlaylistTracks","generation":3,"total":\(ids.count),
         "items":[\(rows)],"next_cursor":null,"skipped_videos":\(skippedVideos)\(rev)}
        """
    }

    // MARK: - harness

    /// A canned SpanDAC whose `slice.status` keeps answering with its last scripted
    /// reply: a play reads the capabilities before it sends anything.
    private func stickyWire(_ replies: [String: [String]] = [:]) -> BridgeLibraryReadsWire {
        let wire = BridgeLibraryReadsWire(replies)
        wire.stickyStatus = true
        return wire
    }

    private func routing(_ wire: BridgeLibraryReadsWire) -> RoutingCoordinator {
        let store = PlaybackModeStore(path: NSTemporaryDirectory() + "mode-\(UUID().uuidString).json")
        store.set(.source)
        return RoutingCoordinator(store: store, surface: .tui,
                                  makeSource: { SourceAppClient(path: "/nonexistent", transport: wire.transport) })
    }

    private func settlePlayed(_ wire: BridgeLibraryReadsWire, seconds: Double = 3.0) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if !wire.sent("slice.playLibrary").isEmpty { return true }
            usleep(5_000)
        }
        return !wire.sent("slice.playLibrary").isEmpty
    }

    /// Whether `op` was requested before the first `slice.playLibrary`: a whole play
    /// is sent without reading the container's rows. A read AFTER the play is the
    /// background one that fills Up Next.
    private func readsBeforePlay(_ wire: BridgeLibraryReadsWire, _ op: String) -> Bool {
        let ops = wire.opsInOrder()
        guard let play = ops.firstIndex(of: "slice.playLibrary") else { return ops.contains(op) }
        return ops[..<play].contains(op)
    }

    /// Waits until `op` has been requested at least `count` times.
    private func settleRequested(_ wire: BridgeLibraryReadsWire, _ op: String, count: Int = 1,
                                 seconds: Double = 3.0) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if wire.sent(op).count >= count { return true }
            usleep(5_000)
        }
        return wire.sent(op).count >= count
    }

    /// A `slice.status` for the Now tab: SpanDAC's `row` and `next_rows` against its queue token.
    private func nowStatus(title: String, row: Int, next: [Int], token: String) throws -> SourceStatus {
        let r = #"{"ok":true,"op":"slice.status","status":{"playback":"playing","contract":3,"authorization":"authorized","title":"\#(title)","artist":"A","row":\#(row),"next_rows":\#(next),"queue_token":"\#(token)","queue":{"phase":"complete","requested":3,"present":3,"index":0}}}"#
        return try SourceAppControl(path: "/nonexistent", transport: { _, _ in r }).status()
    }

    /// Lets a play that was NOT supposed to send a queue run to the end.
    private func pause(_ seconds: Double = 0.4) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { usleep(10_000) }
    }

    private func albumScene(_ wire: BridgeLibraryReadsWire, status: StatusStore = StatusStore(),
                            routing: RoutingCoordinator? = nil,
                            sleep: @escaping (TimeInterval) -> Void = { _ in }) -> LibraryScene {
        let s = libraryTestScene(flag: BridgeSelectedFlag(true), wire: wire, spy: LibraryAppleScriptSpy(),
                                 status: status, warmUpSleep: sleep, routing: routing)
        goToSubView(s, .albums)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("In Rainbows") })
        return s
    }

    // MARK: - albums

    func testPOnAnAlbumSendsOnePlayLibraryWithTheListRevOfItsReadAndNoIdList() {
        let wire = stickyWire(["slice.libraryAlbums": [albumPage],
                                           "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3"]), trackReply(["t1", "t2", "t3"])],
                                           "slice.listRev": [Self.revReply("album", "rev-al1"), Self.revReply("album", "rev-al1")],
                                           "slice.status": [Self.capable],
                                           "slice.playLibrary": [Self.playReply(queued: 3)]])
        let s = albumScene(wire, status: StatusStore())
        _ = s.handle(.char("p"))
        XCTAssertTrue(settlePlayed(wire), "the album never reached SpanDAC as a container play")
        let req = (wire.sent("slice.playLibrary").first ?? [:])
        XCTAssertEqual(req["kind"] as? String, "album")
        XCTAssertEqual(req["id"] as? String, "al1")
        XCTAssertNil(req["start_index"])
        XCTAssertNil(req["start_id"])
        XCTAssertEqual(req["list_rev"] as? String, "rev-al1", "SpanDAC refuses a container play with no list_rev")
        XCTAssertEqual(SourceAppControl.bool(req["shuffle"]), false)
        pause()
        XCTAssertTrue(wire.sent("slice.queue").isEmpty, "an id list was sent as well")
        XCTAssertNil(req["library_ids"])
    }

    func testEnterOnAnAlbumTrackSendsTheStartRowByIndexAndIdAndKeepsTheWholeAlbumsRows() {
        let wire = stickyWire(["slice.libraryAlbums": [albumPage],
                                           "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3"])],
                                           "slice.status": [Self.capable],
                                           "slice.playLibrary": [Self.playReply(queued: 3, token: "qalbum-4")]])
        let r = routing(wire)
        let s = albumScene(wire, routing: r)
        _ = s.handle(.enter)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("Tt2") })
        _ = s.handle(.down)       // the second track
        _ = s.handle(.enter)
        XCTAssertTrue(settlePlayed(wire))
        let req = (wire.sent("slice.playLibrary").first ?? [:])
        XCTAssertEqual(req["kind"] as? String, "album")
        XCTAssertEqual(req["id"] as? String, "al1")
        XCTAssertEqual(req["start_index"] as? Int, 1)
        XCTAssertEqual(req["start_id"] as? String, "t2")
        XCTAssertEqual(req["list_rev"] as? String, "rev-al1", "the list_rev of the read the rows on screen came from")
        XCTAssertEqual(SourceAppControl.bool(req["shuffle"]), false)
        pause()
        XCTAssertTrue(wire.sent("slice.queue").isEmpty)

        // The rows kept are the WHOLE album in the order SpanDAC lists it: its
        // status `row` / `next_rows` index the container, not the song played.
        XCTAssertTrue(settleScene(s) { r.spanDACPlay() != nil })
        XCTAssertEqual(r.spanDACPlay()?.rows.map(\.id), ["t1", "t2", "t3"])
        XCTAssertEqual(r.spanDACPlay()?.token, "qalbum-4")
    }

    func testSOnAnAlbumSendsShuffleAndNoStart() {
        let wire = stickyWire(["slice.libraryAlbums": [albumPage],
                                           "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3"]), trackReply(["t1", "t2", "t3"])],
                                           "slice.listRev": [Self.revReply("album", "rev-al1"), Self.revReply("album", "rev-al1")],
                                           "slice.status": [Self.capable],
                                           "slice.playLibrary": [Self.playReply(queued: 3)]])
        let s = albumScene(wire)
        _ = s.handle(.char("s"))
        XCTAssertTrue(settlePlayed(wire))
        let req = (wire.sent("slice.playLibrary").first ?? [:])
        XCTAssertEqual(SourceAppControl.bool(req["shuffle"]), true)
        XCTAssertNil(req["start_index"])
        XCTAssertNil(req["start_id"])
    }

    func testTheFooterSaysQueuedAndNamesAShortQueue() {
        let wire = stickyWire(["slice.libraryAlbums": [albumPage],
                                           "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3"]), trackReply(["t1", "t2", "t3"])],
                                           "slice.listRev": [Self.revReply("album", "rev-al1"), Self.revReply("album", "rev-al1")],
                                           "slice.status": [Self.capable],
                                           "slice.playLibrary": [Self.playReply(queued: 790, requested: 796, unavailable: 4)]])
        let status = StatusStore()
        let s = albumScene(wire, status: status)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleScene(s) { status.current()?.text.hasPrefix("Playing") == true },
                      "got: \(String(describing: status.current()?.text))")
        XCTAssertEqual(status.current()?.text,
                       "Playing 'In Rainbows' on \(companionShortName) \u{2014} 790 of 796 queued. 4 songs aren't available to \(companionShortName).")
        XCTAssertEqual(status.current(now: Date().addingTimeInterval(3600))?.staysUntilStateChange, true,
                       "a short queue stays on screen until something changes")
    }

    func testTheFooterOfAFullQueueJustSaysHowManyAreQueued() {
        let wire = stickyWire(["slice.libraryAlbums": [albumPage],
                                           "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3"]), trackReply(["t1", "t2", "t3"])],
                                           "slice.listRev": [Self.revReply("album", "rev-al1"), Self.revReply("album", "rev-al1")],
                                           "slice.status": [Self.capable],
                                           "slice.playLibrary": [Self.playReply(queued: 3)]])
        let status = StatusStore()
        let s = albumScene(wire, status: status)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleScene(s) { status.current()?.text.hasPrefix("Playing") == true })
        XCTAssertEqual(status.current()?.text, "Playing 'In Rainbows' on \(companionShortName) \u{2014} 3 queued.")
        XCTAssertEqual(status.current()?.staysUntilStateChange, false)
    }

    func testARefusalReachesTheFooterInSpanDACsWordsAndKeepsNoRows() {
        let wire = stickyWire([
            "slice.libraryAlbums": [albumPage], "slice.status": [Self.capable],
            "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3"]), trackReply(["t1", "t2", "t3"])],
            "slice.listRev": [Self.revReply("album", "rev-al1"), Self.revReply("album", "rev-al1")],
            "slice.playLibrary": [Self.refusal("library_changed",
                "That list has changed since you saw it; open it again to see the new list.")]])
        let status = StatusStore()
        let r = routing(wire)
        let s = albumScene(wire, status: status, routing: r)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleScene(s) { status.current()?.isError == true })
        XCTAssertEqual(status.current()?.text, "That list has changed since you saw it; open it again to see the new list.")
        XCTAssertNil(r.spanDACPlay(), "a refused play recorded rows")
    }

    func testAWarmingPlayWaitsOnItsHintAndIsSentAgain() {
        let wire = stickyWire([
            "slice.libraryAlbums": [albumPage], "slice.status": [Self.capable],
            "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3"]), trackReply(["t1", "t2", "t3"])],
            "slice.listRev": [Self.revReply("album", "rev-al1"), Self.revReply("album", "rev-al1")],
            "slice.playLibrary": [Self.refusal("warming", "SpanDAC is still preparing your library."),
                                  Self.playReply(queued: 3)]])
        let status = StatusStore()
        let s = albumScene(wire, status: status)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleScene(s) { wire.sent("slice.playLibrary").count == 2 }, "warming was not retried")
        XCTAssertTrue(settleScene(s) { status.current()?.text == "Playing 'In Rainbows' on \(companionShortName) \u{2014} 3 queued." },
                      "got: \(String(describing: status.current()?.text))")
    }

    /// Codex 116, finding 2: an album over the listing read's 1,000-song bound has
    /// no rows to read, but a whole play of it needs only its revision.
    func testAnAlbumWhoseListingReadRefusesTooLargeStillPlaysWholeByItsRevision() {
        let wire = stickyWire(["slice.libraryAlbums": [albumPage],
                               "slice.libraryAlbumTracks": [Self.tooLarge, Self.tooLarge],
                               "slice.listRev": [Self.revReply("album", "rev-big", count: 1001)],
                               "slice.status": [Self.capable],
                               "slice.playLibrary": [Self.playReply(queued: 1001)]])
        let s = albumScene(wire)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settlePlayed(wire), "an over-bound album never reached slice.playLibrary")
        let req = (wire.sent("slice.playLibrary").first ?? [:])
        XCTAssertEqual(req["kind"] as? String, "album")
        XCTAssertEqual(req["id"] as? String, "al1")
        XCTAssertEqual(req["list_rev"] as? String, "rev-big", "the revision came from slice.listRev")
        let revReads = wire.sent("slice.listRev")
        XCTAssertEqual(revReads.first?["kind"] as? String, "album")
        XCTAssertEqual(revReads.first?["id"] as? String, "al1")
        pause()
        XCTAssertTrue(wire.sent("slice.queue").isEmpty)
    }

    /// The album's track list is not read just to play it: with nothing cached the
    /// revision read stands in. (The preview may have cached the rows; then their
    /// own `list_rev` is used and no revision read is sent.)
    func testAFromRowAlbumPlayKeepsTheRevThatCameWithTheRowsOnScreen() {
        let wire = stickyWire(["slice.libraryAlbums": [albumPage],
                               "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3"], listRev: "rev-shown")],
                               "slice.listRev": [Self.revReply("album", "rev-other")],
                               "slice.status": [Self.capable],
                               "slice.playLibrary": [Self.playReply(queued: 3)]])
        let s = albumScene(wire)
        _ = s.handle(.enter)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("Tt2") })
        _ = s.handle(.down)
        _ = s.handle(.enter)
        XCTAssertTrue(settlePlayed(wire))
        let req = (wire.sent("slice.playLibrary").first ?? [:])
        XCTAssertEqual(req["list_rev"] as? String, "rev-shown")
        XCTAssertEqual(req["start_id"] as? String, "t2")
        XCTAssertTrue(wire.sent("slice.listRev").isEmpty, "a from-row play must not replace the shown list's rev")
    }

    /// A whole play whose reply lacks the token play.library promises keeps no rows.
    func testAWholePlayReplyWithoutItsTokenIsRefusedAndKeepsNoRows() {
        let noToken = #"{"ok":true,"op":"slice.playLibrary","status":{"playback":"playing","title":"T","artist":"A","contract":3,"authorization":"authorized"},"queued":3,"skipped_unavailable":0,"skipped_videos":0}"#
        let wire = stickyWire(["slice.libraryAlbums": [albumPage],
                               "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3"]), trackReply(["t1", "t2", "t3"])],
                               "slice.listRev": [Self.revReply("album", "rev-al1"), Self.revReply("album", "rev-al1")],
                               "slice.status": [Self.capable], "slice.playLibrary": [noToken]])
        let status = StatusStore()
        let r = routing(wire)
        let s = albumScene(wire, status: status, routing: r)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleScene(s) { status.current()?.isError == true })
        XCTAssertNil(r.spanDACPlay(), "rows were kept against a reply with no token")
    }

    func testAnOlderSpanDACKeepsTodaysIdListPath() {
        let queued = #"{"ok":true,"op":"slice.queue","status":{"playback":"playing","title":"T","artist":"A","contract":3,"authorization":"authorized","queue":{"phase":"complete","requested":3,"present":3,"index":0}}}"#
        let wire = stickyWire(["slice.libraryAlbums": [albumPage],
                                           "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3"])],
                                           "slice.status": [Self.incapable], "slice.queue": [queued]])
        let s = albumScene(wire)
        _ = s.handle(.char("p"))
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline && wire.sent("slice.queue").isEmpty { usleep(5_000) }
        XCTAssertEqual(wire.sent("slice.queue").first?["library_ids"] as? [String], ["t1", "t2", "t3"])
        XCTAssertTrue(wire.sent("slice.playLibrary").isEmpty, "a SpanDAC without play.library was sent playLibrary")
    }

    func testAlbumRowsReadWithoutAListRevKeepTheIdListEvenFromACapableSpanDAC() {
        let queued = #"{"ok":true,"op":"slice.queue","status":{"playback":"playing","title":"T","artist":"A","contract":3,"authorization":"authorized","queue":{"phase":"complete","requested":2,"present":2,"index":0}}}"#
        let wire = stickyWire(["slice.libraryAlbums": [albumPage],
                                           "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3"], listRev: nil)],
                                           "slice.status": [Self.capable], "slice.queue": [queued]])
        let s = albumScene(wire)
        _ = s.handle(.enter)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("Tt2") })
        _ = s.handle(.down)
        _ = s.handle(.enter)
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline && wire.sent("slice.queue").isEmpty { usleep(5_000) }
        XCTAssertEqual(wire.sent("slice.queue").first?["library_ids"] as? [String], ["t2", "t3"])
        XCTAssertTrue(wire.sent("slice.playLibrary").isEmpty,
                      "rows with no list_rev cannot be proven, so no container play was sent")
    }

    /// A network SpanDAC (an iPhone or iPad) does not advertise `play.library`: a
    /// ready network row keeps the id-list path, even though the Mac SpanDAC the
    /// album was read from does advertise it.
    func testANetworkRowWithoutThePlayLibraryCapabilityUsesTheIdListPath() {
        // The Mac's SpanDAC advertises play.library and could answer a revision read,
        // but the OUTPUT is a network SpanDAC, which cannot take the play whole: no
        // revision read is wasted on it.
        let macWire = stickyWire(["slice.libraryAlbums": [albumPage],
                                  "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3"]), trackReply(["t1", "t2", "t3"])],
                                  "slice.listRev": [Self.revReply("album", "rev-al1")],
                                  "slice.status": [Self.capable]])
        let queued = #"{"ok":true,"op":"slice.queue","status":{"playback":"playing","title":"T","artist":"A","contract":3,"authorization":"authorized","queue":{"phase":"complete","requested":3,"present":3,"index":0}}}"#
        let networkWire = stickyWire(["slice.status": [Self.incapable], "slice.queue": [queued]])
        let id = "0E6A3F6C-4B51-4D1B-9E1E-5C2A8D3B7F10"
        let store = PlaybackModeStore(path: NSTemporaryDirectory() + "mode-\(UUID().uuidString).json")
        store.set(.networkSource(id))
        let r = RoutingCoordinator(store: store, surface: .tui, makeSourceFor: { mode in
            SourceAppClient(path: "/nonexistent",
                            transport: (mode.networkSourceID != nil ? networkWire : macWire).transport)
        })
        let s = libraryTestScene(flag: BridgeSelectedFlag(true), wire: macWire, spy: LibraryAppleScriptSpy(),
                                 routing: r)
        goToSubView(s, .albums)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("In Rainbows") })
        _ = s.handle(.char("p"))
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline && networkWire.sent("slice.queue").isEmpty { usleep(5_000) }
        XCTAssertEqual(networkWire.sent("slice.queue").first?["library_ids"] as? [String], ["t1", "t2", "t3"])
        XCTAssertTrue(networkWire.sent("slice.playLibrary").isEmpty)
        XCTAssertTrue(macWire.sent("slice.playLibrary").isEmpty)
        XCTAssertTrue(macWire.sent("slice.queue").isEmpty, "the play went to the Mac instead of the network row")
        XCTAssertTrue(macWire.sent("slice.listRev").isEmpty, "a network output was sent through a revision read it cannot use")
        XCTAssertTrue(networkWire.sent("slice.listRev").isEmpty)
    }

    // MARK: - artists

    // Ruling 2026-10-27 15:04: an artist plays exactly the albums listed under them.
    // On SpanDAC that is the artist's albums, scoped to the tier on screen, each
    // album's tracks in listed order, sent as one id list: never SpanDAC's own
    // artist play (Apple's artist-songs relationship).

    /// An artist's albums. A play reads them twice, before and after the tracks,
    /// so a test scripts the reply twice unless it means the second to differ.
    private func artistAlbums(_ albums: [(id: String, tracks: Int)], generation: Int = 3,
                              instance: String? = "inst-A") -> String {
        let items = albums.map { #"{"id":"\#($0.id)","title":"Album \#($0.id)","artist":"Radiohead","track_count":\#($0.tracks),"kind":"album"}"# }
            .joined(separator: ",")
        let inst = instance.map { #""library_instance":"\#($0)","# } ?? ""
        return #"{"ok":true,"op":"slice.libraryArtistAlbums","generation":\#(generation),\#(inst)"items":[\#(items)],"stale":false,"refreshing":false}"#
    }
    private func twice(_ reply: String) -> [String] { [reply, reply] }
    private func albumTracks(_ ids: [String], generation: Int = 3) -> String {
        trackReply(ids, listRev: nil).replacingOccurrences(of: "\"generation\":3", with: "\"generation\":\(generation)")
    }
    private static let queued = #"{"ok":true,"op":"slice.queue","status":{"playback":"playing","title":"T","artist":"A","contract":3,"authorization":"authorized","queue":{"phase":"complete","requested":3,"present":3,"index":0},"queue_token":"qq-1"},"skipped_unavailable":0,"queue_token":"qq-1"}"#

    private func settleQueued(_ wire: BridgeLibraryReadsWire, seconds: Double = 3.0) -> Bool {
        settleRequested(wire, "slice.queue", seconds: seconds)
    }

    private func artistScene(_ wire: BridgeLibraryReadsWire, status: StatusStore = StatusStore(),
                             routing r: RoutingCoordinator? = nil) -> LibraryScene {
        let s = libraryTestScene(flag: BridgeSelectedFlag(true), wire: wire, spy: LibraryAppleScriptSpy(),
                                 status: status, routing: r)
        goToSubView(s, .artists)
        XCTAssertTrue(settleScene(s) { s.render(frame: frame, snapshot: idle).contains("Radiohead") })
        return s
    }

    func testPOnAnArtistQueuesTheListedAlbumsInOrderNotTheArtistsSongs() {
        let wire = stickyWire(["slice.libraryArtists": [artistPage], "slice.status": [Self.capable],
                               "slice.libraryArtistAlbums": twice(artistAlbums([("al2", 2), ("al1", 1)])),
                               "slice.libraryAlbumTracks": [albumTracks(["t3", "t4"]), albumTracks(["t1"])],
                               "slice.queue": [Self.queued]])
        let status = StatusStore()
        let r = routing(wire)
        let s = artistScene(wire, status: status, routing: r)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleQueued(wire), "the artist's listed albums never reached slice.queue")
        XCTAssertEqual(wire.sent("slice.queue").first?["library_ids"] as? [String], ["t3", "t4", "t1"],
                       "the albums' tracks, in the order the albums are listed")
        XCTAssertEqual(wire.sent("slice.libraryAlbumTracks").compactMap { $0["id"] as? String }, ["al2", "al1"])
        XCTAssertEqual(wire.sent("slice.libraryArtistAlbums").first?["id"] as? String, "ar1")
        XCTAssertTrue(wire.sent("slice.libraryArtistSongs").isEmpty, "the artist's own song list was read")
        XCTAssertTrue(wire.sent("slice.playLibrary").isEmpty, "SpanDAC's own artist play was used")
        XCTAssertTrue(wire.sent("slice.listRev").isEmpty)
        XCTAssertTrue(settleScene(s) { status.current()?.text == "Playing 'Radiohead' on \(companionShortName) \u{2014} 3 tracks." },
                      "got: \(String(describing: status.current()?.text))")
        XCTAssertEqual(r.spanDACPlay()?.rows.map(\.id), ["t3", "t4", "t1"], "Up Next indexes the queue that was sent")
        XCTAssertEqual(r.spanDACPlay()?.token, "qq-1")
    }

    func testPOnAnArtistInATierPlaysOnlyThatTiersAlbums() {
        // albumPage puts Radiohead's al1 (3 tracks) in the 12"/EP tier; the artist
        // also has a 10-track album, which that tier does not list.
        let wire = stickyWire(["slice.libraryArtists": [artistPage], "slice.status": [Self.capable],
                               "slice.libraryAlbums": [albumPage],
                               "slice.libraryArtistAlbums": twice(artistAlbums([("al9", 10), ("al1", 3)])),
                               "slice.libraryAlbumTracks": [albumTracks(["t1", "t2", "t3"])],
                               "slice.queue": [Self.queued]])
        let s = artistScene(wire)
        _ = s.handle(.char("a"))
        XCTAssertTrue(settleScene(s) {
            wire.threadEnded(op: "slice.libraryAlbums", at: 0) && s.render(frame: frame, snapshot: idle).contains("Radiohead")
        }, "the 12\"/EP tier never showed Radiohead")
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleQueued(wire))
        XCTAssertEqual(wire.sent("slice.queue").first?["library_ids"] as? [String], ["t1", "t2", "t3"])
        XCTAssertEqual(wire.sent("slice.libraryAlbumTracks").compactMap { $0["id"] as? String }, ["al1"],
                       "an album outside the tier on screen was read to play")
    }

    func testAnAlbumThatFailsToReadRefusesTheWholeArtist() {
        let failed = #"{"ok":false,"op":"slice.libraryAlbumTracks","error":{"kind":"not_in_library","detail":"That album is no longer in your library."}}"#
        let wire = stickyWire(["slice.libraryArtists": [artistPage], "slice.status": [Self.capable],
                               "slice.libraryArtistAlbums": twice(artistAlbums([("al1", 1), ("al2", 1)])),
                               "slice.libraryAlbumTracks": [albumTracks(["t1"]), failed],
                               "slice.queue": [Self.queued]])
        let status = StatusStore()
        let s = artistScene(wire, status: status)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleRequested(wire, "slice.libraryAlbumTracks", count: 2))
        XCTAssertTrue(settleScene(s) { status.current()?.text.contains("no longer in your library") == true },
                      "got: \(String(describing: status.current()?.text))")
        pause()
        XCTAssertTrue(wire.sent("slice.queue").isEmpty, "part of the artist played")
        XCTAssertTrue(wire.sent("slice.playLibrary").isEmpty)
    }

    func testAnAlbumFromAnotherSnapshotRefusesTheWholeArtist() {
        let wire = stickyWire(["slice.libraryArtists": [artistPage], "slice.status": [Self.capable],
                               "slice.libraryArtistAlbums": twice(artistAlbums([("al1", 1), ("al2", 1)])),
                               "slice.libraryAlbumTracks": [albumTracks(["t1"]), albumTracks(["t2"], generation: 4)],
                               "slice.queue": [Self.queued]])
        let status = StatusStore()
        let s = artistScene(wire, status: status)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleScene(s) { status.current()?.text.contains("library changed while 'Radiohead'") == true },
                      "got: \(String(describing: status.current()?.text))")
        pause()
        XCTAssertTrue(wire.sent("slice.queue").isEmpty, "a list read across two snapshots played")
    }

    func testSOnAnArtistShufflesExactlyTheListedAlbums() {
        let wire = stickyWire(["slice.libraryArtists": [artistPage], "slice.status": [Self.capable],
                               "slice.libraryArtistAlbums": twice(artistAlbums([("al1", 2), ("al2", 1)])),
                               "slice.libraryAlbumTracks": [albumTracks(["t1", "t2"]), albumTracks(["t3"])],
                               "slice.queue": [Self.queued]])
        let s = artistScene(wire)
        _ = s.handle(.char("s"))
        XCTAssertTrue(settleQueued(wire))
        XCTAssertEqual(Set(wire.sent("slice.queue").first?["library_ids"] as? [String] ?? []), ["t1", "t2", "t3"])
        XCTAssertTrue(wire.sent("slice.playLibrary").isEmpty)
        XCTAssertTrue(wire.sent("slice.libraryArtistSongs").isEmpty)
    }

    func testAnOlderSpanDACIsAskedToUpdateAndNothingIsRead() {
        // Before 0.3.7 the artist's albums carried no instance and a different
        // generation from the album tracks, so the reads cannot be compared.
        let wire = stickyWire(["slice.libraryArtists": [artistPage], "slice.status": [Self.capable],
                               "slice.libraryArtistAlbums": [artistAlbums([("al1", 1)], generation: 8, instance: nil)],
                               "slice.libraryAlbumTracks": [albumTracks(["t1"], generation: 7)],
                               "slice.queue": [Self.queued]])
        let status = StatusStore()
        let s = artistScene(wire, status: status)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleScene(s) { status.current()?.text.contains("needs a newer \(companionName)") == true },
                      "got: \(String(describing: status.current()?.text))")
        pause()
        XCTAssertTrue(wire.sent("slice.libraryAlbumTracks").isEmpty)
        XCTAssertTrue(wire.sent("slice.queue").isEmpty)
        XCTAssertTrue(wire.sent("slice.playLibrary").isEmpty, "fell back to SpanDAC's own artist play")
    }

    func testASpanDACThatRestartedWithTheSameGenerationRefusesTheArtist() {
        let wire = stickyWire(["slice.libraryArtists": [artistPage], "slice.status": [Self.capable],
                               "slice.libraryArtistAlbums": [artistAlbums([("al1", 1), ("al2", 1)], instance: "inst-A"),
                                                             artistAlbums([("al1", 1), ("al2", 1)], instance: "inst-B")],
                               "slice.libraryAlbumTracks": [albumTracks(["t1"]), albumTracks(["t2"])],
                               "slice.queue": [Self.queued]])
        let status = StatusStore()
        let s = artistScene(wire, status: status)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleScene(s) { status.current()?.text.contains("library changed while 'Radiohead'") == true },
                      "got: \(String(describing: status.current()?.text))")
        pause()
        XCTAssertEqual(wire.sent("slice.libraryArtistAlbums").count, 2, "the album list was not read again")
        XCTAssertTrue(wire.sent("slice.queue").isEmpty, "tracks from two SpanDAC processes played")
    }

    func testASourceChangeDuringTheAlbumReadsStopsThemAndPlaysNothing() throws {
        let wire = stickyWire(["slice.libraryArtists": [artistPage], "slice.status": [Self.capable],
                               "slice.libraryArtistAlbums": twice(artistAlbums([("al1", 1), ("al2", 1)])),
                               "slice.libraryAlbumTracks": [albumTracks(["t1"]), albumTracks(["t2"])],
                               "slice.queue": [Self.queued]])
        wire.gate(op: "slice.libraryAlbumTracks", at: 0)
        let status = StatusStore()
        let r = routing(wire)
        let s = artistScene(wire, status: status, routing: r)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleScene(s) { wire.reached(op: "slice.libraryAlbumTracks", at: 0) })
        // The output moves while the first album's read is in flight.
        let network = PlaybackMode.networkSource("0E6A3F6C-4B51-4D1B-9E1E-5C2A8D3B7F10")
        XCTAssertEqual(try r.switchMode(to: network, readiness: { .ready }, pauseOutgoing: { _ in true }, dropQueue: { _ in }),
                       .switched(to: network))
        wire.release(op: "slice.libraryAlbumTracks", at: 0)
        XCTAssertTrue(settleScene(s) { status.current()?.text == sourceChangedNothingPlayed },
                      "got: \(String(describing: status.current()?.text))")
        pause()
        XCTAssertEqual(wire.sent("slice.libraryAlbumTracks").count, 1, "the reads went on after the source changed")
        XCTAssertTrue(wire.sent("slice.queue").isEmpty)
    }

    /// Codex 13: a read held across a source change and then answered with a
    /// failure, or with `warming`, still reports the source change, and no read
    /// is retried or started after it.
    private func assertHeldAlbumReadAnsweredAfterASwitch(_ answer: String, file: StaticString = #filePath,
                                                         line: UInt = #line) throws {
        let wire = stickyWire(["slice.libraryArtists": [artistPage], "slice.status": [Self.capable],
                               "slice.libraryArtistAlbums": twice(artistAlbums([("al1", 1), ("al2", 1)])),
                               "slice.libraryAlbumTracks": [answer, albumTracks(["t1"]), albumTracks(["t2"])],
                               "slice.queue": [Self.queued]])
        wire.gate(op: "slice.libraryAlbumTracks", at: 0)
        let status = StatusStore()
        let r = routing(wire)
        let s = artistScene(wire, status: status, routing: r)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleScene(s) { wire.reached(op: "slice.libraryAlbumTracks", at: 0) }, file: file, line: line)
        let network = PlaybackMode.networkSource("0E6A3F6C-4B51-4D1B-9E1E-5C2A8D3B7F10")
        XCTAssertEqual(try r.switchMode(to: network, readiness: { .ready }, pauseOutgoing: { _ in true }, dropQueue: { _ in }),
                       .switched(to: network), file: file, line: line)
        wire.release(op: "slice.libraryAlbumTracks", at: 0)
        XCTAssertTrue(settleScene(s) { status.current()?.text == sourceChangedNothingPlayed },
                      "got: \(String(describing: status.current()?.text))", file: file, line: line)
        pause()
        XCTAssertEqual(wire.sent("slice.libraryAlbumTracks").count, 1, "a read went on after the source changed",
                       file: file, line: line)
        XCTAssertTrue(wire.sent("slice.queue").isEmpty, file: file, line: line)
    }

    func testAHeldAlbumReadThatFailsAfterASourceChangeReportsTheChange() throws {
        try assertHeldAlbumReadAnsweredAfterASwitch(
            #"{"ok":false,"op":"slice.libraryAlbumTracks","error":{"kind":"not_in_library","detail":"That album is no longer in your library."}}"#)
    }

    func testAHeldAlbumReadStillWarmingAfterASourceChangeIsNotRetried() throws {
        try assertHeldAlbumReadAnsweredAfterASwitch(
            #"{"ok":false,"op":"slice.libraryAlbumTracks","error":{"kind":"warming","detail":"preparing your library","retry_after":0.01}}"#)
    }

    // MARK: - playlists

    private func playlistScene(_ wire: BridgeLibraryReadsWire, status: StatusStore = StatusStore(),
                               routing: RoutingCoordinator? = nil) -> PlaylistsScene {
        let s = playlistsTestScene(flag: BridgeSelectedFlag(true), wire: wire, spy: PlaylistAppleScriptSpy(),
                                   status: status, width: 120, routing: routing)
        XCTAssertTrue(settleScene(s) { s.render(frame: twoZone, snapshot: idle).contains("Chill") })
        return s
    }

    func testPOnAPlaylistAsksForItsRevisionAndSendsPlayLibraryWithNoRowRead() {
        let wire = stickyWire(["slice.libraryPlaylists": [onePlaylistPage], "slice.status": [Self.capable],
                               "slice.listRev": [Self.revReply("playlist", "rev-pl1", count: 40)],
                               "slice.playLibrary": [Self.playReply(queued: 40, videos: 2)]])
        let status = StatusStore()
        let s = playlistScene(wire, status: status)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settlePlayed(wire))
        let req = (wire.sent("slice.playLibrary").first ?? [:])
        XCTAssertEqual(req["kind"] as? String, "playlist")
        XCTAssertEqual(req["id"] as? String, "pl1")
        XCTAssertNil(req["start_index"])
        XCTAssertEqual(SourceAppControl.bool(req["shuffle"]), false)
        XCTAssertEqual(req["list_rev"] as? String, "rev-pl1")
        XCTAssertFalse(readsBeforePlay(wire, "slice.libraryPlaylistTracks"),
                       "no row was read to play, not even the one-row probe slice.listRev replaced")
        let revReads = wire.sent("slice.listRev")
        XCTAssertEqual(revReads.count, 1)
        XCTAssertEqual(revReads.first?["kind"] as? String, "playlist")
        XCTAssertEqual(revReads.first?["id"] as? String, "pl1")
        XCTAssertTrue(wire.sent("slice.queue").isEmpty)
        XCTAssertTrue(settleScene(s) { status.current()?.text.hasPrefix("Playing") == true })
        XCTAssertEqual(status.current()?.text,
                       "Playing 'Chill' on \(companionShortName) \u{2014} 40 queued. 2 videos in this playlist skipped.")
        XCTAssertEqual(status.current(now: Date().addingTimeInterval(3600))?.staysUntilStateChange, true)
    }

    /// Playlist-only songs (Anthony, 2026-11-07): SpanDAC skipped them, said so in
    /// the reply, and the footer words it after the videos and before the songs it
    /// cannot play, and stays until something changes.
    func testAPlaylistPlayThatSkippedSongsNotInTheLibrarySaysSo() {
        let wire = stickyWire(["slice.libraryPlaylists": [onePlaylistPage], "slice.status": [Self.capable],
                               "slice.listRev": [Self.revReply("playlist", "rev-pl1", count: 37)],
                               "slice.playLibrary": [Self.playReply(queued: 37, unavailable: 1, videos: 2, notInLibrary: 3)]])
        let status = StatusStore()
        let s = playlistScene(wire, status: status)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settlePlayed(wire))
        XCTAssertTrue(settleScene(s) { status.current()?.text.hasPrefix("Skipped") == true })
        XCTAssertEqual(wire.sent("slice.playLibrary").first?["skip_not_in_library"] as? Bool, true,
                       "the play asked SpanDAC to skip the songs it then says it skipped")
        XCTAssertEqual(status.current()?.text,
                       "Skipped 3 not in your library \u{00B7} Playing 'Chill' on \(companionShortName) \u{2014} 37 queued. "
                       + "2 videos in this playlist skipped. 1 song isn't available to \(companionShortName).")
        XCTAssertEqual(status.current(now: Date().addingTimeInterval(3600))?.staysUntilStateChange, true)
    }

    func testAPlaylistPlayThatSkippedOneSongNotInTheLibraryUsesTheSingular() {
        let wire = stickyWire(["slice.libraryPlaylists": [onePlaylistPage], "slice.status": [Self.capable],
                               "slice.listRev": [Self.revReply("playlist", "rev-pl1", count: 40)],
                               "slice.playLibrary": [Self.playReply(queued: 40, notInLibrary: 1)]])
        let status = StatusStore()
        let s = playlistScene(wire, status: status)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settlePlayed(wire))
        XCTAssertTrue(settleScene(s) { status.current()?.text.hasPrefix("Skipped") == true })
        XCTAssertEqual(status.current()?.text,
                       "Skipped 1 not in your library \u{00B7} Playing 'Chill' on \(companionShortName) \u{2014} 40 queued.")
        XCTAssertEqual(status.current(now: Date().addingTimeInterval(3600))?.staysUntilStateChange, true)
    }

    func testSOnAPlaylistSendsShuffleAndNoStart() {
        let wire = stickyWire(["slice.libraryPlaylists": [onePlaylistPage], "slice.status": [Self.capable],
                               "slice.listRev": [Self.revReply("playlist", "rev-pl1")],
                               "slice.playLibrary": [Self.playReply(queued: 3)]])
        let s = playlistScene(wire)
        _ = s.handle(.char("s"))
        XCTAssertTrue(settlePlayed(wire))
        let req = (wire.sent("slice.playLibrary").first ?? [:])
        XCTAssertEqual(SourceAppControl.bool(req["shuffle"]), true)
        XCTAssertNil(req["start_index"])
        XCTAssertEqual(req["list_rev"] as? String, "rev-pl1")
        XCTAssertFalse(readsBeforePlay(wire, "slice.libraryPlaylistTracks"))
        XCTAssertEqual(wire.sent("slice.listRev").count, 1)
    }

    /// A SpanDAC that cannot answer slice.listRev (it answers unknown_op) is walked
    /// and queued by id, as before: a container play with no `list_rev` would be refused.
    func testAPlaylistWhoseSpanDACCannotReadARevisionKeepsTheIdListPath() {
        let queued = #"{"ok":true,"op":"slice.queue","status":{"playback":"playing","title":"T","artist":"A","contract":3,"authorization":"authorized","queue":{"phase":"complete","requested":2,"present":2,"index":0}}}"#
        let wire = stickyWire(["slice.libraryPlaylists": [onePlaylistPage], "slice.status": [Self.capable],
                                           "slice.queue": [queued], "slice.listRev": [Self.unknownOp]])
        wire.script("slice.libraryPlaylistTracks", [playlistTracks(["i.a", "i.b"], listRev: nil)])
        let s = playlistScene(wire)
        _ = s.handle(.char("p"))
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline && wire.sent("slice.queue").isEmpty { usleep(5_000) }
        XCTAssertEqual(wire.sent("slice.queue").first?["library_ids"] as? [String], ["i.a", "i.b"])
        XCTAssertTrue(wire.sent("slice.playLibrary").isEmpty)
    }

    func testEnterOnAPlaylistTrackSendsTheRowsIndexAndKeepsTheWholePlaylistsRows() {
        // A repeat: the row is named by index, so the second "i.a" is index 2.
        let wire = stickyWire(["slice.libraryPlaylists": [onePlaylistPage], "slice.status": [Self.capable],
                                           "slice.playLibrary": [Self.playReply(queued: 3, token: "qpl-9")]])
        wire.script("slice.libraryPlaylistTracks", [playlistTracks(["i.a", "i.b", "i.a"])])
        let r = routing(wire)
        let s = playlistScene(wire, routing: r)
        _ = s.handle(.enter)    // drill in
        XCTAssertTrue(settleScene(s) { s.render(frame: threeZone, snapshot: idle).contains("Pi.b") })
        for _ in 0..<20 { _ = s.tick(snapshot: idle); usleep(2_000) }
        _ = s.handle(.down)
        _ = s.handle(.down)     // the repeated third row
        _ = s.handle(.enter)
        XCTAssertTrue(settlePlayed(wire))
        let req = (wire.sent("slice.playLibrary").first ?? [:])
        XCTAssertEqual(req["kind"] as? String, "playlist")
        XCTAssertEqual(req["id"] as? String, "pl1")
        XCTAssertEqual(req["start_index"] as? Int, 2)
        XCTAssertEqual(req["start_id"] as? String, "i.a")
        XCTAssertEqual(req["list_rev"] as? String, "rev-pl1")
        XCTAssertEqual(SourceAppControl.bool(req["shuffle"]), false)
        XCTAssertTrue(wire.sent("slice.queue").isEmpty)
        XCTAssertTrue(settleScene(s) { r.spanDACPlay() != nil })
        XCTAssertEqual(r.spanDACPlay()?.rows.map(\.id), ["i.a", "i.b", "i.a"])
        XCTAssertEqual(r.spanDACPlay()?.token, "qpl-9")
    }

    // MARK: - Up Next after a whole play that sent no rows

    /// An uncached playlist plays whole by its revision and records no rows. The rows
    /// are read AFTER the play, off the action, and filled in for Up Next.
    func testAnUncachedPlaylistPlayFillsItsRowsFromABackgroundReadAfterThePlay() throws {
        let wire = stickyWire(["slice.libraryPlaylists": [onePlaylistPage], "slice.status": [Self.capable],
                               "slice.listRev": [Self.revReply("playlist", "rev-pl1", count: 3)],
                               "slice.playLibrary": [Self.playReply(queued: 3, token: "qpl-7")]])
        wire.script("slice.libraryPlaylistTracks", [playlistTracks(["i.a", "i.b", "i.c"])])
        let r = routing(wire)
        let s = playlistScene(wire, routing: r)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleScene(s) { r.spanDACPlay()?.rows.count == 3 }, "the background read never filled the rows")
        XCTAssertFalse(readsBeforePlay(wire, "slice.libraryPlaylistTracks"), "sound waited for the row read")
        XCTAssertEqual(r.spanDACPlay()?.rows.map(\.id), ["i.a", "i.b", "i.c"])
        XCTAssertEqual(r.spanDACPlay()?.token, "qpl-7")
        XCTAssertEqual(r.spanDACPlay()?.listRev, "rev-pl1")
        let played = r.spanDACPlay()
        let window = spanDACQueueWindow(sent: played?.rows, token: played?.token, sentOrderUnreliable: played?.sentOrderUnreliable ?? false,
                                        status: try nowStatus(title: "Pi.a", row: 0, next: [1, 2], token: "qpl-7"))
        XCTAssertEqual(window.entries.map(\.name), ["Pi.a", "Pi.b", "Pi.c"], "Up Next comes from next_rows")
    }

    func testABackgroundReadWhoseListRevDiffersFromThePlaysRecordsNoRows() {
        let wire = stickyWire(["slice.libraryPlaylists": [onePlaylistPage], "slice.status": [Self.capable],
                               "slice.listRev": [Self.revReply("playlist", "rev-pl1", count: 3)],
                               "slice.playLibrary": [Self.playReply(queued: 3, token: "qpl-7")]])
        wire.script("slice.libraryPlaylistTracks", [playlistTracks(["i.a", "i.b", "i.c"], listRev: "rev-newer")])
        let r = routing(wire)
        let s = playlistScene(wire, routing: r)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleRequested(wire, "slice.libraryPlaylistTracks"))
        pause()
        XCTAssertEqual(r.spanDACPlay()?.rows.count, 0, "rows of another revision index another list")
        XCTAssertEqual(r.spanDACPlay()?.token, "qpl-7", "the play itself is still recorded")
    }

    func testAFailedBackgroundReadLeavesUpNextEmptyAndPostsNoError() {
        let wire = stickyWire(["slice.libraryPlaylists": [onePlaylistPage], "slice.status": [Self.capable],
                               "slice.listRev": [Self.revReply("playlist", "rev-pl1", count: 3)],
                               "slice.playLibrary": [Self.playReply(queued: 3, token: "qpl-7")]])
        // No libraryPlaylistTracks scripted: the read answers an error.
        let status = StatusStore()
        let r = routing(wire)
        let s = playlistScene(wire, status: status, routing: r)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleScene(s) { status.current()?.text.hasPrefix("Playing") == true })
        XCTAssertTrue(settleRequested(wire, "slice.libraryPlaylistTracks"), "the background read never started")
        pause(0.2)
        XCTAssertEqual(r.spanDACPlay()?.rows.count, 0)
        XCTAssertEqual(status.current()?.isError, false, "a failed Up Next read is silent")
        XCTAssertEqual(status.current()?.text, "Playing 'Chill' on \(companionShortName) \u{2014} 3 queued.")
    }

    /// A later play wins: the read of the first play lands after the second recorded.
    func testANewerPlayBeforeTheBackgroundReadLandsKeepsItsOwnRows() throws {
        let wire = stickyWire(["slice.libraryPlaylists": [onePlaylistPage], "slice.status": [Self.capable],
                               "slice.listRev": [Self.revReply("playlist", "rev-pl1", count: 3)],
                               "slice.playLibrary": [Self.playReply(queued: 3, token: "qpl-7")]])
        wire.script("slice.libraryPlaylistTracks", [playlistTracks(["i.a", "i.b", "i.c"])])
        wire.gate(op: "slice.libraryPlaylistTracks", at: 0)
        let r = routing(wire)
        let s = playlistScene(wire, routing: r)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleRequested(wire, "slice.libraryPlaylistTracks"), "the background read never started")
        XCTAssertTrue(settleScene(s) { r.spanDACPlay()?.token == "qpl-7" })
        // A later play (a station here) moves the serial, then a newer SpanDAC play records its own rows.
        try r.perform(.radioStationPlay, expecting: nil, musicApp: { _ in }, source: { _ in }, unaffected: {})
        r.recordSpanDACPlay([MusicRow(id: "n1", title: "Newer", artist: "N", album: "", kind: .song)], token: "qnew-2")
        wire.release(op: "slice.libraryPlaylistTracks", at: 0)
        pause()
        XCTAssertEqual(r.spanDACPlay()?.rows.map(\.id), ["n1"], "the older play's read replaced the newer play's rows")
        XCTAssertEqual(r.spanDACPlay()?.token, "qnew-2")
    }

    func testACachedPlaylistPlayReadsNothingMoreAfterThePlay() {
        let wire = stickyWire(["slice.libraryPlaylists": [onePlaylistPage], "slice.status": [Self.capable],
                               "slice.playLibrary": [Self.playReply(queued: 3, token: "qpl-9")]])
        wire.script("slice.libraryPlaylistTracks", [playlistTracks(["i.a", "i.b", "i.c"]), playlistTracks(["i.a", "i.b", "i.c"])])
        let r = routing(wire)
        let s = playlistScene(wire, routing: r)
        _ = s.handle(.enter)
        XCTAssertTrue(settleScene(s) { s.render(frame: threeZone, snapshot: idle).contains("Pi.b") })
        for _ in 0..<20 { _ = s.tick(snapshot: idle); usleep(2_000) }
        let before = wire.sent("slice.libraryPlaylistTracks").count
        _ = s.handle(.enter)
        XCTAssertTrue(settlePlayed(wire))
        XCTAssertTrue(settleScene(s) { r.spanDACPlay()?.rows.count == 3 })
        pause()
        XCTAssertEqual(wire.sent("slice.libraryPlaylistTracks").count, before, "a cached play read the rows again")
    }

    func testAnUncachedAlbumPlayFillsItsRowsFromABackgroundReadAfterThePlay() {
        let wire = stickyWire(["slice.libraryAlbums": [albumPage],
                               "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3"]), trackReply(["t1", "t2", "t3"])],
                               "slice.listRev": [Self.revReply("album", "rev-al1")],
                               "slice.status": [Self.capable],
                               "slice.playLibrary": [Self.playReply(queued: 3, token: "qal-5")]])
        let r = routing(wire)
        let s = albumScene(wire, routing: r)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleScene(s) { r.spanDACPlay()?.rows.count == 3 }, "the background read never filled the rows")
        XCTAssertEqual(r.spanDACPlay()?.rows.map(\.id), ["t1", "t2", "t3"])
        XCTAssertEqual(r.spanDACPlay()?.token, "qal-5")
        XCTAssertEqual(r.spanDACPlay()?.listRev, "rev-al1")
    }

    func testAnAlbumBackgroundReadOfAnotherRevisionRecordsNoRows() {
        let wire = stickyWire(["slice.libraryAlbums": [albumPage],
                               "slice.libraryAlbumTracks": [trackReply(["t1", "t2", "t3"], listRev: "rev-other"),
                                                            trackReply(["t1", "t2", "t3"], listRev: "rev-other")],
                               "slice.listRev": [Self.revReply("album", "rev-al1")],
                               "slice.status": [Self.capable],
                               "slice.playLibrary": [Self.playReply(queued: 3, token: "qal-5")]])
        let r = routing(wire)
        let s = albumScene(wire, routing: r)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settlePlayed(wire))
        pause()
        XCTAssertEqual(r.spanDACPlay()?.rows.count, 0)
    }

    // MARK: - the fill is scheduled, not only gated at the write

    /// A playlist page with a next cursor, for a walk of more than one page.
    private func playlistPage(_ ids: [String], next: String?) -> String {
        let rows = ids.map { "{\"id\":\"\($0)\",\"title\":\"P\($0)\",\"artist\":\"Art\",\"kind\":\"song\"}" }.joined(separator: ",")
        let cursor = next.map { "\"\($0)\"" } ?? "null"
        return """
        {"ok":true,"op":"slice.libraryPlaylistTracks","generation":3,"total":4,
         "items":[\(rows)],"next_cursor":\(cursor),"skipped_videos":0,"list_rev":"rev-pl1"}
        """
    }

    /// Holds the coordinator's fill worker until released, so a play's fill queues behind it.
    private func blockFillWorker(_ r: RoutingCoordinator) -> DispatchSemaphore {
        let release = DispatchSemaphore(value: 0)
        let started = DispatchSemaphore(value: 0)
        r.upNextFills.submit { started.signal(); _ = release.wait(timeout: .now() + 10) }
        XCTAssertEqual(started.wait(timeout: .now() + 3), .success)
        return release
    }

    private func supersede(_ r: RoutingCoordinator) throws {
        try r.perform(.radioStationPlay, expecting: nil, musicApp: { _ in }, source: { _ in }, unaffected: {})
    }

    func testAFillWhosePlayWasSupersededBeforeItStartsSendsNoRowRead() throws {
        let wire = stickyWire(["slice.libraryPlaylists": [onePlaylistPage], "slice.status": [Self.capable],
                               "slice.listRev": [Self.revReply("playlist", "rev-pl1", count: 3)],
                               "slice.playLibrary": [Self.playReply(queued: 3, token: "qpl-7")]])
        wire.script("slice.libraryPlaylistTracks", [playlistTracks(["i.a", "i.b", "i.c"])])
        let r = routing(wire)
        let s = playlistScene(wire, routing: r)
        let release = blockFillWorker(r)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settlePlayed(wire))
        XCTAssertTrue(settleScene(s) { r.spanDACPlay()?.token == "qpl-7" })
        try supersede(r)
        release.signal()
        pause()
        XCTAssertTrue(wire.sent("slice.libraryPlaylistTracks").isEmpty, "a superseded play still sent its row read")
        XCTAssertNil(r.spanDACPlay())
    }

    func testSeveralQuickWholePlaysSendOnlyTheLatestPlaysRowRead() {
        let wire = stickyWire(["slice.libraryPlaylists": [onePlaylistPage], "slice.status": [Self.capable],
                               "slice.listRev": Array(repeating: Self.revReply("playlist", "rev-pl1", count: 3), count: 3),
                               "slice.playLibrary": [Self.playReply(queued: 3, token: "qpl-1"),
                                                     Self.playReply(queued: 3, token: "qpl-2"),
                                                     Self.playReply(queued: 3, token: "qpl-3")]])
        wire.script("slice.libraryPlaylistTracks", [playlistTracks(["i.a", "i.b", "i.c"])])
        let r = routing(wire)
        let s = playlistScene(wire, routing: r)
        let release = blockFillWorker(r)
        for _ in 0..<3 { _ = s.handle(.char("p")) }
        XCTAssertTrue(settleRequested(wire, "slice.playLibrary", count: 3))
        XCTAssertTrue(settleScene(s) { r.spanDACPlay()?.token == "qpl-3" })
        release.signal()
        XCTAssertTrue(settleScene(s) { r.spanDACPlay()?.rows.count == 3 }, "the latest play never got its rows")
        pause()
        XCTAssertEqual(wire.sent("slice.libraryPlaylistTracks").count, 1, "an earlier play's fill reached the wire")
        XCTAssertEqual(r.spanDACPlay()?.token, "qpl-3")
    }

    func testAMultiPageFillStopsAfterThePageDuringWhichItsPlayWasSuperseded() throws {
        let wire = stickyWire(["slice.libraryPlaylists": [onePlaylistPage], "slice.status": [Self.capable],
                               "slice.listRev": [Self.revReply("playlist", "rev-pl1", count: 4)],
                               "slice.playLibrary": [Self.playReply(queued: 4, token: "qpl-7")]])
        wire.script("slice.libraryPlaylistTracks", [playlistPage(["i.a", "i.b"], next: "c2"),
                                                    playlistPage(["i.c", "i.d"], next: nil)])
        wire.gate(op: "slice.libraryPlaylistTracks", at: 0)
        let r = routing(wire)
        let s = playlistScene(wire, routing: r)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleRequested(wire, "slice.libraryPlaylistTracks"), "the fill never started")
        XCTAssertTrue(settleScene(s) { r.spanDACPlay()?.token == "qpl-7" })
        try supersede(r)
        wire.release(op: "slice.libraryPlaylistTracks", at: 0)
        pause()
        XCTAssertEqual(wire.sent("slice.libraryPlaylistTracks").count, 1, "the walk went on to the next page of a superseded play")
        XCTAssertNil(r.spanDACPlay())
    }

    func testAMultiPageFillOfTheCurrentPlayWalksEveryPage() {
        let wire = stickyWire(["slice.libraryPlaylists": [onePlaylistPage], "slice.status": [Self.capable],
                               "slice.listRev": [Self.revReply("playlist", "rev-pl1", count: 4)],
                               "slice.playLibrary": [Self.playReply(queued: 4, token: "qpl-7")]])
        wire.script("slice.libraryPlaylistTracks", [playlistPage(["i.a", "i.b"], next: "c2"),
                                                    playlistPage(["i.c", "i.d"], next: nil)])
        let r = routing(wire)
        let s = playlistScene(wire, routing: r)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleScene(s) { r.spanDACPlay()?.rows.count == 4 })
        XCTAssertEqual(r.spanDACPlay()?.rows.map(\.id), ["i.a", "i.b", "i.c", "i.d"])
    }

    /// The worker itself: one at a time, and a waiting job is replaced by a newer one.
    func testTheFillWorkerRunsOneJobAtATimeAndDropsWaitingJobsForTheNewest() {
        let worker = UpNextFillWorker()
        let lock = NSLock()
        var ran: [String] = []
        var running = 0, peak = 0
        func job(_ name: String, hold: DispatchSemaphore? = nil) -> () -> Void {
            { lock.lock(); running += 1; peak = max(peak, running); ran.append(name); lock.unlock()
              if let hold { _ = hold.wait(timeout: .now() + 5) }
              lock.lock(); running -= 1; lock.unlock() }
        }
        let hold = DispatchSemaphore(value: 0)
        worker.submit(job("first", hold: hold))
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline { lock.lock(); let n = ran.count; lock.unlock(); if n == 1 { break }; usleep(2_000) }
        worker.submit(job("second")); worker.submit(job("third")); worker.submit(job("fourth"))
        hold.signal()
        pause(0.3)
        lock.lock(); defer { lock.unlock() }
        XCTAssertEqual(ran, ["first", "fourth"], "waiting jobs must be dropped unstarted")
        XCTAssertEqual(peak, 1)
    }

    /// A one-page fill has no next fetch to stop at: the check after the last page keeps a
    /// superseded play's walk out of the preview inbox, and its rows out of Up Next.
    func testAOnePageFillSupersededWhileItsPageIsInFlightPostsNothingAndKeepsNoRows() throws {
        let wire = stickyWire(["slice.libraryPlaylists": [onePlaylistPage], "slice.status": [Self.capable],
                               "slice.listRev": [Self.revReply("playlist", "rev-pl1", count: 3)],
                               "slice.playLibrary": [Self.playReply(queued: 3, token: "qpl-7")]])
        wire.script("slice.libraryPlaylistTracks", [playlistTracks(["i.a", "i.b", "i.c"])])
        wire.gate(op: "slice.libraryPlaylistTracks", at: 0)
        let r = routing(wire)
        let s = playlistScene(wire, routing: r)
        XCTAssertEqual(s.bridgePreviewPostsPending, 0)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleRequested(wire, "slice.libraryPlaylistTracks"), "the fill never started")
        XCTAssertTrue(settleScene(s) { r.spanDACPlay()?.token == "qpl-7" })
        try supersede(r)
        wire.release(op: "slice.libraryPlaylistTracks", at: 0)
        pause()
        XCTAssertEqual(wire.sent("slice.libraryPlaylistTracks").count, 1)
        XCTAssertEqual(s.bridgePreviewPostsPending, 0, "a superseded fill posted to the preview inbox")
        XCTAssertNil(r.spanDACPlay())
    }

    func testAFillOfTheCurrentPlayStillPostsWhatItReadToThePreviewInbox() {
        let wire = stickyWire(["slice.libraryPlaylists": [onePlaylistPage], "slice.status": [Self.capable],
                               "slice.listRev": [Self.revReply("playlist", "rev-pl1", count: 3)],
                               "slice.playLibrary": [Self.playReply(queued: 3, token: "qpl-7")]])
        wire.script("slice.libraryPlaylistTracks", [playlistTracks(["i.a", "i.b", "i.c"])])
        let r = routing(wire)
        let s = playlistScene(wire, routing: r)
        _ = s.handle(.char("p"))
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline && s.bridgePreviewPostsPending == 0 { usleep(5_000) }
        XCTAssertEqual(s.bridgePreviewPostsPending, 1, "the current play's fill posted nothing")
    }

    /// The foreground walk (a play with no revision to go by) is not gated and keeps posting.
    func testTheForegroundPlayWalkStillPostsToThePreviewInbox() {
        let queued = #"{"ok":true,"op":"slice.queue","status":{"playback":"playing","title":"T","artist":"A","contract":3,"authorization":"authorized","queue":{"phase":"complete","requested":2,"present":2,"index":0}}}"#
        let wire = stickyWire(["slice.libraryPlaylists": [onePlaylistPage], "slice.status": [Self.capable],
                               "slice.queue": [queued], "slice.listRev": [Self.unknownOp]])
        wire.script("slice.libraryPlaylistTracks", [playlistTracks(["i.a", "i.b"], listRev: nil)])
        let s = playlistScene(wire)
        _ = s.handle(.char("p"))
        XCTAssertTrue(settleRequested(wire, "slice.queue"))
        XCTAssertEqual(s.bridgePreviewPostsPending, 1)
    }
}
