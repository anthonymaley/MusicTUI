// tools/music/Sources/TUI/Shell/DiscoverScene.swift
import Foundation

// The Discover tab: Apple's own For You rails, browsable, with a drill-in on
// albums and playlists that can also play.
//
// Enter is deliberately asymmetric, and the asymmetry is a platform fact rather
// than a design preference (all measured 2026-08-25, see docs/platform-notes.md):
//
//   station                    -> plays, via the music:// scheme rewrite. Writes nothing.
//   album, playlist (rail row) -> drills in to a track list. Does NOT play.
//   track (inside a drill-in)  -> plays from that row to the container's end.
//                                 `p` is still a no-op here (it acts on rail rows).
//   song (directly on a rail)  -> plays that one song. There is no container
//                                 to play on from (rails are heterogeneous).
//
// Catalog albums and playlists cannot be played without first adding them to the
// library: music:// does nothing on a non-station URL, and the REST API has no
// play verb. So `p` on an album/playlist row creates a temp playlist and plays
// it, bounded, from the top, through `DiscoverLifecycleCoordinator`
// (DiscoverLifecycle.swift), which also owns both sweeps — the songs stay in
// the library permanently (no per-track authorship is exposed to sweep them
// back out); only the temp playlist CONTAINER is ever swept, and only by the
// name this app gave it. `→` still never plays — see
// discoverRightArrowActivates.
//
// ALBUMS, since 3.18.1: on the MusicTUI output every one of those routes adds
// the album's songs to his library for good, so an album refused there and
// played nothing (`catalogueAlbumTitle`). Since album-cleanup, with SpanDAC
// data on the MusicTUI output, Enter on an album's song and `p` on an album
// row play from that row to the album's end through a temporary playlist of
// the slice (`discoverAlbumRequest`, `DiscoverAlbumTransaction`); the songs
// it can prove it added leave his library when he stops, unless he loves one
// or adds it to a playlist first. The LAST row is a one-row slice and takes
// the same path, never the single-song add. On MusicTUI's own data every
// such play refuses (N3); a SpanDAC output queues on its own player, as
// before. Playlists are unchanged.
//
// "Play from here" (2026-08-30) is the SAME transaction over a shorter id
// list: discoverPlaySlice cuts the container from the selected row to its end,
// so the bounded `play playlist` form starts where the user pointed. It also
// turns shuffle off first, because `play playlist` honours Music's
// `shuffle enabled` (measured, six trials) and would otherwise start on some
// other track entirely. `p` deliberately does NOT do that: the guard is scoped
// to Enter, so "play all" never reaches out and clears a setting the user
// turned on somewhere else.
final class DiscoverScene: Scene {
    let id: SceneID = .discover
    let tabTitle = "Discover"

    private let feed: DiscoverFeedReading?
    private let status: StatusStore
    private let opener: Opener
    // nil `api` means no dev+user token pair, same gate makeDiscoverFeed() and
    // makeArtworkAPI() already use — in practice `feed` is also nil whenever
    // `api` is, since both require the same two tokens, but each play path
    // guards `api` independently rather than assuming that correlation holds.
    // The play itself goes through the shell's one lifecycle coordinator, so
    // it is admitted only after the launch sweep and protected at exit.
    private let actions: ActionRunner
    private let api: RESTAPIBackend?
    private let lifecycle: DiscoverLifecycleCoordinator

    private var stack: [DiscoverFrameState] = [DiscoverFrameState(level: .root, cursor: DiscoverCursor())]
    // Readable, not private, so the feed binding is observable from a test.
    private(set) var rails: [DiscoverRail] = []
    private(set) var trackRows: [DiscoverItem] = []
    /// The storefront's genres, read after the sections from the same
    /// provider. Empty: no genre row (SpanDAC data, or a read that failed).
    private(set) var genres: [DiscoverGenre] = []
    /// The genre the Top charts show; nil is All genres. Resets with the rows
    /// (refresh, a change of data source) and on every launch.
    private(set) var genre: DiscoverGenre?
    /// The genre whose charts are on screen, which `genre` runs ahead of
    /// while a read is out. A read that finds nothing puts the row back to it.
    private(set) var shownGenre: DiscoverGenre?
    /// Called after each genre or genre-chart inbox write (kept or refused),
    /// with "genres" or "genreCharts". A test's hook to know a background read
    /// is done with the inbox; nil in production.
    var inboxWritten: ((String) -> Void)?
    /// The All-genres chart sections as the sections read served them, so
    /// choosing All genres again puts them back without a read.
    private var allGenreCharts: [DiscoverRail] = []
    /// Bumped per genre choice, so a chart read a later choice replaced is
    /// dropped rather than shown under the wrong genre.
    private var genreRequest = 0
    /// Why the rails did not load, in words for the person. nil while loading,
    /// after a success, and for a web-service failure, which keeps its old line.
    private(set) var loadFailure: String?
    private var loaded = false
    private var failed = false
    private var lastBodyHeight = 1

    /// Bumped every time `rails` or `trackRows` is replaced in tick(), so
    /// `rows` below can invalidate its cache without comparing the arrays
    /// themselves on every access.
    private var feedVersion = 0
    private var rowsCacheKey: RowsCacheKey?
    private var rowsCache: [DiscoverDisplayRow] = []

    private struct RowsCacheKey: Equatable {
        let level: String    // identity only: comparing a whole DiscoverRail costs
                             // more than the flatMap the cache is guarding
        let version: Int
    }

    /// Cheap stand-in for `current.level` in the cache key. `.rail`/`.tracks`
    /// carry a whole DiscoverRail/DiscoverItem — deep-comparing those on every `rows`
    /// access would cost at least what the flatMap below costs, defeating the
    /// point of caching it.
    private var rowsCacheIdentity: String {
        switch current.level {
        case .root:            return "root"
        case .rail(let rail):  return "rail:\(rail.id)"
        case .tracks(let it):  return "tracks:\(it.id)"
        case .genres:          return "genres"
        case .search:          return "search"
        }
    }

    /// The active level. Writable so cursorIndex and scroll do not each have to
    /// index the stack's top element themselves — one place owns that arithmetic.
    /// The stack is never empty: it is seeded in init and popLevel refuses to
    /// drop the last frame, so this subscript cannot trap.
    private var current: DiscoverFrameState {
        get { stack[stack.count - 1] }
        set { stack[stack.count - 1] = newValue }
    }

    /// The cursor row of the level on screen, for a test.
    var shownCursorIndex: Int { current.cursor.index }

    private var cursorIndex: Int {
        get { current.cursor.index }
        set { current.cursor.index = newValue }
    }

    private var scroll: Int {
        get { current.cursor.scroll }
        set { current.cursor.scroll = newValue }
    }

    // Background fetch, inbox-under-lock, drained in tick() — the same
    // discipline RadioScene uses, because DiscoverFeed blocks up to 20s per call and
    // must never run on the UI loop.
    private let inboxLock = NSLock()
    private var fetchStarted = false
    /// `routing.dataEpoch` when the rails fetch was started (tick thread). A
    /// move reloads the tab: rows from before a change of data source are not
    /// left on screen to be played (C-MATRIX's "from before" rule).
    private var fetchDataEpoch = 0
    /// Bumped each time a rails fetch starts (tick thread). The sections that
    /// fetch reads afterwards carry it, so sections from a fetch since
    /// replaced (a refresh, a change of data source) are dropped, never
    /// appended to newer rails.
    private var fetchGeneration = 0
    private var railsInbox: [DiscoverRail]?      // guarded by inboxLock
    /// The self-named sections, which land AFTER the rails so the curated
    /// rails never wait on them (`DiscoverFeed.sectionRails`'s one deadline).
    private var sectionsInbox: (generation: Int, rails: [DiscoverRail])?   // guarded by inboxLock
    private var genresInbox: (generation: Int, genres: [DiscoverGenre])?   // guarded by inboxLock
    private var genreChartsInbox: (generation: Int, request: Int, genre: DiscoverGenre, rails: [DiscoverRail])?   // guarded by inboxLock
    private var railsReadInbox: RowsRead?        // guarded by inboxLock
    private var tracksReadInbox: RowsRead?       // guarded by inboxLock
    /// Where the rows on screen were read (tick/handle thread only). A play
    /// carries the read's data epoch and origin into `routing.perform`, which
    /// checks both inside its boundary before anything plays (C-EPOCH).
    private var railsRead: RowsRead?
    private var tracksRead: RowsRead?
    private var railsFailed = false          // guarded by inboxLock
    private var railsFailure: String?        // guarded by inboxLock
    private var tracksFailure: String?       // guarded by inboxLock
    private var tracksInbox: [DiscoverItem]?     // guarded by inboxLock
    /// The drill token the read in `tracksInbox` was started under. A read
    /// writes the slot only if its token is at least this one, so an older
    /// read finishing late never evicts a newer one before tick() drains it.
    private var tracksInboxToken = 0         // guarded by inboxLock
    private var tracksInFlight = false       // tick()/handle() thread only
    /// Bumped by every drillIn (tick/handle thread only).
    private var drillToken = 0
    /// The drill whose read may still land: its token, the data epoch and the
    /// frame (stack depth, container id) it was opened in. Back from its
    /// track list, a reload, a refresh and a newer drill clear it, and tick()
    /// drops a read whose token is not this one: its rows never appear and
    /// its failure is never posted.
    private var awaitedDrill: (token: Int, dataEpoch: Int, depth: Int, itemID: String)?

    // Real hero cover for the detail panel: store owns fetch/cache/render;
    // onReady sets artDirty under inboxLock (same discipline as the streaming
    // inboxes above) and tick() drains it into `changed` so the swap paints
    // on the next frame. Mirrors RadioScene/LibraryScene/PlaylistsScene exactly.
    private let art = ArtworkStore()
    private let kittyEnabled: Bool
    private var artDirty = false          // guarded by inboxLock
    // Placement-dedup (render-thread-only): the last kitty placement this
    // scene emitted. Reset in artPlacementsInvalidated() on every tab switch
    // (mirrors RadioScene/LibraryScene/PlaylistsScene), and explicitly on
    // every render() path that stops drawing the panel at all (narrow
    // resize, or `selection == nil` while a refresh is in flight) —
    // render()'s `if twoPane, let selection { ... }` has no implicit else,
    // so that cleanup has to be explicit or a cover from the last frame
    // keeps floating over content that no longer describes it. A resize that
    // keeps two-pane mode needs no explicit reset: renderArtHero's dedup
    // already compares the FULL placement (id/row/col/cols/rows), so a
    // geometry change alone is enough to force a delete+redraw.
    private var lastPlaced: ArtPlacement? = nil

    /// Where a read or a play goes, decided inside the coordinator's own lock
    /// on both axes (score: data route and output): the rails follow the DATA
    /// selection, a play follows the OUTPUT and the row's origin. The scene
    /// reads `routing.selection` itself and never infers data from the output.
    private let routing: RoutingCoordinator

    /// The seams a Discover play on the MusicTUI output uses (Option B): its
    /// AppleScript runner (the batched library check, the AirPlay names for
    /// the prompt) and the Mac DAC route's player. Internal so a test can hand
    /// in fakes.
    var cataloguePlayer = SpanDACCataloguePlayer(seams: .live(backend: AppleScriptBackend(), showsProgress: false))

    /// SpanDAC's library ops. Nil in production: SpanDAC on this Mac, over the
    /// data client's own socket. A test hands in a fake.
    var libraryOps: SpanDACLibraryAdding?

    /// R1 (2026-12-20): a TEST's stand-in for the person answering the consent
    /// prompt. Asked, synchronously and after the routing boundary, only when
    /// a play would add songs, with exactly the songs it would add; it answers
    /// a consent minted for that request or nil (Cancel). NIL IN PRODUCTION:
    /// the shell's `promptCenter` asks instead, off the boundary.
    var libraryAddConsent: ((LibraryAddConsentRequest) -> LibraryAddConsent?)?

    /// The shell's prompt (Option B §1.1): the consent prompt and the
    /// partial-arrival choice draw over whichever tab shows. Nil (a test that
    /// sets no seam): a play that needs a yes refuses with
    /// `libraryConsentRequiredLine` and adds nothing.
    var promptCenter: AddConsentPromptCenter?

    /// A TEST's stand-in for the partial-arrival choice (D-B1). Nil in
    /// production: `promptCenter` asks.
    var arrivalChoice: ((ArrivalPrompt) -> ArrivalChoice)?

    /// Membership for a play. Nil in production: Companion's relations read
    /// over the same transport as `libraryOps` (`discoverLibraryMembership`).
    var membershipSource: LibraryMembership?

    /// Plays verified songs on the app queue off the Mac DAC route. Set by the
    /// shell; nil refuses ("Couldn't play").
    var queuePlayer: DiscoverQueuePlaying?

    /// The write-ahead record of adds on their way. Nil: the one beside
    /// mode.json (`RoutingCoordinator.pendingLibraryAddsStore`).
    var pendingAdds: PendingLibraryAddsStore?

    /// Where a play's add, wait and identity check run (review I1): a
    /// background worker off the action queue. Tests that drive a whole play
    /// through the action queue hand in an inline one (`wireOptionB`).
    var libraryWorker = LibraryPlayWorker()

    /// The wait's monotonic clock and policy (tests hand in a fake clock).
    var arrivalClock = LibraryArrivalClock.live
    var arrivalPolicy = LibraryArrivalPolicy()

    /// The output's name for the prompt, given whether the Mac DAC route is
    /// on. Nil: read live (`livePromptOutputName`).
    var promptOutputName: ((Bool) -> String)?

    /// Listening on this Mac without adding (Option B §2.2, §2.3). Set by the
    /// shell. When Companion advertises `output.listen_mac`, the prompt gains
    /// [Enter]; while a session holds, a Discover play replaces what it plays
    /// (it adds nothing) instead of reaching MusicTUI's paused player. Nil:
    /// Phase 1's prompt, and no redirect.
    var listenSession: ListenSessionController?

    /// Where a list of rows came from: the data epoch it was read under, and
    /// whether SpanDAC on this Mac served it.
    struct RowsRead: Equatable {
        let dataEpoch: Int
        let spandacData: Bool

        init<P>(_ choice: ProviderChoice<P>) {
            dataEpoch = choice.dataEpoch
            if case .consistent(.spandacMac, _) = choice.selection { spandacData = true } else { spandacData = false }
        }
    }

    /// Where Discover's data comes from is asked of `routing`, never inferred
    /// from the output.
    init(feed: DiscoverFeedReading?, status: StatusStore, actions: ActionRunner, api: RESTAPIBackend?,
         lifecycle: DiscoverLifecycleCoordinator, routing: RoutingCoordinator,
         opener: Opener = SystemOpener(),
         kittyEnabled: Bool = false) {
        self.routing = routing
        self.feed = feed
        self.status = status
        self.actions = actions
        self.api = api
        self.lifecycle = lifecycle
        self.opener = opener
        self.kittyEnabled = kittyEnabled
    }

    /// The shell calls this right after it clears every kitty placement on a
    /// scene switch (kittyDeletePlacementsEscape, d=a — placements only, data
    /// stays transmitted). Dropping the memo forces a fresh placement on the
    /// next render rather than assuming a placement the shell just deleted is
    /// still on screen.
    func artPlacementsInvalidated() { lastPlaced = nil }

    // MARK: - Rows

    /// Discover shows five curated rails at four items each, then the
    /// self-named sections the data source served (under SpanDAC data, only
    /// those SpanDAC advertises), also at four. The rail level shows one rail in
    /// full, in Apple's own item order.
    ///
    /// Memoised: this ran rail selection plus flattening on every access,
    /// measured at 3 evaluations per idle repaint and up to 5 on a keypress
    /// frame. Keyed on (level, feedVersion) rather than level alone — keying
    /// on level alone would fail to invalidate when a background refresh
    /// replaces `rails` while the user is still sitting at `.root`. `.rail`
    /// and `.tracks` are already frozen at push time (the DiscoverRail/DiscoverItem
    /// is captured by value), so only `.root` actually depends on mutable
    /// state, but the same key is used for all three levels for uniformity.
    private var rows: [DiscoverDisplayRow] {
        let key = RowsCacheKey(level: rowsCacheIdentity, version: feedVersion)
        if rowsCacheKey == key {
            return rowsCache
        }
        let computed: [DiscoverDisplayRow]
        switch current.level {
        case .root:
            computed = discoverRootRows(rails: resolvedDiscoverRails(rails), genres: genres, genre: genre)
        case .rail(let rail):
            computed = discoverDisplayRows(rails: [rail], perRail: rail.items.count)
        case .tracks:
            computed = trackRows.map { DiscoverDisplayRow.item($0) }
        case .genres:
            computed = [.genreChoice(nil)] + genres.map { DiscoverDisplayRow.genreChoice($0) }
        case .search:
            // The pane draws its own rows; Discover's list has none here.
            computed = []
        }
        rowsCacheKey = key
        rowsCache = computed
        return computed
    }

    /// nil while a fetch is in flight or has failed. The panel and the footer
    /// both derive from this, and neither is gated on `loaded` the way
    /// renderLeft is — so without this guard, pressing `r` leaves them
    /// describing an item from the previous feed while the left pane says
    /// "Loading…".
    private var selection: DiscoverSelection? {
        // The search reads nothing of the root feed, so an album it opened
        // plays whether the feed is loading, loaded or failed.
        guard (loaded && !failed) || searchPane != nil else { return nil }
        return discoverSelection(rows: rows, cursor: cursorIndex)
    }

    private var canGoBack: Bool { stack.count > 1 }

    // MARK: - Catalogue search state (the host glue is the extension at the end)

    /// The catalogue search pane, while a `.search` frame is in the stack.
    /// Readable, not private, so a test can see what it shows.
    private(set) var searchPane: CatalogueSearchPane?

    /// The level on screen, for a test.
    var currentLevel: DiscoverLevel { current.level }

    /// What a pane intent asked `handle` to return (a play jumps to Now, a
    /// close redraws). Set and read on the handle thread only.
    private var searchIntentAction: SceneAction?

    /// Where the results and the artist's albums on screen were read, so a
    /// play from them carries that read's stamp and origin (tick/handle thread).
    private var searchResultsRead: RowsRead?
    private var searchAlbumsRead: RowsRead?

    /// The track list `/` was pressed on, if any. Discover keeps one
    /// `trackRows`, which an album the search opens replaces (and Back
    /// clears), so it is put back when the search closes; a read still out
    /// when `/` was pressed is left behind and read again then.
    private var trackListUnderSearch: TrackListUnder?

    /// An album's track list as it stood when the search pane
    /// opened over it: the rows and read it had, and whether its read was still
    /// out (so it is read again when the pane closes, its answer having been left behind).
    typealias TrackListUnder = (item: DiscoverItem, rows: [DiscoverItem], read: RowsRead?, reread: Bool)

    /// One search or artist-albums answer, as the background read left it.
    private enum SearchAnswer {
        case results(CatalogueSearchResults)
        case albums(ArtistAlbums)
        case failure(String)
    }

    /// One search or artist-albums answer in the slot: the search session
    /// and pane request id it was asked under, and the data epoch it was read under.
    private typealias SearchInboxEntry = (session: Int, requestID: Int, dataEpoch: Int, read: RowsRead?, answer: SearchAnswer)

    /// The one slot a search read writes. A read writes only if its
    /// (session, request id) is at least the slot's, so an older one, from
    /// this pane or a pane since closed, never evicts a newer before tick().
    private var searchInbox: SearchInboxEntry?   // guarded by inboxLock

    /// Scene-lifetime count of search panes, moved on by every new pane and
    /// every drop. Each pane numbers its requests from 1, so a read carries
    /// the session it was asked in, and only the current session's answers
    /// are applied: a closed search's late answer cannot pass for the next
    /// search's same-numbered request (handle/tick thread).
    private var searchSession = 0

    static let searchNeedsSpanDAC = "Search needs \(companionName) on this Mac."
    static let searchDataSourceChanged = "Data source changed while searching; search again."
    /// Results per kind (Apple's order), and one artist's albums (one page).
    static let searchLimit = 10
    static let artistAlbumsLimit = 25

    /// The Discover row a catalogue hit plays and drills as: an album is
    /// Discover's album (subtitle the artist), a song its song. An artist is
    /// not a Discover row; it opens its albums inside the pane.
    static func discoverItem(for hit: CatalogueHit) -> DiscoverItem? {
        switch hit.kind {
        case .album:
            return DiscoverItem(id: hit.id, name: hit.title, subtitle: hit.subtitle, url: nil, artworkURL: nil,
                                detail: .album(trackCount: nil, year: nil, genre: nil))
        case .song:
            return DiscoverItem(id: hit.id, name: hit.title, subtitle: hit.subtitle, url: nil, artworkURL: nil,
                                detail: .song)
        case .artist:
            return nil
        }
    }

    /// The box captures every key only while it is being typed in; results
    /// and every other level leave the shell's keys to the shell.
    var capturesAllInput: Bool {
        if case .search = current.level { return searchPane?.isEditing ?? false }
        return false
    }

    /// `r` is guarded to the top level in handle(), because refresh() resets the
    /// stack — offering it deeper would silently teleport the user to Discover. The
    /// footer must not advertise it where it is ignored.
    private var canRefresh: Bool {
        if case .root = current.level { return true }
        return false
    }

    var footerHint: String {
        if case .search = current.level, let pane = searchPane {
            return pane.isEditing
                ? "Type to search  Enter Search  Esc Cancel"
                : "\u{2191}\u{2193} Move  Enter Open/Play  p Play album  / Search  \u{2190} Back"
        }
        return discoverFooterHint(selection, canGoBack: canGoBack, canRefresh: canRefresh,
                           inTrackList: { if case .tracks = current.level { return true }; return false }())
    }

    // MARK: - Input

    func handle(_ key: KeyPress) -> SceneAction {
        // The search on top takes every key the shell hands it, raw (before
        // the vim aliases), and passes none on.
        if case .search = current.level, let pane = searchPane {
            searchIntentAction = nil
            let drawn = pane.handle(key)
            let asked = searchIntentAction
            searchIntentAction = nil
            return asked ?? drawn
        }
        if key == .char("/") { return openSearch() }
        let k = vimAlias(key, listScene: true)
        let count = selectableDiscoverIndices(rows).count

        switch k {
        case .up:
            cursorIndex = max(0, cursorIndex - 1); clampScroll(); return .redraw
        case .down:
            cursorIndex = min(max(0, count - 1), cursorIndex + 1); clampScroll(); return .redraw
        case .home:
            cursorIndex = 0; clampScroll(); return .redraw
        case .end:
            cursorIndex = max(0, count - 1); clampScroll(); return .redraw
        case .left, .escape:
            guard canGoBack else { return .none }
            // Leaving the track list drops its rows. drillIn resets them before
            // every fetch, so this is memory hygiene rather than correctness —
            // but gating it on landing at .root meant it only fired on the
            // second pop and left the array alive in between.
            if case .tracks = current.level {
                trackRows = []
                abandonDrill()
            }
            stack = popLevel(stack)
            return .redraw
        case .char("r"):
            guard case .root = current.level else { return .none }
            refresh(); return .redraw
        case .enter:
            return activate()
        case .char("p"):
            return activatePlayAll()
        case .right:
            // → drills in like Enter (vim `l` arrives here as .right),
            // symmetric with ← back — but it never plays. LibraryScene and
            // PlaylistsScene both hold this line: at levels where Enter means
            // play, → stays a no-op. A station's Enter means Listen, so firing
            // it from → would start playback and pull Music.app to the front,
            // which is not what an arrow key should do.
            guard discoverRightArrowActivates(selection) else { return .none }
            return activate()
        default:
            return .none
        }
    }

    /// Every level shares one viewport. The track level previously had none,
    /// so a selection past the terminal height became invisible.
    ///
    /// NOTE the index conversion: `cursorIndex` is an ordinal among SELECTABLE
    /// rows, while the viewport scrolls the FULL row array (headers included).
    /// Passing the ordinal straight through would drift the window by one row
    /// per header above the cursor.
    private func clampScroll() {
        let all = rows
        let selectable = selectableDiscoverIndices(all)
        let cursorRow = cursorIndex < selectable.count ? selectable[cursorIndex] : 0
        scroll = scrollToShow(row: cursorRow, scroll: scroll,
                              visibleHeight: max(1, lastBodyHeight), count: all.count)
    }

    private func activate() -> SceneAction {
        guard let selection else { return .none }
        switch selection {
        case .viewAll(let rail):
            stack = pushLevel(stack, .rail(rail))
            return .redraw
        case .genre:
            stack = pushLevel(stack, .genres)
            // Open on the genre shown now, so Enter straight away changes nothing.
            if let genre, let at = genres.firstIndex(of: genre) { cursorIndex = at + 1 }
            clampScroll()
            return .redraw
        case .genreChoice(let choice):
            stack = popLevel(stack)
            choose(choice)
            return .redraw
        case .item(let item):
            switch item.detail {
            case .station:
                playStationRow(item)
                return .redraw
            case .album, .playlist:
                drillIn(item)
                return .redraw
            case .song:
                // Inside a drill-in: play from here, the container sliced from
                // this row to its end. On a rail: that one song, since a rail
                // is not a container. `p` is a no-op on both (it plays a whole
                // album/playlist RAIL row, and a song is not one).
                if case .tracks = current.level { return playFromHere() }
                return playRailSong(item)
            }
        }
    }

    /// `p`: play the whole container, from the top. Reachable only from an
    /// un-drilled album/playlist rail row (fetches the track list itself,
    /// since only a drill-in populates one). A no-op everywhere else —
    /// stations already play on Enter, there is nothing to play at a `View
    /// all` row, and a track row inside a drill-in has no play action at
    /// all (there is no per-track play path; see the module doc).
    private func activatePlayAll() -> SceneAction {
        guard let selection else { return .none }
        switch selection {
        case .item(let item):
            switch item.detail {
            case .station, .song:
                return .none
            case .album, .playlist:
                playAllFromRail(item)
                return .push(.nowPlaying)
            }
        case .viewAll, .genre, .genreChoice:
            return .none
        }
    }

    // MARK: - Genre

    /// Show the Top charts for `choice` (nil: All genres). All genres puts
    /// back the charts the sections read served, with no read; a genre reads
    /// its charts in the background from the provider chosen now, and the old
    /// charts stay on screen until they land.
    private func choose(_ choice: DiscoverGenre?) {
        guard choice != genre else { return }
        genre = choice
        genreRequest += 1
        guard let choice else {
            replaceCharts(with: allGenreCharts)
            shownGenre = nil
            return
        }
        status.post("Loading Top charts for \(choice.name)\u{2026}")
        let generation = fetchGeneration
        let request = genreRequest
        DispatchQueue.global().async { [weak self] in
            guard let self else { return }
            let charts = (try? self.chooseFeed(.discoverFeed))?.provider.discoverGenreCharts(choice) ?? []
            self.inboxLock.lock()
            // Only a newer read takes the slot: an older one finishing late
            // must not evict the current result before tick() drains it.
            if (self.genreChartsInbox.map { ($0.generation, $0.request) } ?? (0, 0)) <= (generation, request) {
                self.genreChartsInbox = (generation, request, choice, charts)
            }
            self.inboxLock.unlock()
            self.inboxWritten?("genreCharts")
        }
    }

    /// Swap the chart sections, leaving the rails and the other sections as
    /// they are. Recently Added and Recent Stations sit BELOW the charts, so a
    /// chart block of another size (a genre has no playlist chart) would move
    /// a cursor there onto another row: shift the top level's cursor by the
    /// change, by position, as the genre row's landing does.
    private func replaceCharts(with charts: [DiscoverRail]) {
        let chartsEnd = { (rails: [DiscoverRail]) -> Int in
            selectableDiscoverIndices(discoverRootRows(
                rails: resolvedDiscoverRails(rails).filter { $0.section == nil || ($0.section?.isChart ?? false) },
                genres: self.genres, genre: self.genre)).count
        }
        let before = chartsEnd(rails)
        rails = rails.filter { !($0.section?.isChart ?? false) } + charts
        let after = chartsEnd(rails)
        if after != before && stack[0].cursor.index >= before {
            stack[0].cursor.index += after - before
            if stack.count == 1 { clampScroll() }
        }
        feedVersion += 1
    }

    // MARK: - Play

    /// Track-level `Enter`: play the drilled-in container from the SELECTED
    /// row to its end, then jump to Now Playing like every other play in the
    /// shell.
    ///
    /// The feature is `discoverPlaySlice` plus the shuffle guard, and nothing
    /// else. The bounded play form starts a playlist from its beginning — the
    /// deferral reason recorded in the docs, and still true — so this makes the
    /// slice's beginning BE the selected track instead of fighting it. Unlike
    /// `playAllFromRail` there is no fetch: a drill-in has already populated
    /// `trackRows`, which is the only level this is reachable from.
    ///
    /// `→` deliberately does not reach here (`discoverRightArrowActivates`).
    private func playFromHere() -> SceneAction {
        guard case .tracks(let container) = current.level else { return .none }
        // The shipped path's precondition: SpanDAC data plays with no keys.
        // Read here only to keep the shipped immediate refusal exactly as it
        // was; `route` checks again inside that branch, where nothing moves.
        guard api != nil || !shippedPathNeedsTheSignIn else {
            status.post(Self.signInToPlay, error: true, untilStateChange: true)
            return .redraw
        }
        // At the tracks level every display row is a selectable item (`rows`
        // maps trackRows 1:1 with no headers), so the cursor ordinal IS the
        // trackRows index. This is the one level where no header-offset
        // conversion is needed — see clampScroll() for where it is.
        //
        // The slice is the same in both modes; WHERE it plays is the
        // coordinator's decision, not this call site's. An out-of-range cursor
        // yields an empty slice rather than clamping, because clamping would
        // play a DIFFERENT song than the one pointed at.
        let ids = discoverPlaySlice(catalogIDs: trackRows.map { $0.id }, from: cursorIndex)
        guard !ids.isEmpty else {
            status.post("Couldn't tell which track to play from.", error: true, untilStateChange: true)
            return .redraw
        }
        // A catalogue playlist or a Discover album carries the FULL rows and
        // the cursor too: with SpanDAC data on the MusicTUI output a playlist
        // plays on Apple's own copy and an album through a temporary playlist
        // of the slice, positioned at this row. Everything else ignores it.
        playCatalogSlice(catalogIDs: ids, containerTitle: container.name,
                         trackName: trackRows[cursorIndex].name, trackArtist: trackRows[cursorIndex].subtitle,
                         read: tracksRead,
                         copy: discoverCopyRequest(container: container, rows: trackRows, selected: cursorIndex)
                             ?? discoverAlbumRequest(container: container, rows: trackRows, selected: cursorIndex),
                         albumTitle: Self.catalogueAlbumTitle(container),
                         searchOrigin: current.searchOrigin,
                         nowRows: Self.nowRows(Array(trackRows[cursorIndex...]),
                                               album: Self.catalogueAlbumTitle(container)))
        return .push(.nowPlaying)
    }

    /// Enter on a song shown directly on a rail: exactly that song, through
    /// the same single-track play as a one-row slice. The rails' own read
    /// stamps it, so a play whose data or output moved since plays nothing.
    private func playRailSong(_ item: DiscoverItem) -> SceneAction {
        playRailSong(item, read: railsRead, searchOrigin: false)
    }

    /// `read` is where the song's row was read (the rails, or a search);
    /// `searchOrigin` marks a search result (the planner's surface).
    private func playRailSong(_ item: DiscoverItem, read: RowsRead?, searchOrigin: Bool,
                              nowRows: [MusicRow]? = nil) -> SceneAction {
        // See `playFromHere` for why this door reads the selection.
        guard api != nil || !shippedPathNeedsTheSignIn else {
            status.post(Self.signInToPlay, error: true, untilStateChange: true)
            return .redraw
        }
        playCatalogSlice(catalogIDs: [item.id], containerTitle: item.name,
                         trackName: item.name, trackArtist: item.subtitle, read: read,
                         searchOrigin: searchOrigin, nowRows: nowRows ?? Self.nowRows([item], album: nil))
        return .push(.nowPlaying)
    }

    /// Whether a play here would take the shipped path, which needs the REST
    /// backend: MusicTUI's own data on the MusicTUI output. Every other column
    /// is decided by `routing.perform`, keys or no keys.
    private var shippedPathNeedsTheSignIn: Bool {
        routing.selection == .consistent(data: .open, output: .musicApp)
    }

    /// `p` on an album/playlist rail row: there is no cached track list yet —
    /// only a drill-in populates `trackRows`, and a track row inside a
    /// drill-in has no play action of its own (see the module doc) — so this
    /// fetches the container's own tracks first, off the input loop, then
    /// hands off to the lifecycle coordinator the same way `refresh`/`drillIn`
    /// dispatch off the input loop for their own fetches.
    // Internal, not private, so the routing binding is reachable from a test.
    func playAllFromRail(_ item: DiscoverItem) {
        playAllFromRail(item, read: railsRead, searchOrigin: false)
    }

    /// `read` is where the container's row was read (the rails, or a
    /// search); `searchOrigin` marks a search album (the planner's surface).
    private func playAllFromRail(_ item: DiscoverItem, read rowRead: RowsRead?, searchOrigin: Bool) {
        // See `playFromHere` for why this door reads the selection.
        guard api != nil || !shippedPathNeedsTheSignIn else {
            status.post(Self.signInToPlay, error: true, untilStateChange: true)
            return
        }
        let title = item.name
        // The output epoch at the keypress: a play pressed for one output
        // never runs on another. The rail row's own read gives the data half.
        let keypressEpoch = routing.epoch
        // B6 / C-B3: the listening-session fence at the keypress, carried
        // through the delayed tracks read and both prompt callbacks.
        let keypressListenFence = listenSession?.refresh().fence
        let railRead = rowRead
        actions.run("Play") {
            // Two decisions, in order, neither nested in the other: which feed
            // to READ the tracks from (the DATA selection), then where to PLAY
            // them (the OUTPUT). Both feeds yield catalogue ids either way. A
            // switch that lands between them moves the stamp, and `perform`
            // refuses before anything plays.
            let tracks: [DiscoverItem]
            let read: RowsRead
            do {
                let choice = try self.chooseFeed(.discoverFeed)
                tracks = try choice.provider.containerTracks(for: item)
                read = railRead ?? RowsRead(choice)
            } catch let error as SourceAppError {
                throw ActionError(message: error.message)
            }
            let catalogIDs = tracks.map { $0.id }
            try require(!catalogIDs.isEmpty, "'\(title)': no tracks to play.")
            // D3 (Anthony, 2026-12-20): a whole album or playlist always
            // plays in its own order, so Music's shuffle goes off, as it does
            // for a play from a chosen row.
            try self.route(.discoverPlayAll, catalogIDs: catalogIDs, disableShuffle: true,
                       musicAppTitle: title,
                       bridgeToast: "Playing '\(title)' on \(companionShortName) — \(catalogIDs.count) tracks.",
                       expecting: (epoch: keypressEpoch, dataEpoch: read.dataEpoch),
                       origin: Self.origin(of: read, singleTrack: false),
                       copy: discoverCopyRequest(container: item, rows: tracks, selected: 0)
                           ?? discoverAlbumRequest(container: item, rows: tracks, selected: 0),
                       albumTitle: Self.catalogueAlbumTitle(item), searchOrigin: searchOrigin,
                       nowRows: Self.nowRows(tracks, album: Self.catalogueAlbumTitle(item)),
                       listenFence: keypressListenFence)
        }
    }

    /// The rows a Discover play hands Now on a SpanDAC output, one per queued
    /// song, in order: Up Next, the album line and the playing song's place
    /// come from them (a catalogue queue, as the DJ's artist mix). `album` is
    /// the container's title when it is an album; a playlist or a lone song
    /// carries none.
    /// A search song: its own album, which the search row already shows.
    static func nowRows(forSearchSong hit: CatalogueHit) -> [MusicRow] {
        [MusicRow(id: hit.id, title: hit.title, artist: hit.subtitle ?? "", album: hit.album, kind: .song)]
    }

    static func nowRows(_ items: [DiscoverItem], album: String?) -> [MusicRow] {
        items.map { MusicRow(id: $0.id, title: $0.name, artist: $0.subtitle ?? "", album: $0.album ?? album, kind: .song) }
    }

    /// The container's title when it is a Discover (catalogue) album, else nil.
    ///
    /// Since Option B (2026-12-20) an album with SpanDAC data on the MusicTUI
    /// output plays by identity on the app queue (or the Mac DAC route), after
    /// his yes to adding the songs not in his library; it never takes the
    /// legacy album clean-up path. The title still marks an album: the
    /// single-song `.add` branch refuses one with `albumPlayRefused` (a belt:
    /// an album's last row carries its request and takes `.addContainer`), and
    /// on MusicTUI's own data N3's sentence refuses first. A SpanDAC output,
    /// which queues on its own player and sends no library op, is unchanged.
    static func catalogueAlbumTitle(_ container: DiscoverItem) -> String? {
        if case .album = container.detail { return container.name }
        return nil
    }

    /// Said instead of adding a Discover album to his library (CHOSEN wording).
    static func albumPlayRefused(_ album: String) -> String {
        "Play from here isn't available for albums yet, so '\(album)' wasn't added to your library. Nothing played."
    }

    /// Said instead of building a temporary playlist on MusicTUI's own data (N3).
    static func webDataPlayRefused(_ title: String) -> String {
        "Nothing played: on MusicTUI's own data, playing '\(title)' would add its songs to your library and leave them there, because MusicTUI can't tell which ones it added."
    }

    /// Play a catalogue slice: the selected Discover row through the container's
    /// tail. Internal, not private, so the routing binding is reachable from a
    /// test.
    ///
    /// `read` is where the track list came from. Without one there is no
    /// earlier read to stamp and no origin, so a play that needs an origin (a
    /// SpanDAC row on the MusicTUI output) refuses rather than guessing.
    ///
    /// `copy` is set only for a catalogue playlist or a Discover album. With
    /// one, the origin is the container's whatever the slice's length: the
    /// LAST row of a playlist or an album is a one-row slice, and must not go
    /// down the single-song add path.
    ///
    /// `albumTitle` is set only for a Discover album (`catalogueAlbumTitle`):
    /// every branch that would add to the library without the album request's
    /// clean-up refuses instead.
    func playCatalogSlice(catalogIDs: [String], containerTitle: String, trackName: String,
                          trackArtist: String? = nil, read: RowsRead? = nil,
                          copy: DiscoverCopyRequest? = nil, albumTitle: String? = nil,
                          searchOrigin: Bool = false, nowRows: [MusicRow]? = nil) {
        let expecting = read.map { (epoch: routing.epoch, dataEpoch: $0.dataEpoch) }
        let origin = read.map { Self.origin(of: $0, singleTrack: copy == nil && catalogIDs.count == 1) }
        let keypressListenFence = listenSession?.refresh().fence
        actions.run("Play") {
            try self.route(.discoverTrackPlay, catalogIDs: catalogIDs, disableShuffle: true,
                       musicAppTitle: containerTitle,
                       bridgeToast: catalogIDs.count == 1
                           ? "Playing \(trackName) on \(companionShortName)."
                           : "Playing \(trackName) on \(companionShortName) — \(catalogIDs.count) tracks.",
                       expecting: expecting, origin: origin,
                       track: (title: trackName, artist: trackArtist), copy: copy,
                       albumTitle: albumTitle, searchOrigin: searchOrigin, nowRows: nowRows,
                       listenFence: keypressListenFence)
        }
    }

    /// C-MATRIX's row origins for Discover: a SpanDAC single track is a
    /// catalogue row; an album, playlist or play-from-here slice of more than
    /// one track is a container. A row read under MusicTUI's own data is
    /// `openData`, which the coordinator refuses once data is SpanDAC's.
    static func origin(of read: RowsRead, singleTrack: Bool) -> PlayOrigin {
        guard read.spandacData else { return .openData(resultNumber: nil) }
        return singleTrack ? .spandacCatalogue : .spandacDiscoverContainer
    }

    /// The one place a Discover play chooses its destination.
    ///
    /// Every branch is decided by the coordinator, so there is deliberately no
    /// read of the selection here: the coordinator reads both axes inside its
    /// own lock, which is what stops a switch that commits mid-action from
    /// driving the wrong player. Reading the selection and then acting is the
    /// race the coordinator exists to close.
    ///
    /// `expecting` is the read's stamp: checked inside the coordinator's
    /// boundary before any branch runs, so the lifecycle is never asked to
    /// play a list whose output or data source has moved (C-EPOCH).
    ///
    /// `track` is the single track's own title and artist, which the SpanDAC
    /// add path needs to find the row the add made; nil for a container.
    ///
    /// `albumTitle` set: a Discover album. `.shipped` refuses every play (N3).
    /// `.add` and `.addContainer` (Option B, B4): membership, then the
    /// planner; what he owns plays by identity inside the boundary; songs not
    /// in his library are added only with his yes (`consent`, or the prompt,
    /// which re-runs this play with the consent it minted), and the add and
    /// the wait run after the boundary, the play going back in under the
    /// reservation. No temporary playlist, and the legacy copy machinery is
    /// never reached. The SpanDAC-output branch is unchanged.
    ///
    /// `consent`: the prompt's [A] for exactly the songs it named.
    private func route(_ action: MusicTUIAction, catalogIDs: [String], disableShuffle: Bool,
                       musicAppTitle: String, bridgeToast: String,
                       expecting: (epoch: Int, dataEpoch: Int)?, origin: PlayOrigin?,
                       track: (title: String, artist: String?)? = nil,
                       copy: DiscoverCopyRequest? = nil, albumTitle: String? = nil,
                       searchOrigin: Bool = false, nowRows: [MusicRow]? = nil,
                       consent given: LibraryAddConsent? = nil, listenFence: Int? = nil) throws {
        let routing = self.routing
        let status = self.status
        // S1: while listening on this Mac, every play refuses; and a play
        // made under another session fence (one started, or came and went,
        // since the keypress) refuses too (B6), before anything else.
        if let listen = listenSession {
            let read = listen.refresh()
            if read.holds { throw ActionError(message: listenOutputTabRefusal) }
            if let listenFence, read.fence != listenFence { throw ActionError(message: listenChangedSinceLine) }
        }
        let player = self.cataloguePlayer
        let injectedOps = self.libraryOps
        let askConsent = self.libraryAddConsent
        func libraryOps() -> SpanDACLibraryAdding {
            injectedOps ?? routing.dataClient().libraryWrites()
        }
        // What the boundary decided, for the work after it: the label, the
        // kind, whether the route is on, and the reservation the branch took.
        // The prompt's fence is minted from THAT reservation after the
        // boundary (review B3, I1): a switch or any newer play between the
        // branch and the [A] replay's write supersedes the yes.
        var phaseA: (label: String, kind: PlaybackItemKind, routeOn: Bool, reservation: RoutingReservation)?
        // The [A] path re-runs this same play with the minted consent.
        let replay: (LibraryAddConsent) throws -> Void = { [weak self] consent in
            try self?.route(action, catalogIDs: catalogIDs, disableShuffle: disableShuffle,
                            musicAppTitle: musicAppTitle, bridgeToast: bridgeToast, expecting: expecting,
                            origin: origin, track: track, copy: copy, albumTitle: albumTitle,
                            searchOrigin: searchOrigin, nowRows: nowRows, consent: consent,
                            listenFence: listenFence)
        }
        do {
            // A search play routes as any Discover play (D4); `searchOrigin`
            // only names its surface for the planner below.
            // A replay of a prompted play is refused before admission when
            // another play was admitted since the prompt: admitting it would
            // itself supersede that newer play's reservation.
            try routing.perform(action, expecting: expecting,
                                expectingPlaySerial: given?.fence?.replayAfterPlaySerial,
                                origin: origin,
                musicApp: { path in
                    switch path {
                    case .shipped:
                        // MusicTUI's own data: every Discover play here would
                        // build a temporary playlist from catalogue ids, which
                        // adds its songs to the library and keeps them (N3,
                        // CH28). Refuses before anything else, albums too.
                        //
                        // DELIBERATE BOUNDARY (review I6, 2026-12-20): songs he
                        // already owns refuse here too; they are NOT routed
                        // through membership and the planner. On web data the
                        // only membership read is the web API's `relate=library`,
                        // which proves ownership with a LIBRARY id, not the
                        // persistent ID every Option B play goes by, and nothing
                        // on this path can resolve one to the other without a
                        // title match (never proof). Companion's data is the
                        // supported route. Pinned by DiscoverWebDataRefusalTests.
                        throw ActionError(message: Self.webDataPlayRefused(musicAppTitle))
                    case .add, .addContainer:
                        // Option B (B4): a Discover song, album, playlist or
                        // play-from-here slice with Companion's data, on any
                        // MusicTUI output. Membership first; what he owns
                        // plays by identity; what he doesn't is added only
                        // with his yes; no temporary playlist either way.
                        if path == .add {
                            // An album's LAST row carries its album request
                            // and takes `.addContainer`; this is a belt.
                            if let albumTitle { throw ActionError(message: Self.albumPlayRefused(albumTitle)) }
                            guard catalogIDs.count == 1, track != nil else {
                                throw ActionError(message: pickASpanDACOutput)
                            }
                        }
                        // Inside the boundary only what is cheap: the label, the
                        // kind, whether the Mac DAC route is on, and the
                        // reservation. Companion's capability and membership
                        // reads, the record and the check of what he owns run
                        // after it (review I1), so a slow read never holds
                        // the coordinator's lock.
                        let label = path == .add ? (track?.title ?? musicAppTitle) : musicAppTitle
                        let kind: PlaybackItemKind = path == .add ? .song
                            : (albumTitle != nil || copy?.kind == .albumContainer ? .album : .playlist)
                        phaseA = (label, kind, player.seams.route?.isOn() ?? false,
                                  try routing.reservationForThisBranch())
                    case .handoff, .stationURL:
                        throw ActionError(message: pickASpanDACOutput)
                    }
                },
                source: {
                    // The skip count is not shown here: the toast is today's.
                    let played = try BridgeMusicProvider(control: $0.control).playCatalogueRetainingToken(ids: catalogIDs)
                    // The rows behind the ids, with the reply's token: Now draws
                    // the cover, the album line and Up Next from them, as for the
                    // DJ's artist mix. Kept only when they are exactly the ids
                    // sent. SpanDAC drops songs it cannot queue without saying
                    // which, so a play that lost any keeps them unordered.
                    if let nowRows, nowRows.map(\.id) == catalogIDs {
                        routing.recordSpanDACPlay(nowRows, token: played.queueToken,
                                                  sentOrderUnreliable: played.skippedUnavailable > 0, catalogue: true)
                    }
                    status.post(bridgeToast)
                },
                unaffected: {})
        } catch let error as SourceAppError {
            // ActionRunner reduces anything that is not an ActionError to
            // "Play failed.", which would hide the 100-song bound and
            // "unresolvable" alike.
            throw ActionError(message: error.message)
        }
        // Outside the boundary from here on.
        guard let phaseA else { return }
        let ops = libraryOps()
        // Reads only here: what he owns plays by identity from any Companion
        // that serves the lookups. A WRITE needs library.consent_v1 too
        // (required since Phase 2), checked before the add below.
        guard ops.offersLibraryReads else { throw ActionError(message: updateSpanDACToPlayOnMusicTUI) }
        let membership = self.membershipSource ?? discoverLibraryMembership(ops: ops)
        let store = self.pendingAdds ?? routing.pendingLibraryAddsStore
        let pending: Set<String>
        do { pending = try store.unverifiedSubmittedIDs() } catch {
            throw ActionError(message: error.localizedDescription)
        }
        let decision = decideDiscoverMusicAppPlay(
            title: phaseA.label, ids: catalogIDs, statuses: membership.membership(of: catalogIDs),
            pending: pending, surface: searchOrigin ? .searchRow : .discoverRail, kind: phaseA.kind,
            output: phaseA.routeOn ? .macDACRoute : .musicAppAirPlay)
        // Nothing acts on reads made for a play that is no longer the current
        // one: a switch says so, a newer play speaks for itself.
        switch routing.reservationCheck(phaseA.reservation) {
        case .holds: break
        case .sourceChanged: throw ActionError(message: sourceChangedNothingPlayed)
        case .superseded: return
        }
        let context = DiscoverLibraryPlayContext(label: phaseA.label, rows: nowRows ?? [], ops: ops, store: store,
                                                 disableShuffle: disableShuffle)
        // The prompt's fence binds to the reservation the branch took, never
        // to the serial now (F1's caveat for review I1): a play admitted
        // since makes the yes stale rather than current.
        let fence = LibraryAddFence.routingForReplay(routing, reservation: phaseA.reservation)
        // Phase 2's [Enter]: from the capabilities the reads above already
        // fetched (no second status read).
        // B1: never with nothing playable to listen to.
        let listenOffered = listenSession != nil
            && (ops.advertisedCapabilities?.contains(listenMacCapability) ?? false)
            && catalogIDs.contains { validCatalogueSongID($0) != nil }
        switch decision {
        case .unavailable(let why):
            throw ActionError(message: why)
        case .cantCheck(let request):
            askForConsent(request, routeOn: phaseA.routeOn, fence: fence, listenOffered: listenOffered,
                          listenIDs: catalogIDs, listenFence: listenFence, title: musicAppTitle,
                          replay: replay)
        case .needsConsent(let plan, let request):
            // Gemini O2: with nothing else to offer, an older Companion is
            // refused before the prompt, not after [A].
            if given == nil, !listenOffered, !ops.consentValidated {
                throw ActionError(message: updateCompanionToAddFromHere)
            }
            guard let consent = given ?? askConsent?(request) else {
                askForConsent(request, routeOn: phaseA.routeOn, fence: fence, listenOffered: listenOffered,
                          listenIDs: catalogIDs, listenFence: listenFence, title: musicAppTitle,
                          replay: replay)
                return
            }
            // An older Companion is never sent a write from a play surface.
            guard ops.consentValidated else { throw ActionError(message: updateCompanionToAddFromHere) }
            // Exactly the songs he agreed to, under the fence he agreed under
            // (fewer is allowed: one that turned up owned is not added). The
            // consent's own reason when it refuses (review I3).
            if let refusal = consent.batchRefusal(.addSongs(plan.toAdd, storefront: plan.storefront)) {
                throw ActionError(message: refusal.localizedDescription)
            }
            startPhaseB(DiscoverLibraryPhaseB(plan: plan, consent: consent, context: context,
                                              reservation: phaseA.reservation))
        case .reconcile(let plan), .playOwned(let plan):
            // Read-only: what he owns, and what an earlier add sent, are
            // checked by identity (one batched read) and played; anything not
            // there yet is waited on.
            startPhaseB(DiscoverLibraryPhaseB(plan: plan, consent: nil, context: context,
                                              reservation: phaseA.reservation))
        }
    }

    // MARK: - Option B: the prompt, the add-and-verify, the play

    /// The consent prompt, on the shell. [A] re-runs the play with the
    /// consent the prompt minted; [Esc] adds nothing and plays nothing.
    private func askForConsent(_ request: LibraryAddConsentRequest, routeOn: Bool, fence: LibraryAddFence,
                               listenOffered: Bool = false, listenIDs: [String] = [], listenFence: Int? = nil,
                               title: String = "",
                               replay: @escaping (LibraryAddConsent) throws -> Void) {
        guard let center = promptCenter else {
            // No prompt to ask with (a test that set no seam): refuse, as
            // before the prompt existed. Nothing was added.
            status.post(libraryConsentRequiredLine(request), error: true, untilStateChange: true)
            return
        }
        let name = promptOutputName?(routeOn) ?? livePromptOutputName(routeOn: routeOn)
        let status = self.status
        let actions = self.actions
        let listen = listenOffered ? listenSession : nil
        // B1: [Enter] plays the ITEM: the play's own ordered catalogue ids,
        // repeats, owned and pending songs included, never the consent's
        // narrower set of songs to add. B6 / C-B3: and only under the session
        // fence read at the person's action, carried here.
        let ids = listenIDs
        let fenceAtAction = listenFence ?? listenSession?.refresh().fence
        let label = title.isEmpty ? request.title : title
        center.present(AddConsentPrompt(request: request, outputName: name, lossless: routeOn,
                                        listenOnMac: listen != nil),
                       fence: { fence },
                       onChoice: { [weak self] choice in
                           switch choice {
                           case .cancel:
                               status.post(addConsentCancelledLine)
                           case .add(let consent):
                               actions.run("Play") { try replay(consent) }
                           case .listen:
                               guard let listen else { return }
                               actions.run("Listen on this Mac") {
                                   try self?.startListening(listen, ids: ids, title: label,
                                                            expectingFence: fenceAtAction)
                               }
                           }
                       })
    }

    /// [Enter]: Companion's engine plays `ids` on this Mac, adding nothing.
    /// The line is the active one.
    private func startListening(_ listen: ListenSessionController, ids: [String], title: String,
                                expectingFence: Int?) throws {
        let outcome = try listen.start(ids: ids, startIndex: 0, title: title, expectingFence: expectingFence)
        let record: ListenSessionRecord
        switch outcome { case .started(let r, _): record = r }
        status.post(listenActiveLine(savedName: record.savedRoute.displayName, phase: record.phase, width: 200),
                    ttl: 6)
    }

    /// The output's name as the Output tab shows it: the DAC Companion
    /// reports on the route ("your DAC" when it names none); otherwise the
    /// AirPlay speakers Music plays to ("MusicTUI" when the read names none).
    private func livePromptOutputName(routeOn: Bool) -> String {
        if routeOn {
            return ((try? routing.dataClient().control.status())?.output?.name).flatMap { $0.isEmpty ? nil : $0 } ?? "your DAC"
        }
        return parseSelectedAirPlayNames(cataloguePlayer.seams.run(selectedAirPlayNamesScript())) ?? musicTUIOutputName
    }

    /// Starts the add (when consented), the wait and the check of what he
    /// owns on the library worker, OFF the action queue (review I1): a wait
    /// of up to two minutes never holds up Play, Pause, Skip, Output or Esc.
    /// The job stops at its next look once the play is superseded (another
    /// play, a switch) or a newer job starts; only the final play goes back
    /// on the action queue, in its turn, and re-enters under the reservation.
    ///
    /// Review round 2, I3: the job also stops once the person presses anything
    /// newer that starts, pauses, skips, jumps, shuffles or switches (the
    /// action runner's superseding actions, marked as of the action that
    /// started this play), so a wait never ends by playing over his Pause or
    /// Skip. Stopping is the supersession stop: no further add is sent, the
    /// next look is still read-only and recorded (adds already sent stay
    /// reconciled), and nothing plays or asks. Once stale, the job's progress
    /// and errors are not posted either; a data-source switch still says so.
    private func startPhaseB(_ b: DiscoverLibraryPhaseB) {
        let routing = self.routing
        let status = self.status
        let actions = self.actions
        let mark = actions.supersedingMark()
        libraryWorker.start { [weak self] job in
            /// Superseded by something newer: nothing more of this job speaks.
            let stale = {
                job.isCancelled || actions.isSuperseded(since: mark)
                    || routing.reservationCheck(b.reservation) == .superseded
            }
            let shouldStop = { stale() || routing.reservationCheck(b.reservation) != .holds }
            /// Whether an error may still be said: not once stale, except the
            /// switch's own sentence (an Output switch is itself a superseding
            /// action, and he should still hear why nothing played).
            let speaks = { !stale() || routing.reservationCheck(b.reservation) == .sourceChanged }
            do {
                try self?.runPhaseB(b, mark: mark, shouldStop: shouldStop)
            } catch let error as ActionError {
                if speaks() { status.post(error.message, error: true, untilStateChange: true) }
            } catch {
                if speaks() { status.post("Play failed.", error: true, untilStateChange: true) }
            }
        }
    }

    /// The add (when consented) and the wait, on the library worker, then the
    /// play back on the action queue, inside the boundary, under the
    /// reservation.
    private func runPhaseB(_ b: DiscoverLibraryPhaseB, mark: Int, shouldStop: @escaping () -> Bool) throws {
        let status = self.status
        let run = cataloguePlayer.seams.run
        let ops = b.context.ops
        let seams = LibraryAddVerifySeams(
            arrival: LibraryArrivalSeams(lookup: { try ops.lookup(catalogueIDs: $0) },
                                         verify: { try verifyLibraryAliasesBatch($0, timeout: $1, run: run) },
                                         clock: arrivalClock,
                                         // A superseded wait's progress is not posted (review round 2, I3).
                                         progress: { line in if !shouldStop() { status.post(line, ttl: 60) } },
                                         shouldStop: shouldStop),
            policy: arrivalPolicy)
        let outcome = try libraryAddAndVerify(b.plan, consent: b.consent, library: ops, store: b.context.store,
                                              seams: seams)
        switch outcome {
        case .refused(let why):
            throw ActionError(message: why)
        case .stopped(let sent, let total):
            try sayStopped(b, sent: sent, of: total)
        case .complete(let hexes):
            if shouldStop() { return try sayStopped(b, sent: 0, of: 0) }
            try onActionQueue(unlessSupersededSince: mark, shouldStop: shouldStop) {
                try self.playUnderReservation(b, hexByID: hexes)
            }
        case .completeRecordKept(let hexes, let why):
            // D2: the record could not be told; the songs play and it is said.
            if shouldStop() { return try sayStopped(b, sent: 0, of: 0) }
            try onActionQueue(unlessSupersededSince: mark, shouldStop: shouldStop) {
                try self.playUnderReservation(b, hexByID: hexes, note: libraryAddRecordKeptNote(why))
            }
        case .partial(let found, _):
            // A superseded play asks nothing (review I1).
            if shouldStop() { return try sayStopped(b, sent: 0, of: 0) }
            // Counted by playback places, as the playing line counts them
            // (review round 2, I5).
            let counts = arrivalPromptCounts(plan: b.plan, found: found)
            let total = counts.total
            let prompt = ArrivalPrompt(title: b.context.label, available: counts.available, total: total)
            let noneYet = "None of the songs of '\(b.context.label)' are in your library yet, so nothing played."
            let answer: (ArrivalChoice) throws -> Void = { [weak self] choice in
                guard let self else { return }
                switch choice {
                case .playAvailable:
                    guard !found.isEmpty else { throw ActionError(message: noneYet) }
                    // Checked again against Music now: the choice may come long
                    // after the last look (review round 2, I5). One batched,
                    // read-only check; only songs still there play.
                    let still: [String: String]
                    do {
                        still = try revalidatedPlayAvailable(found, verify: {
                            try verifyLibraryAliasesBatch($0, timeout: 10, run: run)
                        })
                    } catch {
                        throw ActionError(message: "\(libraryCheckUnreadable) Nothing played.")
                    }
                    guard !still.isEmpty else { throw ActionError(message: noneYet) }
                    try self.playUnderReservation(b, hexByID: still)
                case .checkAgain:
                    // Read-only: nothing is added again. Back on the worker, as
                    // a job of its own: "Check again" is his newer action, so it
                    // takes its own mark (review round 2, I3) rather than this
                    // job's, which that very action superseded.
                    self.startPhaseB(b.reconcileOnly())
                case .cancel:
                    status.post(arrivalCancelledLine(b.context.label))
                }
            }
            if let arrivalChoice {
                let choice = arrivalChoice(prompt)
                if choice == .playAvailable {
                    try onActionQueue(unlessSupersededSince: mark, shouldStop: shouldStop) { try answer(choice) }
                } else {
                    try answer(choice)
                }
            } else if let center = promptCenter {
                // Checked again right before it shows (review round 3, I1): a
                // Pause or Skip since the last check means no question at all.
                if shouldStop() { return try sayStopped(b, sent: 0, of: 0) }
                let actions = self.actions
                center.present(prompt, onChoice: { choice in actions.run("Play") { try answer(choice) } })
            } else {
                throw ActionError(message: "Only \(counts.available) of \(total) songs of '\(b.context.label)' are in your library so far, so nothing played.")
            }
        }
    }

    /// A play that stopped before it played: a switch says so; a newer play
    /// speaks for itself, so this one says only that it stopped part-way
    /// through its adds (an add that finished needs no word: the songs are
    /// his, as he agreed).
    private func sayStopped(_ b: DiscoverLibraryPhaseB, sent: Int, of total: Int) throws {
        if sent > 0, sent < total {
            status.post(libraryAddStoppedLine(b.context.label, sent: sent, of: total), error: true,
                        untilStateChange: true)
            return
        }
        if routing.reservationCheck(b.reservation) == .sourceChanged {
            throw ActionError(message: sourceChangedNothingPlayed)
        }
    }

    /// The final hand-off of a wait (review round 3, I1): queued only if no
    /// Pause, Skip, jump, shuffle, switch or newer play was pressed since the
    /// play's mark, checked atomically with the enqueue
    /// (`ActionRunner.run(_:unlessSupersededSince:_:)`). Otherwise nothing
    /// plays and nothing is said: the newer action speaks for itself.
    private func onActionQueue(unlessSupersededSince mark: Int, shouldStop: @escaping () -> Bool,
                               _ body: @escaping () throws -> Void) throws {
        if libraryWorker.isInline {
            if shouldStop() { return }
            return try body()
        }
        // Refused: something newer was pressed; it speaks for itself.
        _ = actions.run("Play", unlessSupersededSince: mark, body)
    }

    /// The final play, back inside the boundary: only while nothing has moved
    /// since the reservation (an output or data-source switch, or another
    /// play). The songs that were added stay either way.
    private func playUnderReservation(_ b: DiscoverLibraryPhaseB, hexByID: [String: String],
                                      note: String? = nil) throws {
        var thrown: Error?
        // Off the Mac DAC route the play runs under the output lock with the
        // listening record checked there (B6); on it, the route's own M3
        // checks the record under the lock.
        let offRoute = !(cataloguePlayer.seams.route?.isOn() ?? false)
        let check = try routing.whileReserved(b.reservation, holdingOutputLock: offRoute) {
            // Gemini O5: the route checked again inside, where a route turned
            // on since would take the lock this play already holds.
            if offRoute, self.cataloguePlayer.seams.route?.isOn() ?? false {
                thrown = ActionError(message: "The Mac DAC route changed; nothing played. Play it again.")
                return
            }
            do { try self.playVerified(b.plan, hexByID: hexByID, context: b.context, note: note) } catch { thrown = error }
        }
        if let thrown { throw thrown }
        switch check {
        case .holds: return
        case .sourceChanged: throw ActionError(message: sourceChangedNothingPlayed)
        // A later play won: it speaks for itself, and this one says nothing.
        case .superseded: return
        }
    }

    /// Plays the verified songs by identity: the Mac DAC route's player on the
    /// route, the app queue otherwise. No temporary playlist.
    ///
    /// Shuffle (D3, Anthony 2026-12-20, replacing review I5's decision): every
    /// Discover album or playlist play, whole (`p`) or from a chosen row,
    /// turns Music's shuffle off first (`disableShuffle`), so it is never
    /// scrambled by Music's shuffle; the queue is in container order either
    /// way.
    private func playVerified(_ plan: LibraryAddPlan, hexByID: [String: String],
                              context: DiscoverLibraryPlayContext, note: String? = nil) throws {
        let songs = discoverQueueSongs(orderedIDs: plan.orderedIDs, hexByID: hexByID, rows: context.rows)
        if context.disableShuffle, !songs.isEmpty {
            // Best effort, as the shipped script was: a refusal plays in order anyway.
            _ = cataloguePlayer.seams.run(discoverShuffleOffScript)
        }
        if let why = playVerifiedSongsOnMusicTUI(label: context.label, songs: songs, route: cataloguePlayer.seams.route,
                                                 queue: queuePlayer) {
            throw ActionError(message: why)
        }
        let line = discoverPlayingLine(context.label, playing: songs.count, of: plan.playableOccurrences,
                                       cantCheck: plan.cantCheck.count)
        if let note {
            // D2: a record that could not be told is said with the play.
            status.post(line + ". " + note, error: true, untilStateChange: true)
        } else {
            status.post(line)
        }
    }

    /// Enter on a station row. The same station op Radio's Enter reaches.
    ///
    /// On the MusicTUI output a station plays by its share URL. A row SpanDAC
    /// sent carries none, so with SpanDAC data it is looked up BY ID through
    /// the data provider first, off the input loop; no URL from that lookup
    /// refuses. Never by name, and never on another output. Every other path
    /// runs at once, as it ships: MusicTUI's own data needs the row's URL, and
    /// a SpanDAC output plays the station by id.
    private func playStationRow(_ item: DiscoverItem) {
        let read = railsRead
        let expecting = read.map { (epoch: routing.epoch, dataEpoch: $0.dataEpoch) }
        let origin = read.map { Self.origin(of: $0, singleTrack: true) }
        if item.url == nil, routing.selection == .consistent(data: .spandacMac, output: .musicApp) {
            lookUpThenPlayStation(item, expecting: expecting, origin: origin)
            return
        }
        do {
            try performStationPlay(item, url: item.url, expecting: expecting, origin: origin)
            status.post(stationPlayingLine(item.name, opener: self.opener))
        } catch let error as SourceAppError {
            status.post(error.message, error: true, untilStateChange: true)
        } catch let error as ActionError {
            status.post(error.message, error: true, untilStateChange: true)
        } catch {
            status.post("Could not play \(item.name).", error: true, untilStateChange: true)
        }
    }

    /// The lookup is a round trip, so it runs on the action queue. The lookup
    /// is a READ (the data axis, `choose`), and the play after it is stamped
    /// with the rows' read: a switch that lands while it is in flight plays
    /// nothing.
    private func lookUpThenPlayStation(_ item: DiscoverItem, expecting: (epoch: Int, dataEpoch: Int)?,
                                       origin: PlayOrigin?) {
        // No rows read means no stamp; the lookup's own choice gives one.
        let keypressEpoch = routing.epoch
        let routing = self.routing
        let opener = self.opener
        let status = self.status
        actions.run("Play") {
            let choice: ProviderChoice<StationProviding> = try routing.choose(.radioStationLookup,
                musicApp: { OpenMusicProvider(discover: nil, catalog: nil, opener: opener) },
                source: { BridgeMusicProvider(control: $0.control) })
            guard choice.provider.catalogueAvailable else { throw ActionError(message: pickASpanDACOutput) }
            let found: Station?
            do {
                found = try choice.provider.station(id: item.id)
            } catch {
                throw ActionError(message: Self.words(for: error) ?? "Could not look up \(item.name).")
            }
            guard let url = found?.url, stationPlayURL(url) != nil else {
                throw ActionError(message: pickASpanDACOutput)
            }
            do {
                try self.performStationPlay(item, url: url,
                                            expecting: expecting ?? (epoch: keypressEpoch, dataEpoch: choice.dataEpoch),
                                            origin: origin ?? Self.origin(of: RowsRead(choice), singleTrack: true))
            } catch let error as SourceAppError {
                throw ActionError(message: error.message)
            } catch is StationError {
                throw ActionError(message: "Could not play \(item.name).")
            }
            status.post(stationPlayingLine(item.name, opener: self.opener))
        }
    }

    /// One station play, routed on both axes. `url` is the row's own, or the
    /// one a lookup by id returned.
    private func performStationPlay(_ item: DiscoverItem, url: String?,
                                    expecting: (epoch: Int, dataEpoch: Int)?, origin: PlayOrigin?) throws {
        let opener = self.opener
        try routing.perform(.radioStationPlay, expecting: expecting, origin: origin,
            musicApp: { path in
                switch path {
                case .shipped:
                    // MusicTUI's own data: the share URL is how the MusicTUI
                    // output plays a station, so needing one is this branch's
                    // precondition, exactly as it ships.
                    guard let url = item.url else {
                        throw ActionError(message: "That station has no play URL.")
                    }
                    try playStation(Station(id: item.id, name: item.name, url: url,
                                            isLive: nil, artworkURL: item.artworkURL), via: opener)
                case .stationURL:
                    guard let url else { throw ActionError(message: pickASpanDACOutput) }
                    try playStation(Station(id: item.id, name: item.name, url: url,
                                            isLive: nil, artworkURL: item.artworkURL), via: opener)
                case .add, .addContainer, .handoff:
                    throw ActionError(message: pickASpanDACOutput)
                }
            },
            source: {
                // D2: the provider rethrows `SourceAppError` unchanged, so the
                // refusal reads as before. A SpanDAC output plays by id.
                try BridgeMusicProvider(control: $0.control)
                    .playStation(id: item.id, name: item.name, url: item.url)
            },
            unaffected: {})
    }

    // MARK: - Fetching

    static let signInToPlay = "Sign in to play Discover music (music auth setup)."

    /// Said when SpanDAC could not confirm a single track's add (CHOSEN
    /// wording, the container sentence's twin).
    static func addOutcomeUnknown(_ title: String) -> String {
        "Couldn't confirm \(companionShortName) added '\(title)'. Press Enter again to check."
    }
    static let signInToBrowse = "Sign in to see your Discover feed (music auth setup)."

    /// Which feed THIS read uses, asked of the coordinator rather than fixed at
    /// construction (step 3).
    ///
    /// **Only the CHOICE happens inside the lock; the round trip does not**, the
    /// same rule Radio's `/` search follows and for the same reason: a slow read
    /// held across the ordering lock would block a mode switch. A read can
    /// safely use the feed chosen a moment ago - the worst case is rails from
    /// the output you just left, and `r` re-reads them.
    ///
    /// **Call this OFF the main thread.** It waits behind any playback action in
    /// flight, and a 20-track Bridge queue holds the lock for about four seconds.
    ///
    /// No fallback in either direction: Bridge selected means Bridge is read,
    /// whether or not a web-service feed exists.
    ///
    /// Slice 3, Part 2 (P3): chosen through the provider seam. Music.app mode
    /// is `open`, the shipped feed wrapped; Bridge is `BridgeMusicProvider`.
    /// Discover keeps its documented tolerance of a result from the output
    /// just left (D3), so the choice's epoch is not checked here.
    ///
    /// **Routed by the DATA selection** (score: data route and output): with
    /// SpanDAC data the coordinator hands the Mac's own SpanDAC, whatever the
    /// output is; a blocked output reads MusicTUI's own data. The choice
    /// carries the stamp and selection a later play checks.
    private func chooseFeed(_ action: MusicTUIAction) throws -> ProviderChoice<DiscoverProviding> {
        let choice: ProviderChoice<DiscoverProviding> = try routing.choose(action,
            musicApp: { self.open },
            source: { BridgeMusicProvider(control: $0.control) })
        // MusicTUI's own data with no sign-in: the only state with no feed.
        guard choice.provider.feedAvailable else { throw ActionError(message: Self.signInToBrowse) }
        return choice
    }

    /// Music.app mode's provider: the feed this scene was given, wrapped (D4),
    /// so availability is still `feed != nil` and every read reaches it.
    /// Discover's station play keeps its shipped `musicApp` body, so no
    /// catalogue is needed here.
    private var open: OpenMusicProvider {
        OpenMusicProvider(discover: feed, catalog: nil, opener: opener)
    }

    /// A failure in words for the person, or nil for one that has none of its
    /// own. Bridge's refusals and the coordinator's are sentences; a web-service
    /// failure is not, and keeps the line it always had.
    private static func words(for error: Error) -> String? {
        if let error = error as? SourceAppError { return error.message }
        if let error = error as? ActionError { return error.message }
        if let error = error as? MusicProviderError { return error.errorDescription }
        return nil
    }

    /// `refresh` without the toast: the rows go, and the next tick reads the
    /// rails again from the data source now selected.
    private func reloadForANewDataSource() {
        // A search open now was read from the source just left: it goes, its
        // pending answer with it, and he is told to search again.
        if searchPane != nil {
            dropSearch()
            status.post(Self.searchDataSourceChanged)
        }
        loaded = false
        failed = false
        loadFailure = nil
        fetchStarted = false
        rails = []
        trackRows = []
        railsRead = nil
        tracksRead = nil
        abandonDrill()
        resetGenre()
        feedVersion += 1
        stack = [DiscoverFrameState(level: .root, cursor: DiscoverCursor())]
    }

    /// The drill in progress, if any, is left behind: its read is dropped
    /// when it lands, and a new drill may start at once.
    private func abandonDrill() {
        awaitedDrill = nil
        tracksInFlight = false
    }

    /// A new read of the sections serves the All-genres charts, so the genre
    /// goes back to All with them.
    private func resetGenre() {
        genres = []
        genre = nil
        shownGenre = nil
        allGenreCharts = []
        genreRequest += 1
    }

    private func refresh() {
        loaded = false
        failed = false
        loadFailure = nil
        fetchStarted = false
        abandonDrill()
        resetGenre()
        stack = [DiscoverFrameState(level: .root, cursor: DiscoverCursor())]
        status.post("Refreshing Discover\u{2026}")
    }

    // Internal, not private, so the feed binding is reachable from a test.
    func drillIn(_ item: DiscoverItem) {
        guard !tracksInFlight else { return }
        stack = pushLevel(stack, .tracks(item))
        trackRows = []
        // drillIn always refetches (no dedupe on re-entering the same
        // album), so re-opening it after Back would find a level key equal
        // to the one still cached — same item id, unchanged version — and
        // clampScroll() (which runs in render() before renderLeft's
        // trackRows.isEmpty guard) would compute against the previous
        // visit's rows.
        feedVersion += 1
        tracksInFlight = true
        drillToken += 1
        let token = drillToken
        awaitedDrill = (token, routing.dataEpoch, stack.count, item.id)
        DispatchQueue.global().async { [weak self] in
            guard let self else { return }
            var fetched: [DiscoverItem] = []
            var failure: String? = nil
            var read: RowsRead? = nil
            do {
                let choice = try self.chooseFeed(.discoverFeed)
                fetched = try choice.provider.containerTracks(for: item)
                read = RowsRead(choice)
            } catch {
                // This was `try?`, which turned every refusal into an empty list
                // that rendered as "No tracks." A web-service failure still does;
                // a failure with words of its own now keeps them.
                failure = Self.words(for: error)
            }
            self.inboxLock.lock()
            if token >= self.tracksInboxToken {
                self.tracksInboxToken = token
                self.tracksInbox = fetched
                self.tracksFailure = failure
                self.tracksReadInbox = read
            }
            self.inboxLock.unlock()
        }
    }

    func tick(snapshot: NowPlayingSnapshot) -> Bool {
        var changed = false

        // A change of data source since the rails were fetched: what is on
        // screen came from the source just left, so it goes and is read again
        // from the new one. Its rows could not play anyway (C-EPOCH).
        if fetchStarted, routing.dataEpoch != fetchDataEpoch {
            reloadForANewDataSource()
            changed = true
        }
        // The demand belongs to the view as it stands now (after the data-epoch
        // reload above), so it is validated before the pump can re-issue a
        // cover this view no longer shows (review, 2026-10-25).
        art.retainDemand(key: selection.flatMap { s in
            let a = panelArt(for: s); return a.template == nil ? nil : a.key
        })
        art.pump()   // cover retry / stale-slot deadlines, independent of painting

        if !fetchStarted {
            fetchStarted = true
            fetchDataEpoch = routing.dataEpoch
            fetchGeneration += 1
            let generation = fetchGeneration
            DispatchQueue.global().async { [weak self] in
                guard let self else { return }
                var fetched: [DiscoverRail] = []
                var failed = false
                var failure: String? = nil
                var read: RowsRead? = nil
                var provider: DiscoverProviding? = nil
                do {
                    let choice = try self.chooseFeed(.discoverFeed)
                    fetched = try choice.provider.discoverRails(limit: 30)
                    read = RowsRead(choice)
                    provider = choice.provider
                } catch {
                    failed = true
                    failure = Self.words(for: error)
                }
                self.inboxLock.lock()
                self.railsInbox = fetched
                self.railsFailed = failed
                self.railsFailure = failure
                self.railsReadInbox = read
                self.inboxLock.unlock()
                // The rails are posted first, so the curated five show at
                // once. Then the sections, from the SAME provider the rails
                // came from (so the same data source and read stamp): the
                // web service's within its one deadline, none from SpanDAC.
                guard let provider else { return }
                let sections = provider.discoverSections()
                self.inboxLock.lock()
                self.sectionsInbox = (generation, sections)
                self.inboxLock.unlock()
                // The genre row needs the charts it re-reads, so the genres
                // are asked for only when the sections served one.
                guard sections.contains(where: { $0.section?.isChart ?? false }) else { return }
                let genres = provider.discoverGenres()
                self.inboxLock.lock()
                // Newer only, as for the genre charts below.
                if (self.genresInbox?.generation ?? 0) <= generation {
                    self.genresInbox = (generation, genres)
                }
                self.inboxLock.unlock()
                self.inboxWritten?("genres")
            }
        }

        inboxLock.lock()
        let incomingRails = railsInbox
        let incomingFailed = railsFailed
        let incomingFailure = railsFailure
        let incomingRailsRead = railsReadInbox
        railsInbox = nil
        railsReadInbox = nil
        let incomingSections = sectionsInbox
        sectionsInbox = nil
        let incomingGenres = genresInbox
        genresInbox = nil
        let incomingGenreCharts = genreChartsInbox
        genreChartsInbox = nil
        let incomingTracks = tracksInbox
        let incomingTracksToken = tracksInboxToken
        let incomingTracksFailure = tracksFailure
        let incomingTracksRead = tracksReadInbox
        tracksInbox = nil
        tracksFailure = nil
        tracksReadInbox = nil
        let artLanded = artDirty
        artDirty = false
        let incomingSearch = searchInbox
        searchInbox = nil
        inboxLock.unlock()

        if let incomingSearch, applySearchAnswer(incomingSearch) { changed = true }

        if let incomingRails {
            rails = incomingRails
            railsRead = incomingRailsRead
            feedVersion += 1
            loaded = true
            failed = incomingFailed || incomingRails.isEmpty
            loadFailure = incomingFailure
            cursorIndex = min(cursorIndex, max(0, selectableDiscoverIndices(rows).count - 1))
            changed = true
        }
        // Sections append after the rails of the SAME fetch, and only to a
        // successful read (`railsRead` is set only then). Appending never
        // moves a row above them, so the cursor stays where it was.
        if let incomingSections, incomingSections.generation == fetchGeneration,
           loaded, railsRead != nil, !incomingSections.rails.isEmpty {
            rails = rails.filter { $0.section == nil } + incomingSections.rails
            allGenreCharts = incomingSections.rails.filter { $0.section?.isChart ?? false }
            feedVersion += 1
            failed = rails.isEmpty
            changed = true
        }
        // The genre row appears above the charts once the genres land. It is
        // selectable, so a cursor already in the charts would slip a row:
        // keep it on the row it was on, by what that row is.
        if let incomingGenres, incomingGenres.generation == fetchGeneration,
           loaded, railsRead != nil, !incomingGenres.genres.isEmpty {
            // By position, not by value: the same item can sit in a rail and
            // a chart. The row goes in at a known place, after every
            // selectable row of Apple's own rails; every row below it moves.
            let chartsStart = selectableDiscoverIndices(
                discoverRootRows(rails: resolvedDiscoverRails(rails).filter { $0.section == nil },
                                 genres: [], genre: nil)).count
            // The top level's own cursor, whichever level is showing (it is
            // the bottom of the stack, and popLevel never drops it).
            let shiftCursor = genres.isEmpty && stack[0].cursor.index >= chartsStart
            genres = incomingGenres.genres
            feedVersion += 1
            if shiftCursor {
                stack[0].cursor.index += 1
                if stack.count == 1 { clampScroll() }
            }
            changed = true
        }
        if let incomingGenreCharts, incomingGenreCharts.generation == fetchGeneration,
           incomingGenreCharts.request == genreRequest {
            if incomingGenreCharts.rails.isEmpty {
                // The charts on screen stay, and so the row goes back to
                // naming them; the line says what happened.
                genre = shownGenre
                feedVersion += 1
                status.post("No Top charts for \(incomingGenreCharts.genre.name) right now.", error: true)
            } else {
                replaceCharts(with: incomingGenreCharts.rails)
                shownGenre = incomingGenreCharts.genre
                status.post("Top charts for \(incomingGenreCharts.genre.name).")
            }
            changed = true
        }
        if incomingTracks != nil, !isAwaitedDrill(incomingTracksToken) {
            // A read from a drill left behind: dropped whole, rows and failure.
            // If it was the awaited one but its frame or data source has gone,
            // nothing else will clear the drill, so it is abandoned here.
            if awaitedDrill?.token == incomingTracksToken { abandonDrill() }
        } else if let incomingTracks {
            trackRows = incomingTracks
            tracksRead = incomingTracksRead
            feedVersion += 1
            tracksInFlight = false
            // A refusal to open goes where every other Discover refusal goes.
            if let incomingTracksFailure { status.post(incomingTracksFailure, error: true) }
            changed = true
        }
        if artLanded { changed = true }
        return changed
    }

    /// The read under `token` belongs to the drill on screen: the one awaited,
    /// in the frame it opened, under the data epoch it was opened with.
    private func isAwaitedDrill(_ token: Int) -> Bool {
        guard let awaited = awaitedDrill, awaited.token == token,
              stack.count == awaited.depth,
              case .tracks(let item) = current.level, item.id == awaited.itemID,
              routing.dataEpoch == awaited.dataEpoch else { return false }
        return true
    }

    // MARK: - Render

    func render(frame: ShellFrame, snapshot: NowPlayingSnapshot) -> String {
        lastBodyHeight = max(1, frame.bodyHeight - 2)
        // Re-derive the viewport every frame, not only on keypress: this ran
        // inline in the pre-stack renderer, so a resize was reflected on the
        // next paint. That was lost once when the clamp moved into
        // clampScroll() for uniformity across levels — lastBodyHeight updated
        // here, but nothing recomputed scroll from it until the next arrow
        // key, leaving a resized terminal showing a stale window. Calling it
        // here keeps that fix in place.
        if case .search = current.level, let pane = searchPane {
            return renderSearch(pane, frame: frame)
        }
        clampScroll()
        var out = ""
        for r in frame.bodyY..<(frame.bodyY + frame.bodyHeight) {
            out += ANSICode.moveTo(row: r, col: 1) + ANSICode.clearLine
        }
        let twoPane = discoverIsTwoPane(width: frame.width)
        let leftW = twoPane ? discoverLeftWidth(frameWidth: frame.width) : (frame.width - 6)
        out += renderLeft(frame: frame, width: leftW)
        if twoPane, let selection {
            out += renderPanel(frame: frame, x: leftW + 4, selection: selection)
        } else {
            art.dropDemand()   // no panel this frame, so no store cover is shown
        }
        if !(twoPane && selection != nil), let last = lastPlaced {
            // The panel isn't drawing this frame — a narrow resize dropped to
            // one pane, or `selection` is nil while a refresh is in flight
            // (reliably reachable: `r` on an art-bearing row is a routine
            // repro, not an edge case). Delete the stale placement rather
            // than leaving last frame's cover floating over content that no
            // longer describes it — the same cleanup NowPlayingScene's menu/
            // empty-state branches do.
            out += kittyDeleteEscape(id: last.id)
            lastPlaced = nil
        }
        return out
    }

    private var levelTitle: String {
        switch current.level {
        case .root:            return "Discover"
        case .rail(let rail):  return rail.title
        case .tracks(let it):  return it.name
        case .genres:          return "Genres"
        case .search:          return "Search"
        }
    }

    private func renderLeft(frame: ShellFrame, width: Int) -> String {
        var out = ""
        var y = frame.bodyY
        let bottom = frame.bodyY + frame.bodyHeight - 1

        out += ANSICode.moveTo(row: y, col: 3)
        out += "\(ANSICode.bold)\(ANSICode.cyan)\(truncText(levelTitle, to: width))\(ANSICode.reset)"
        y += 2

        // The web-service feed's absence means "sign in" only with MusicTUI's
        // own data. With SpanDAC data the rails come from SpanDAC on this Mac
        // and need no key, whatever the output, so this door used to hide a
        // working feed behind a sign-in line: found 2026-09-22 by DoD 6's
        // rename-away control, with `config.json` and `user-token` moved
        // aside. It follows the DATA selection, never the output.
        // An album the search opened needs none of the root feed.
        let fromSearch = current.searchOrigin
        if !fromSearch, feed == nil, routing.data != .spandacMac {
            out += ANSICode.moveTo(row: y, col: 3)
            return out + "\(ANSICode.dim)Sign in to see your Discover feed (music auth setup).\(ANSICode.reset)"
        }
        if !fromSearch, !loaded {
            out += ANSICode.moveTo(row: y, col: 3)
            return out + "\(ANSICode.dim)Loading\u{2026}\(ANSICode.reset)"
        }
        if !fromSearch, failed || rails.isEmpty {
            out += ANSICode.moveTo(row: y, col: 3)
            // A failure with words of its own says them. No automatic fallback
            // means the person has to be able to read WHY.
            if let loadFailure {
                let why = loadFailure.hasSuffix(".") ? String(loadFailure.dropLast()) : loadFailure
                return out + "\(ANSICode.dim)\u{2717} \(why). r to retry.\(ANSICode.reset)"
            }
            return out + "\(ANSICode.dim)No recommendations right now. r to retry.\(ANSICode.reset)"
        }
        if case .tracks = current.level, trackRows.isEmpty {
            out += ANSICode.moveTo(row: y, col: 3)
            return out + "\(ANSICode.dim)\(tracksInFlight ? "Loading\u{2026}" : "No tracks.")\(ANSICode.reset)"
        }

        let all = rows
        let selectable = selectableDiscoverIndices(all)
        let cursorRow = cursorIndex < selectable.count ? selectable[cursorIndex] : 0

        for idx in scroll..<all.count {
            guard y <= bottom else { break }
            out += ANSICode.moveTo(row: y, col: 3)
            switch all[idx] {
            case .header(let title):
                out += "\(ANSICode.bold)\(ANSICode.cyan)\(truncText(title, to: width))\(ANSICode.reset)"
            case .item(let item):
                out += renderRow(item, selected: idx == cursorRow, width: width)
            case .viewAll(let rail):
                let label = "View all \(rail.items.count)"
                let text = idx == cursorRow
                    ? "\(ANSICode.inverse)\(label)\(ANSICode.reset)"
                    : "\(ANSICode.dim)\(label)\(ANSICode.reset)"
                out += "    " + text
            case .genre(let genre):
                let label = "Genre: \(genre?.name ?? "All genres") \u{203A}"
                out += idx == cursorRow
                    ? "    \(ANSICode.inverse)\(label)\(ANSICode.reset)"
                    : "    \(ANSICode.brightWhite)\(label)\(ANSICode.reset)"
            case .genreChoice(let choice):
                let marker = choice == genre ? "\(ANSICode.lime)\u{2022}\(ANSICode.reset)" : " "
                let name = truncText(choice?.name ?? "All genres", to: max(1, width - 4))
                out += "  \(marker) " + (idx == cursorRow
                    ? "\(ANSICode.inverse)\(name)\(ANSICode.reset)"
                    : "\(ANSICode.brightWhite)\(name)\(ANSICode.reset)")
            }
            y += 1
        }
        return out
    }

    /// The 40-column title cap is gone: the name column now grows with the pane,
    /// which is what reclaimed 48% of a 150-column screen.
    private func renderRow(_ item: DiscoverItem, selected: Bool, width: Int) -> String {
        // Only stations play from Discover, so only stations carry the play marker.
        // A marker on a row that cannot play is a promise the tab cannot keep.
        let marker = item.kind == .station ? "\(ANSICode.lime)\u{25B6}\(ANSICode.reset)" : " "
        let (nameW, subW) = discoverRowColumns(width: width, hasSubtitle: item.subtitle != nil)
        let name = truncText(item.name, to: nameW)
        let padded = name + String(repeating: " ", count: max(0, nameW - name.count))
        let nameStr = selected
            ? "\(ANSICode.inverse)\(padded)\(ANSICode.reset)"
            : "\(ANSICode.brightWhite)\(padded)\(ANSICode.reset)"
        let sub = item.subtitle.map {
            " \(ANSICode.dim)\(truncText($0, to: subW))\(ANSICode.reset)"
        } ?? ""
        return "  \(marker) \(nameStr)\(sub)"
    }

    /// The panel cover for `selection`: its store key and artwork template (nil:
    /// the gradient). One definition for the panel and the tick's demand check.
    private func panelArt(for selection: DiscoverSelection) -> (key: String, template: String?) {
        switch selection {
        case .item(let item):    return (item.id, item.artworkURL)
        case .viewAll(let rail): return (rail.id, rail.items.first?.artworkURL)
        case .genre(let g), .genreChoice(let g): return ("genre:\(g?.id ?? "all")", nil)
        }
    }

    private func renderPanel(frame: ShellFrame, x: Int, selection: DiscoverSelection) -> String {
        var out = ""
        var y = frame.bodyY + 2
        let bottom = frame.bodyY + frame.bodyHeight - 1
        let w = max(10, frame.width - x - 1)

        // Reuses the shared hero ladder: kitty pixels -> chafa half-blocks ->
        // mono blocks -> gradient identicon. ArtworkStore fetches on its own
        // serial queue and signals via onReady; nothing here blocks.
        //
        // Two rules carried over from the 3.6.0 transmit-once bug: never gate
        // the transmit escape to once per id (ArtworkStore.block already
        // doesn't — revisiting a cover then renders nothing at all), and
        // ALWAYS call renderArtHero below, even when this selection has no
        // artwork URL or the geometry is degenerate. Skipping the call
        // entirely on a nil URL would leave the PREVIOUS selection's
        // placement floating over this item's text — the same class of bug
        // as render()'s twoPane/selection branch above. The `.none` case
        // inside renderArtHero is what deletes that stale placement.
        let (artKey, artTemplate) = panelArt(for: selection)
        // Compose the text BEFORE sizing the cover, so the hero is measured
        // against the rows genuinely left rather than a guessed reserve, and so
        // the array measured here is the one drawn below. Was `min(24, w)` by
        // `min(12, ...)`: a fixed box that ignored the pane it sat in, which
        // showed as a small cover beside full-width text on any wide terminal.
        let textLines = discoverPanelLines(selection: selection, width: w)
        let (gw, gh) = discoverHeroBox(panelWidth: w, frameWidth: frame.width,
                                       availableRows: max(0, bottom - y + 1),
                                       textRows: textLines.count)
        art.dropDemand()   // the ask below, if this view has a store cover, re-sets it
        var artBlock: ArtBlock? = nil
        if let artTemplate {
            artBlock = art.block(key: artKey,
                                 url: ArtworkStore.resolveURL(artTemplate, width: 300, height: 300),
                                 // Degenerate geometry skips the kitty path — same guard
                                 // LibraryScene/RadioScene use: PNG conversion doesn't
                                 // depend on gw/gh, so without this it would still return
                                 // .kitty and place a zero-row image.
                                 width: gw, height: gh,
                                 kitty: kittyEnabled && gw > 0 && gh > 0) { [weak self] in
                guard let self else { return }
                self.inboxLock.lock(); self.artDirty = true; self.inboxLock.unlock()
            }
        }
        let (afterArtY, placed) = renderArtHero(artBlock: artBlock,
                                                gradientSeedText: artKey,
                                                gw: gw, gh: gh, x: x, y: y,
                                                cellW: frame.cellW, cellH: frame.cellH,
                                                lastPlaced: lastPlaced, into: &out)
        y = afterArtY + 1
        lastPlaced = placed

        // The description and everything else wrap beneath the cover, from the
        // same array that sized it. The bottom guard stays: a pane too short for
        // its own text clips the tail rather than drawing past the body.
        for text in textLines {
            guard y <= bottom else { break }
            out += ANSICode.moveTo(row: y, col: x) + text
            y += 1
        }
        return out
    }
}

// MARK: - Catalogue search host

// Discover hosts the catalogue search pane (catalogue-search score S5, r2
// items 1, 2, 3, 6, 7). The pane owns the box, the rows, the cursors and the
// request ids; this glue does its reads (off the input loop, through
// `routing.choose(.catalogSearch, …)`, by the DATA selection) and its plays
// (Discover's own, each marked as a search play so the coordinator refuses it
// on the MusicTUI output). It lives in this file because Swift's `private` is
// file-scoped.
extension DiscoverScene: CatalogueSearchHost {

    func cataloguePane(_ pane: CatalogueSearchPane, emit intent: CatalogueSearchIntent, requestID: Int) {
        guard pane === searchPane else { return }
        switch intent {
        case .search(let term):
            readCatalogue(requestID: requestID) {
                .results(try $0.browseCatalogue(term: term, limit: Self.searchLimit))
            }
        case .openArtist(let artist):
            readCatalogue(requestID: requestID) {
                .albums(try $0.artistAlbums(artistID: artist.id, limit: Self.artistAlbumsLimit))
            }
        case .openAlbum(let hit):
            guard let item = Self.discoverItem(for: hit) else { return }
            // Discover's own drill (and its drill token); the frame it opens
            // is marked, so a play from its tracks is a search play too.
            let depth = stack.count
            drillIn(item)
            if stack.count > depth { current.searchOrigin = true }
            searchIntentAction = .redraw
        case .playAlbum(let hit):
            guard let item = Self.discoverItem(for: hit) else { return }
            playAllFromRail(item, read: searchReadOnScreen, searchOrigin: true)
            searchIntentAction = .push(.nowPlaying)
        case .playSong(let hit):
            guard let item = Self.discoverItem(for: hit) else { return }
            searchIntentAction = playRailSong(item, read: searchReadOnScreen, searchOrigin: true,
                                              nowRows: Self.nowRows(forSearchSong: hit))
        case .close:
            closeSearch()
            searchIntentAction = .redraw
        }
    }

    /// The read the rows on screen came from: the artist's albums while that
    /// level shows, else the results.
    private var searchReadOnScreen: RowsRead? {
        searchPane?.model.artist != nil ? searchAlbumsRead : searchResultsRead
    }

    /// `/` from any level. With a search already in the stack (an album it
    /// opened is on top), it goes back to that search and reopens its box.
    private func openSearch() -> SceneAction {
        if let at = stack.firstIndex(where: { $0.level == .search }), let pane = searchPane {
            if case .tracks = current.level {
                trackRows = []
                abandonDrill()
            }
            stack = Array(stack.prefix(at + 1))
            _ = pane.handle(.char("/"))
            return .redraw
        }
        if case .tracks(let item) = current.level {
            trackListUnderSearch = (item, trackRows, tracksRead, tracksInFlight)
            if tracksInFlight { abandonDrill() }
        }
        stack = pushLevel(stack, .search)
        searchSession += 1
        searchPane = CatalogueSearchPane(host: self)
        return .redraw
    }

    /// The pane's own close: back to the level `/` was pressed on.
    private func closeSearch() {
        if let at = stack.firstIndex(where: { $0.level == .search }), at > 0 {
            stack = Array(stack.prefix(at))
        }
        let under = trackListUnderSearch
        dropSearch()
        restoreTrackList(under)
    }

    /// Back on the level a pane was opened from: a track list it covered comes
    /// back as it was, or is read again when its read was left behind.
    private func restoreTrackList(_ under: TrackListUnder?) {
        guard let under, case .tracks(let item) = current.level, item.id == under.item.id else { return }
        if under.reread {
            // Its read was left behind: open it again, from the same level.
            stack = popLevel(stack)
            drillIn(item)
        } else {
            trackRows = under.rows
            tracksRead = under.read
            feedVersion += 1
        }
    }

    /// The pane, its reads and any answer still in the slot go.
    private func dropSearch() {
        searchSession += 1
        searchPane = nil
        trackListUnderSearch = nil
        searchResultsRead = nil
        searchAlbumsRead = nil
        inboxLock.lock(); searchInbox = nil; inboxLock.unlock()
    }

    /// One search or artist-albums read, off the input loop. The choice is
    /// made inside the coordinator's lock and the round trip outside it, as
    /// for every Discover read. MusicTUI's own data has no catalogue search
    /// here: nothing is read and the pane says why.
    private func readCatalogue(requestID: Int, _ read: @escaping (CatalogueBrowsing) throws -> SearchAnswer) {
        let fallbackEpoch = routing.dataEpoch
        let session = searchSession
        let routing = self.routing
        DispatchQueue.global().async { [weak self] in
            guard let self else { return }
            var dataEpoch = fallbackEpoch
            var rowsRead: RowsRead?
            let answer: SearchAnswer
            do {
                let choice: ProviderChoice<CatalogueBrowsing?> = try routing.choose(.catalogSearch,
                    musicApp: { nil },
                    source: { BridgeMusicProvider(control: $0.control) })
                dataEpoch = choice.dataEpoch
                if let provider = choice.provider {
                    answer = try read(provider)
                    rowsRead = RowsRead(choice)
                } else {
                    answer = .failure(Self.searchNeedsSpanDAC)
                }
            } catch {
                answer = .failure(Self.words(for: error) ?? "Couldn't search Apple Music.")
            }
            self.inboxLock.lock()
            if let held = self.searchInbox, (held.session, held.requestID) > (session, requestID) {
                // A newer read already holds the slot: this one is dropped.
            } else {
                self.searchInbox = (session, requestID, dataEpoch, rowsRead, answer)
            }
            self.inboxLock.unlock()
            self.inboxWritten?("search")
        }
    }

    /// tick(): an answer reaches the pane only while the search it was asked
    /// in is the one open and its data source is still the selected one; the
    /// pane drops an id it is not waiting on. True when the screen changed.
    private func applySearchAnswer(_ incoming: SearchInboxEntry) -> Bool {
        guard let pane = searchPane, incoming.session == searchSession,
              incoming.dataEpoch == routing.dataEpoch else { return false }
        switch incoming.answer {
        case .results(let results):
            guard pane.didReceive(results: results, requestID: incoming.requestID) else { return false }
            searchResultsRead = incoming.read
            return true
        case .albums(let albums):
            guard pane.didReceive(albums: albums, requestID: incoming.requestID) else { return false }
            searchAlbumsRead = incoming.read
            return true
        case .failure(let message):
            return pane.didFail(message, requestID: incoming.requestID)
        }
    }

    /// The search level: the pane alone, no art panel (his "too busy"), and
    /// any cover still placed is deleted. On MusicTUI's own data the empty
    /// note line says why search will not work here.
    private func renderSearch(_ pane: CatalogueSearchPane, frame: ShellFrame) -> String {
        var out = pane.render(frame: frame)
        if routing.data != .spandacMac, pane.model.note == nil, frame.bodyHeight > 1 {
            out += ANSICode.moveTo(row: frame.bodyY + 1, col: 2)
                + "\(ANSICode.dim)\(truncText(Self.searchNeedsSpanDAC, to: max(1, frame.width - 2)))\(ANSICode.reset)"
        }
        art.dropDemand()
        if let last = lastPlaced {
            out += kittyDeleteEscape(id: last.id)
            lastPlaced = nil
        }
        return out
    }
}
