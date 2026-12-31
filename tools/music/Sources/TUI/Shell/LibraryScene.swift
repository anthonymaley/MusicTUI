// tools/music/Sources/TUI/Shell/LibraryScene.swift
// The Library tab. Albums (three-zone: rail + hero + track preview), Songs (flat
// filterable list), and Artists (flat list → drill into the artist's albums,
// which reuse the album three-zone render) are all wired end to end.
// All navigation is delegated to the pure `libraryReduce`; the scene owns only
// view state (scroll, filter) and executes the emitted LibraryAction off-thread.
import Foundation

/// Normalize an artist name for cross-list matching (album.artist ↔ artist.name).
/// Lowercase, then split on the full `Character.isWhitespace` class and rejoin,
/// which trims the edges and collapses internal runs in one step. Still a
/// deliberately shallow heuristic; compilation credits ("Various Artists") and
/// "feat." strings can still miss, which is why the album-artists filter is
/// opt-in and defaults off.
///
/// It used to lowercase and trim only, so "A  Tribe  Called  Quest" kept its
/// double spaces and did not match the single-spaced form. The consequence is
/// specific: internal spacing differences made the artist-list row miss the
/// album-credit tier set, hiding that artist from a filtered tier. It never
/// grouped or merged artist rows, and still does not. Measured 2026-09-02
/// (axis 1 of three); corrected 2026-09-03 alongside the whitespace class.
func normalizeArtist(_ s: String) -> String {
    s.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
}

/// Which track-count tier the Artists list is filtered to. `a` cycles All → 12"/EP
/// → Albums. Tiers are by an album's IN-LIBRARY track count: a lone playlist track
/// is a 1-track stub (in neither tier); 2–5 tracks reads as a 12"/EP; 6+ as a full
/// album. An artist qualifies for a tier by having ≥1 album in it, so an artist
/// with both a 12" and an LP appears in both filtered views.
enum ArtistFilterMode: Equatable {
    case all, epOr12, albums
    var next: ArtistFilterMode {
        switch self {
        case .all: return .epOr12
        case .epOr12: return .albums
        case .albums: return .all
        }
    }
    var label: String {
        switch self {
        case .all: return "All"
        case .epOr12: return "12\"/EP"
        case .albums: return "Albums"
        }
    }
    /// The album track-count range this tier scopes the drilled album list to
    /// (nil = All → no scoping). Same boundaries as the artist-list membership,
    /// so drilling into an artist shows only the albums that put them in the tier.
    var trackRange: ClosedRange<Int>? {
        switch self {
        case .all: return nil
        case .epOr12: return 2...5
        case .albums: return 6...Int.max
        }
    }
}

/// The visible artist rows for the Artists list, as indices into `artists`. The `/`
/// text filter always applies; when `albumArtistNames` is non-nil the artist must
/// also be in that set (the active tier's artists) — nil is the All tier (no album
/// filter). `albumArtistNames` is expected already-normalized (the scene builds it
/// via `normalizeArtist`). Pure, so it's unit-tested without standing up a scene.
func filteredArtistIndices(artists: [LibraryArtist], albumArtistNames: Set<String>?,
                           filter: String) -> [Int] {
    let q = filter.lowercased()
    return (0..<artists.count).filter { i in
        let name = artists[i].name
        if let set = albumArtistNames, !set.contains(normalizeArtist(name)) { return false }
        if !q.isEmpty, !name.lowercased().contains(q) { return false }
        return true
    }
}

/// The set of artists with a library album whose in-library track count is in
/// `minTracks...maxTracks`. Apple makes a 1-track "album" stub for a loose playlist
/// song, so `minTracks: 2` drops those stubs; a `maxTracks` bound splits 12"/EPs
/// (2–5) from full albums (6+). `LibraryAlbum.trackCount` is the library count (a
/// stub reads as 1). Names normalized to match the artist list. Pure → unit-tested.
func albumArtistSet(from albums: [LibraryAlbum], minTracks: Int = 2,
                    maxTracks: Int = .max) -> Set<String> {
    var set = Set<String>()
    for al in albums where al.trackCount >= minTracks && al.trackCount <= maxTracks {
        set.insert(normalizeArtist(al.artist))
    }
    return set
}

/// Visible album rows as indices into `albums`. `trackRange` (non-nil only in the
/// Artists-drill tier views) scopes to albums whose track count is in range so a
/// drill matches the tier it came from; the `/` text filter (name + artist
/// substring) always applies. Pure → unit-tested.
func filteredAlbumIndices(albums: [LibraryAlbum], trackRange: ClosedRange<Int>?,
                          filter: String) -> [Int] {
    let q = filter.lowercased()
    return (0..<albums.count).filter { i in
        let a = albums[i]
        if let r = trackRange, !r.contains(a.trackCount) { return false }
        if !q.isEmpty, !"\(a.name) \(a.artist)".lowercased().contains(q) { return false }
        return true
    }
}

/// What `p`/`s` on a SpanDAC Artists row plays (ruling 2026-10-27 15:04: an artist
/// plays exactly the albums listed under them): the artist's albums, scoped to the
/// tier on screen exactly as the drill-in scopes them, in the order listed, each
/// album's tracks in album order.
///
/// The reads are checked against one SpanDAC process as far as the protocol allows:
/// the album list's `library_instance` and core generation, each album at that
/// generation, and the album list read again afterwards unchanged, so a SpanDAC
/// that restarted and reused the generation number during the reads is caught.
/// Not caught: a restart after that last read and before the queue is sent, which
/// `slice.queue` cannot be bound against without a SpanDAC change (Codex 13; a
/// residual alongside the absent `list_rev`). A SpanDAC that sends no instance
/// answers a different generation for this list (before 0.3.7) and is asked to
/// update rather than misread. `stillCurrent` is checked before each read, so a
/// source change stops the reads. Anything else refuses the whole play rather
/// than playing part of the list. Pure apart from the closures → unit-tested.
func listedArtistAlbumRows(albums: MusicList, trackRange: ClosedRange<Int>?, name: String,
                           stillCurrent: () -> Bool, readTracks: (String) throws -> MusicList,
                           rereadAlbums: () throws -> MusicList) throws -> [MusicRow] {
    guard let instance = albums.libraryInstance else {
        throw ActionError(message: "Playing an artist needs a newer \(companionName). Update \(companionName), then try again.")
    }
    let changed = ActionError(message: "\(companionName)'s library changed while '\(name)' was being read, so nothing played. Try again.")
    let listed = albums.rows.map { LibraryAlbum(id: $0.id, name: $0.title, artist: $0.artist, trackCount: $0.trackCount ?? 0) }
    var rows: [MusicRow] = []
    for i in filteredAlbumIndices(albums: listed, trackRange: trackRange, filter: "") {
        guard stillCurrent() else { throw ActionError(message: sourceChangedNothingPlayed) }
        let list = try readTracks(listed[i].id)
        guard list.generation == albums.generation else { throw changed }
        rows += list.rows
    }
    guard stillCurrent() else { throw ActionError(message: sourceChangedNothingPlayed) }
    let again = try rereadAlbums()
    guard again.libraryInstance == instance, again.generation == albums.generation,
          again.rows.map(\.id) == albums.rows.map(\.id) else { throw changed }
    return rows
}

/// The albums the Artists list's Uploaded header holds, as indices into `albums`,
/// sorted by artist then title: those whose track count is 0. SpanDAC (MusicKit)
/// reports 0 for some of a person's own copies (Loveless, Garage Flower), so the
/// 12"/EP and Albums tiers, which count tracks, hide them and their artists; the
/// header gives them a home. Pure → unit-tested.
func uploadedAlbumIndices(albums: [LibraryAlbum]) -> [Int] {
    filteredAlbumIndices(albums: albums, trackRange: 0...0, filter: "").sorted { a, b in
        let x = albums[a], y = albums[b]
        let ax = normalizeArtist(x.artist), ay = normalizeArtist(y.artist)
        if ax != ay { return ax < ay }
        let tx = x.name.lowercased(), ty = y.name.lowercased()
        return tx != ty ? tx < ty : a < b
    }
}

/// Whether the Artists list carries the Uploaded header at all: only in a
/// filtered tier (All already lists every artist), only for SpanDAC's album rows
/// (Music.app's counts are its own library's), and only once those have loaded.
func showsUploadedHeader(tier: ArtistFilterMode, albumsFromSpanDAC: Bool, albumsLoaded: Bool) -> Bool {
    tier != .all && albumsFromSpanDAC && albumsLoaded
}

/// One row of the Artists list: an artist (index into `artists`), the Uploaded
/// header, or one of its albums (index into `albums`).
enum ArtistListRow: Equatable {
    case artist(Int)
    case uploadedHeader(count: Int)
    case uploadedAlbum(Int)
}

/// What an Artists-list row IS, whatever index it sits at: the cursor and Back
/// follow it across a re-read or a drill. Typed, because SpanDAC promises no
/// disjointness between an artist's id string and an album's.
enum ArtistRowIdentity: Equatable {
    case artist(String)
    case uploadedHeader
    case uploadedAlbum(String)
}

/// The Artists list's rows: the visible artists, then, when `showUploaded`, the
/// Uploaded header at the bottom with its albums (`uploaded`, already sorted)
/// under it when `expanded`. The header counts every uploaded album. The `/`
/// filter matches an album as the album lists do (title + artist substring):
/// with a filter, the header shows only if one of its albums matches, and the
/// matches show under it whether or not it is expanded. No uploaded albums, no
/// header. Pure → unit-tested.
func artistListRows(artistIndices: [Int], albums: [LibraryAlbum], uploaded: [Int],
                    showUploaded: Bool, expanded: Bool, filter: String) -> [ArtistListRow] {
    var rows = artistIndices.map(ArtistListRow.artist)
    guard showUploaded, !uploaded.isEmpty else { return rows }
    let q = filter.lowercased()
    let shown = q.isEmpty ? uploaded
        : uploaded.filter { "\(albums[$0].name) \(albums[$0].artist)".lowercased().contains(q) }
    guard !shown.isEmpty else { return rows }
    rows.append(.uploadedHeader(count: uploaded.count))
    if expanded || !q.isEmpty { rows += shown.map(ArtistListRow.uploadedAlbum) }
    return rows
}

final class LibraryScene: Scene {
    let id: SceneID = .library
    let tabTitle = "Library"
    var capturesAllInput: Bool { capturing }
    var footerHint: String {
        if capturing { return "type to filter  Enter Apply  Esc Clear" }
        // `/` is a no-op at the tracks level, so drop it from the hint there.
        if isTracksLevel { return "[ ] View  Enter Play  \u{2190} Back  p Play  s Shuffle" }
        // Enter plays a song directly (no drill-in), unlike album/artist "Open".
        if isSongList { return "[ ] View  Enter Play  / Filter  p Play  s Shuffle" }
        // The Artists list carries the tier filter; show the active tier.
        if isArtistList {
            return "[ ] View  Enter Open  / Filter  a View: \(artistFilter.label)  p Play  s Shuffle"
        }
        return "[ ] View  Enter Open  / Filter  m Mark  p Play  s Shuffle"
    }

    private let backend: AppleScriptBackend
    private let routing: RoutingCoordinator
    private let sources: LibraryDataSources
    private let appQueue: AppQueueStore
    private let status: StatusStore
    private let actions: ActionRunner

    /// Albums, songs and artists are three views of ONE bulk read, so the
    /// in-flight guard and the retry budget live here once. Per-list budgets
    /// would be nine reads of a failing Music.app.
    private let loads = LibraryLoadCoordinator()
    /// Mirrored out of `loads` in tick so render and input read plain Bools and
    /// never touch the coordinator's lock.
    private var readFailed = false
    private var retriesExhausted = false

    private var nav = LibraryNav.initial
    private var albums: [LibraryAlbum] = [] {
        didSet { uploadedOrder = uploadedAlbumIndices(albums: albums) }
    }
    /// The Artists list's Uploaded albums (`uploadedAlbumIndices`), kept with
    /// `albums` so render and input never re-sort them.
    private var uploadedOrder: [Int] = []
    /// Whether the Artists list's Uploaded header is open. Kept across a drill
    /// into one of its albums, so Back lands on the row that was opened.
    private var uploadedExpanded = false
    private var albumsLoaded = false
    private var albumsFetchStarted = false
    // Songs load lazily the first time the Songs sub-view is shown (unlike albums,
    // which load in init). songsFetchStarted gates the one-shot kick in tick so a
    // slow fetch isn't re-launched every frame.
    private var songs: [LibrarySong] = []
    private var songsLoaded = false
    private var songsFetchStarted = false
    // D7: which library each list's rows ACTUALLY came from, set when its load
    // picks its branch — not which output happens to be selected at the moment
    // it paints. `nil` means "hasn't loaded under any output yet", which is the
    // only state a provenance mismatch can never fire on (there is nothing yet
    // to be wrong about). `tick`'s provenance check (D7 item 4) resets a list
    // whose recorded source differs from the live one.
    private var songsSource: ListSource? = nil
    private var albumsSource: ListSource? = nil
    private var artistsSource: ListSource? = nil
    /// Whether the Songs list is Bridge's, computed from `songsSource` so every
    /// existing read site (render, retry, `tabShowsTwoLibraries`) needed no
    /// change when D7 added the source record.
    private var songsFromBridge: Bool { songsSource == .bridge }
    /// Bumped by a provenance reset (D7 item 4) or a manual Bridge retry.
    /// Every inbox post for a list carries the epoch its load started under;
    /// a post whose epoch has moved on by the time `tick` drains it is
    /// dropped under `inboxLock`, so rows from an abandoned load — Bridge's
    /// walk, or Music.app's shared read — can never land after the list has
    /// already reloaded from the other backend.
    private var songsWalkEpoch = 0
    private var albumsSourceEpoch = 0
    private var artistsSourceEpoch = 0
    private var bridgeSongTotal: Int? = nil
    /// Bridge is preparing its library. Not a failure and not an empty list:
    /// the list says so and the walk keeps asking.
    private var bridgeWarming = false
    /// Bridge's own words for a failed library read, or nil for the AppleScript
    /// path's generic message.
    private var bridgeFailure: String? = nil

    /// The Songs rows, for tests. The list is private; nothing but the scene
    /// writes it.
    var songsForTest: [LibrarySong] { songs }
    // Artists load lazily the first time the Artists sub-view is shown (same
    // one-shot pattern as Songs). artistAlbums is the drilled-in album list for
    // one artist, refetched each time an artist is opened.
    private var artists: [LibraryArtist] = []
    private var artistsLoaded = false
    private var artistsFetchStarted = false
    private var artistAlbums: [LibraryAlbum] = []
    private var artistAlbumsLoaded = false
    /// Bridge's own sentence for a failed artist-albums drill-in (C3 item 4),
    /// shown by the empty rail instead of "Loading albums…" or "(no albums)".
    private var artistAlbumsFailure: String? = nil

    // D1/C2: Albums and Artists from Bridge, each its own BridgeListFeed —
    // shared walk-and-inbox discipline (BridgeListFeed.swift) rather than two
    // more hand-rolled copies of loadSongsFromBridge. `lazy` so the closures
    // are built once, on first Bridge-mode use, and reused for the scene's
    // lifetime; `reset()` (not a fresh instance) is how a provenance switch
    // clears one out.
    private lazy var albumsFeed: BridgeListFeed<LibraryAlbum> = {
        let sleep = warmUpSleep
        return BridgeListFeed<LibraryAlbum>(
            fetch: { [weak self] cursor, limit in
                guard let self, let provider = self.makeProvider() else {
                    throw MusicProviderError.unavailable("\(companionName) is not the selected output")
                }
                return try provider.libraryAlbums(cursor: cursor, limit: limit)
            },
            map: { LibraryAlbum(id: $0.id, name: $0.title, artist: $0.artist, trackCount: $0.trackCount ?? 0) },
            sleep: sleep,
            reasksStale: true)
    }()
    private lazy var artistsFeed: BridgeListFeed<LibraryArtist> = {
        let sleep = warmUpSleep
        return BridgeListFeed<LibraryArtist>(
            fetch: { [weak self] cursor, limit in
                guard let self, let provider = self.makeProvider() else {
                    throw MusicProviderError.unavailable("\(companionName) is not the selected output")
                }
                return try provider.libraryArtists(cursor: cursor, limit: limit)
            },
            map: { LibraryArtist(id: $0.id, name: $0.title) },
            sleep: sleep,
            reasksStale: true)
    }()
    private var bridgeAlbumTotal: Int? = nil
    private var bridgeArtistTotal: Int? = nil
    private var bridgeAlbumsFailure: String? = nil
    private var bridgeArtistsFailure: String? = nil
    private var bridgeAlbumsWarming = false
    private var bridgeArtistsWarming = false
    private var bridgeAlbumsStalePending = false
    private var bridgeArtistsStalePending = false
    private var bridgeAlbumsSnapshotStale = false
    private var bridgeArtistsSnapshotStale = false
    /// Per-list Music.app read outcome (I1): distinguishes whether THIS list's own
    /// current attempt failed from a prior failure on a different list, and prevents
    /// another list's scheduled retry from reopening an in-flight read.
    private var albumsMusicAppReadFailed = false
    private var artistsMusicAppReadFailed = false
    private var songsMusicAppReadFailed = false

    // C3: an album's tracks and an artist's songs/albums, read from Bridge by
    // id rather than the `(title, artist, album)` AppleScript join. Keyed like
    // `trackCache` but kept separate from it so a Bridge failure never looks
    // like a cached Music.app miss, and cleared whenever a provenance switch
    // clears the Music.app caches (D7).
    private var bridgeTracks: [String: [MusicRow]] = [:]
    /// The `list_rev` of the read each `bridgeTracks` entry came from, when
    /// SpanDAC sent one. A whole-album play sends it back with the start row.
    private var bridgeTrackRevs: [String: String] = [:]
    private var bridgeTrackFailures: [String: String] = [:]
    /// One album's landed tracks OR its failure sentence, posted under
    /// `inboxLock` from `previewQueue` (or a detached thread — see
    /// `kickTrackFetch`'s Bridge branch) and drained in `tick`, same
    /// discipline as `previewInbox`. Not `Result<[MusicRow], String>`: a
    /// plain `String` failure does not conform to `Error`, and this outcome
    /// is never thrown, only pattern-matched.
    private enum BridgeTracksOutcome {
        case success([MusicRow], listRev: String?, flagged: Bool)
        case failure(String)
    }
    /// Which rail's provenance epoch governs a given track fetch: the Albums
    /// root rail (`albumsSourceEpoch`) or an artist's albums rail
    /// (`artistsSourceEpoch`) — the same distinction `currentAlbumSource`
    /// draws by `nav.subView`. Captured at KICK time alongside the epoch
    /// itself, so a fetch that outlives a provenance switch is dropped even
    /// if the same album id is reopened afterward under the new output.
    private enum AlbumRailEpochSource { case albums, artists }
    private var bridgeTracksInbox:
        [(albumID: String, epochSource: AlbumRailEpochSource, epoch: Int, result: BridgeTracksOutcome,
          job: BridgeTrackJob?)] = []

    // Bridge tracks preview: one read in flight, latest wins, Enter first.
    //
    // SpanDAC serves MusicKit album-membership reads one at a time (4 at once
    // took 5.8 s each against 1.5 s for one; measured 2026-10-19), so a read per
    // focused album made scrolling past N albums queue N reads and an Enter
    // wait behind all of them. Now the preview only reads an album the cursor
    // has RESTED on (`bridgePreviewRest`), through ONE serial queue, and a
    // queued read whose album is no longer the wanted one is dropped when it
    // reaches the front. An Enter (`kickTrackFetch(explicit: true)`) reuses the
    // read in flight for its album or takes a queued one over and sends it on
    // its own thread, so it is never behind a stale preview read the client
    // can still stop (one already out cannot be cancelled in SpanDAC).
    static let bridgePreviewRest: TimeInterval = 0.25
    /// Main thread only: the album the cursor is on and since when.
    private var bridgePreviewRestOn: (id: String, since: Date)? = nil
    private let bridgePreviewQueue = DispatchQueue(label: "music.library.bridge-preview")
    private struct BridgePreviewWant: Equatable {
        let albumID: String
        let source: AlbumRailEpochSource
        let epoch: Int
    }
    /// What the preview wants read right now (nil: nothing), under `inboxLock`.
    private var bridgePreviewWanted: BridgePreviewWant? = nil
    /// Albums whose queued preview read was dropped unsent (under `inboxLock`),
    /// drained in tick so `previewInFlight` is cleared and the album can be
    /// previewed again if the cursor comes back.
    private var bridgeTracksDropped: [(albumID: String, job: BridgeTrackJob)] = []
    /// One per kicked Bridge album read, main thread only; its state decides
    /// who sends the read (the preview queue or an Enter).
    private var bridgeTrackJobs: [String: BridgeTrackJob] = [:]

    private final class BridgeTrackJob {
        enum State { case queued, running, dropped }
        private let lock = NSLock()
        private var state: State = .queued
        var current: State { lock.lock(); defer { lock.unlock() }; return state }
        /// The preview queue reached it: send it, unless it is no longer wanted.
        func startFromQueue(wanted: Bool) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard state == .queued else { return false }
            state = wanted ? .running : .dropped
            return wanted
        }
        /// An Enter wants it now: true when the caller must send it (it was
        /// still queued, or dropped), false when a read for it is already out.
        func takeOver() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard state != .running else { return false }
            state = .running
            return true
        }
    }
    /// Albums whose CACHED tracks came back flagged stale/refreshing (main
    /// thread only). One of them is asked for again only while it is the album
    /// the person is looking at (`syncTracksReask`).
    private var bridgeTracksStale: Set<String> = []
    /// Re-ask state, all under `inboxLock`. `tracksReaskToken` is bumped
    /// whenever the focused/drilled album changes, the sub-view changes, or a
    /// provenance switch lands, which ends every worker holding an older token
    /// at its next check: at most ONE album polls at a time (a worker per
    /// visited album would leave a 600 s poller behind each one scrolled
    /// past). `tracksReaskRunning` is the token of the live worker, if any;
    /// `tracksReaskGaveUp` holds albums whose bound ran out or whose probe
    /// failed, so a focus change does not restart a spent budget forever.
    /// `lastTickAt` is the heartbeat: `tick` runs only while this tab shows.
    private var tracksReaskToken = 0
    private var tracksReaskRunning: Int? = nil
    private var tracksReaskGaveUp: Set<String> = []
    private var lastTickAt: Date = .distantPast
    private static let tabLiveWindow: TimeInterval = 3
    /// What `tracksReaskToken` was last bumped for (main thread only).
    private var tracksReaskFocus: String? = nil
    /// The artist whose albums are open, as the tick last saw it (main thread only).
    private var artistAlbumsReaskWanted: String? = nil
    /// The artist-albums analogue of the tracks re-ask state, under `inboxLock`:
    /// the artist whose SHOWN rows are flagged, the token of the live worker,
    /// and the artist whose attempt is spent (bound out or a read failed while
    /// that artist stayed current), which does not restart. A worker ended by
    /// the heartbeat, a back-out or a switch is none of those: it resumes.
    private var artistAlbumsStaleFor: String? = nil
    private var artistAlbumsReaskRunning: Int? = nil
    private var artistAlbumsSpentFor: String? = nil
    /// Bumped (under `inboxLock`) each time an artist's albums are opened, so a
    /// re-ask for the artist the person left stops asking.
    private var artistAlbumsReaskToken = 0

    // Album-artists tier filter (`a` on the Artists list cycles All → 12"/EP →
    // Albums). The two sets are the normalized artist names in each tier, built in
    // tick as album pages stream in (so the filter refines live while albums load)
    // and seeded from the SWR cache on first activation. Session-local.
    private var artistFilter: ArtistFilterMode = .all
    private var epArtists: Set<String> = []      // artists with a 2–5 track album (12"/EP)
    private var albumArtists: Set<String> = []   // artists with a 6+ track album
    private var filter = ""
    private var capturing = false
    private var railScroll = 0
    private var snapToPlayingPending = false
    /// Deferred cross-tab jump from Now Playing (`a` Artist / `b` Album).
    /// Resolved inside `tick` only when relevant list state changes (I5),
    /// and cancelled immediately on manual Library actions or tab departure.
    private var pendingJump: LibraryJumpTarget? = nil
    private var pendingJumpNeedsCheck = false
    var jumpToasts: JumpToastTracker = JumpToastTracker()

    /// Cursor position and read-only state accessors, for tests.
    var navCursorForTest: Int { nav.cursor }
    var navForTest: LibraryNav { nav }
    var artistFilterForTest: ArtistFilterMode { artistFilter }
    var pendingJumpForTest: LibraryJumpTarget? { pendingJump }
    var albumsLoadedForTest: Bool { albumsLoaded && !bridgeAlbumsStalePending && !bridgeAlbumsSnapshotStale }
    var artistsLoadedForTest: Bool { artistsLoaded && !bridgeArtistsStalePending && !bridgeArtistsSnapshotStale }
    var artistAlbumsCountForTest: Int { artistAlbums.count }
    var drilledTracksCountForTest: Int {
        guard case .tracks(let id, _, _) = nav.current else { return 0 }
        return trackCache[id]?.count ?? 0
    }
    /// The `r` retry of the Bridge songs list, for tests that press it without a tick.
    func retryBridgeSongsForTest() { retryBridgeSongs() }
    /// Fired when a re-ask (`LibraryReask.run`) of any list returns, whichever
    /// way it ended, so a test waits for the end of the work rather than a
    /// duration. Set before the list is kicked; nil in production.
    var reaskFinishedForTest: (() -> Void)?
    /// The cached track titles per album, for tests.
    var trackCacheForTest: [String: [String]] { trackCache }
    /// The Music.app cover cache and the in-flight marks of both preview kinds, for tests.
    var coverCacheForTest: [String: LibraryCover?] { coverCache }
    var previewInFlightForTest: Set<String> { previewInFlight }
    var coverInFlightForTest: Set<String> { coverInFlight }
    var artistAlbumsForTest: [LibraryAlbum] { artistAlbums }
    var artistAlbumsFailureForTest: String? { artistAlbumsFailure }
    /// Fired when an artist's FIRST albums read thread ends, posted or dropped.
    var artistAlbumsReadFinishedForTest: (() -> Void)?

    /// Which of artists / albums / songs is showing, for tests.
    var subViewForTest: LibrarySubView { nav.subView }
    /// The drill level the scene is at, for tests.
    var levelForTest: LibraryLevel { nav.current }
    /// The Albums list's own feed and its automatic re-read's retry record, for tests:
    /// no key in this scene asks for a person's refresh of Albums, so a test stands in
    /// for one by calling `albumsFeed.refresh` the way `PlaylistsScene`'s `r` does.
    var albumsFeedForTest: BridgeListFeed<LibraryAlbum> { albumsFeed }
    var albumsRereadForTest: LibraryCoverFetcher.ListReread { albumsReread }
    /// The Artists list's feed and its refresh watch's re-read record, for tests.
    var artistsFeedForTest: BridgeListFeed<LibraryArtist> { artistsFeed }
    var artistsRereadForTest: LibraryCoverFetcher.ListReread { artistsReread }
    /// The id of the row under the cursor, for tests.
    var selectionIDForTest: String? { selectionUnderCursor()?.id }
    /// Stand-ins for an automatic re-read landing under a drill: they assign the
    /// parent list exactly as the tick's drain does, with no cursor repair.
    func replaceAlbumsForTest(_ rows: [LibraryAlbum]) { albums = rows }
    func replaceArtistsForTest(_ rows: [LibraryArtist]) { artists = rows }
    func replaceArtistAlbumsForTest(_ rows: [LibraryAlbum]) { artistAlbums = rows; artistAlbumsLoaded = true }
    private var trackScroll = 0
    /// One entry per drilled level, parallel to `nav.returnCursors`: what Back
    /// puts on screen again (the scroll, and the id when the cursor index was
    /// into a filtered list).
    /// `artistRow` is set for a drill from the Artists list, which mixes artist and
    /// album rows, so the row is found again by kind as well as id.
    private struct DrillReturn { let id: String?; var artistRow: ArtistRowIdentity? = nil; let scroll: Int; let filtered: Bool }
    private var drillReturns: [DrillReturn] = []

    // One track cache keyed by album id, shared by the right-pane preview (album
    // level) and the drilled-in tracks level. Because render always reads the
    // FOCUSED album's cache — never a stale in-flight result — the wrong-album
    // race can't happen, and Enter is instant when the preview already landed.
    // trackCache / previewInFlight are main-thread-only (tick + handle); the
    // background fetch posts to previewInbox under inboxLock and tick drains it
    // (same inbox+NSLock discipline as SpeakersScene / PlaylistsScene).
    private var trackCache: [String: [String]] = [:]
    private var previewInFlight: Set<String> = []
    private let previewQueue = DispatchQueue(label: "music.library.preview")

    // Cover ladder cache, same main-thread-only / inbox-under-inboxLock
    // discipline as the track preview above: coverCache/coverInFlight are
    // touched only from tick/handle, coverInbox is appended to under
    // inboxLock from previewQueue and drained in tick. A double-optional
    // entry (nil value) records a tried-and-missed album so it isn't
    // re-scanned every frame (same negative-cache intent as ArtworkStore's
    // `failed` and the Now tab's restAttempted). The ladder runs on
    // previewQueue, not its own queue, so at most one AppleScript scan of
    // the library is in flight for previews and covers together, and a fast
    // scroll can't pile persistent-ID scans onto Music.
    private var coverCache: [String: LibraryCover?] = [:]
    private var coverInFlight: Set<String> = []
    private var coverInbox: [(id: String, cover: LibraryCover?, generation: Int)] = []
    /// Music.app preview/cover scheduling state (see `takeNextAppleJob`), all
    /// under `inboxLock`. `appleGeneration` is bumped by every provenance
    /// reset, so a job or result from before it is dropped rather than landing
    /// in the new library's caches.
    private var appleTrackJobs: [AppleTrackJob] = []
    private var appleCoverJobs: [(albumID: String, generation: Int)] = []
    private var appleDropped: [(kind: AppleDroppedKind, albumID: String, generation: Int)] = []
    private var appleWantedPreview: String? = nil
    private var appleWantedCover: String? = nil
    private var appleGeneration = 0
    /// Main thread only: the Music.app album the cursor is on and since when.
    /// The decorative preview and cover start only once it has RESTED there for
    /// `bridgePreviewRest`, the same interval the SpanDAC preview waits; an
    /// explicit Enter never waits (`kickTrackFetch(explicit: true)`, and the
    /// tracks level's cover).
    private var appleRestOn: (id: String, since: Date)? = nil

    private let inboxLock = NSLock()
    // The three lists come from one bulk read and arrive as a single page each;
    // the inbox/drain shape is kept from when they were paginated. Nothing here
    // paginates any more. The background read appends to `*Pending` under
    // inboxLock; tick drains
    // and appends to the main list, and `*Done` flips `*Loaded` once the walk
    // finishes (so an empty library shows "(no …)" instead of a stuck "Loading …").
    // A single-optional inbox — like artistAlbums/preview below — can't express
    // "first page here, more coming", which is exactly what progressive render needs.
    private var pendingReadFailed: Bool? = nil   // read outcome, drained in tick
    private var pendingExhausted = false
    private var retryScheduled = false           // exactly one shared retry chain
    private var restartRequested = false         // drained in tick -> one new load
    private var albumsPending: [LibraryAlbum] = []
    private var albumsDone = false
    private var albumsDoneFailed = false
    private var songsPending: [LibrarySong] = []
    private var songsDone = false
    private var songsDoneFailed = false
    // The Bridge songs walk's three extra signals, all drained in tick under
    // inboxLock like every other inbox here.
    //   * songsResetPending — a stale generation restarted the walk, so every row
    //     already collected for this list (inbox AND drained) is from an
    //     observation that no longer exists and must go. Set under the SAME lock
    //     acquisition that clears songsPending, so no page can straddle it.
    //   * songsTotalPending — Bridge's row count for the observation this list
    //     came from, so the header can say 15,646 before it has them all.
    //   * bridgeFailurePending — Bridge's own sentence for a failed read, so the
    //     unreadable message is Bridge's and not a generic Music.app one.
    private var songsResetPending = false
    private var songsTotalPending: Int? = nil
    private var bridgeFailurePending: String? = nil
    /// A restart happened: the rows ON SCREEN are from an observation that no
    /// longer exists, but they stay visible until the new generation's first
    /// page arrives. A list that blanked itself here would flicker to empty on
    /// every background refresh, which is the opposite of what
    /// stale-while-revalidate is for.
    private var songsAwaitingReplacement = false
    /// Set with that first new page, under the same lock acquisition: this
    /// drain REPLACES the list rather than appending to it, so the two
    /// generations are never on screen together.
    private var songsReplacePending = false
    /// That replacement is a stale-snapshot re-ask's whole list, so the cursor
    /// follows the selected song by id (see tick).
    private var songsReplaceIsReask = false
    /// Bridge said "not ready yet". Drained like the rest so render never reads
    /// it off the walk's thread.
    private var bridgeWarmingPending = false
    /// This list's OWN in-flight guard. The shared `LibraryLoadCoordinator`
    /// serialises Music.app's bulk reads; a Bridge walk contends for none of
    /// them, so it is kept out of that budget entirely and guarded here.
    private var bridgeWalkInFlight = false
    /// Bumped each time a Bridge songs walk starts. A stale-snapshot re-ask
    /// (`LibraryReask`) holds the token of the walk it followed and stops as
    /// soon as a newer walk (`r`) has started, so two never feed the list.
    private var bridgeSongsWalkToken = 0
    /// The rows a SpanDAC songs walk delivered, by id, under `inboxLock`, so a
    /// song played on the MusicTUI output reaches the hand-off as the row
    /// SpanDAC gave, not one rebuilt from the list's display fields.
    private var bridgeSongRowsByID: [String: MusicRow] = [:]
    private var artistsPending: [LibraryArtist] = []
    private var artistsDone = false
    private var artistsDoneFailed = false
    // Tagged with the requested artistID (a since-abandoned artist's slow
    // fetch is dropped in tick, last-writer-wins) AND the `artistsSourceEpoch`
    // captured when the fetch was KICKED (a since-abandoned OUTPUT's slow
    // fetch is dropped too, even if the person has reopened the SAME artist
    // under the new output by the time it lands — an id match alone cannot
    // tell "the same artist, still on this output" apart from "the same
    // artist id, now on the other library", and Bridge's and Music.app's id
    // spaces are not guaranteed disjoint by anything checked here).
    private var artistAlbumsInbox: (artistID: String, epoch: Int, albums: [LibraryAlbum], flagged: Bool,
                                    generation: Int?, instance: String?)? = nil
    /// C3 item 4: a failed Bridge artist-albums read, tagged like
    /// `artistAlbumsInbox` so a stale failure for an abandoned artist OR an
    /// abandoned output is dropped rather than overwriting the current
    /// state.
    private var pendingArtistAlbumsFailure: (artistID: String, epoch: Int, sentence: String)? = nil
    private var previewInbox: [(id: String, tracks: [String], generation: Int)] = []

    // Real hero covers: the artwork ladder (embedded, then REST, then the
    // gradient, see coverCache above and kickCoverFetch below) resolves one
    // LibraryCover per focused album; ArtworkStore then owns that cover's
    // fetch/cache/render exactly as it does for Playlists/Radio. onReady sets
    // artDirty under inboxLock (same discipline as the streaming inboxes) and
    // tick drains it into `changed` so the swap paints on the next frame.
    private let artwork: ArtworkStore
    private var artDirty = false
    // SpanDAC's top-level Albums covers: the generation and library instance of
    // the list drain whose rows are APPLIED to `albums` (they change only when
    // those rows do; either nil means no artwork may be asked), and the
    // fetcher's `landed` last seen, so a landing repaints.
    private var bridgeAlbumsGeneration: Int?
    private var bridgeAlbumsInstance: String?
    // The same pair for the open artist's albums: the generation and instance of
    // the read whose rows are APPLIED to `artistAlbums`. SpanDAC answers the rows'
    // core generation, the one `slice.libraryArtwork` is keyed to. Cleared when an
    // artist is opened (the list is read again on every open) and on a provenance
    // reset; nil means no artwork may be asked for those rows.
    private var bridgeArtistAlbumsGeneration: Int?
    private var bridgeArtistAlbumsInstance: String?
    /// What the open artist's list has already been read again for, as for Albums.
    private var artistAlbumsReread = LibraryCoverFetcher.ListReread()
    private var lastCoverLanded = 0
    /// What the Albums list has already been read again for: a stale-generation
    /// refusal or a SpanDAC restart (once per read that succeeds, and a bounded,
    /// delayed retry for one that fails; see `ListReread`).
    private var albumsReread = LibraryCoverFetcher.ListReread()
    /// What SpanDAC's Artists list has already been read again for: one
    /// `slice.status` checkpoint per read that succeeds, and a bounded, delayed
    /// retry for one that fails (`ListReread`). See `watchArtistsRefresh`.
    private var artistsReread = LibraryCoverFetcher.ListReread()
    /// The Artists list's refresh watch, main thread only: whether it was on at
    /// the last tick, the latest checkpoint seen and not yet dropped, when the
    /// next status read is due (nil: now), the status reads that failed in a row,
    /// and a SpanDAC whose status names no process (nothing to watch: no-op).
    private var artistsWatching = false
    private var artistsCheckpoint: LibraryCoverFetcher.ListReread.Reason? = nil
    private var artistsStatusDueAt: Date? = nil
    private var artistsStatusFailures = 0
    private var artistsStatusUnsupported = false
    /// The watch's status read, under `inboxLock`: one in flight at a time, its
    /// reply posted only under the serial (and Artists epoch) it was asked under.
    /// The serial moves whenever the watch stops, starts or is reset, so a reply
    /// from before that is dropped, and the in-flight mark is cleared by the read
    /// itself whatever became of its reply.
    private var artistsStatusSerial = 0
    private var artistsStatusInFlight = false
    private var artistsStatusInbox: ArtistsStatusRead? = nil
    /// Which start of the SpanDAC Artists walk is the current one, under
    /// `inboxLock`: bumped by each start, a reset and a failure's `r`, so a start
    /// still waiting on its status read does nothing once it is not the current one.
    private var artistsWalkToken = 0
    /// How long a walk's start waits for the status read before it, at most.
    private static let artistsBaselineWait: TimeInterval = 0.25
    private enum ArtistsStatusRead {
        case observed(LibraryCoverFetcher.ListReread.Reason)
        case unsupported
        case failed
    }
    /// Between status reads while the watch is on, and the most a failing read
    /// backs off to.
    private static let artistsStatusInterval: TimeInterval = 5
    private static let artistsStatusBackoffCap: TimeInterval = 60
    /// Fired when a watch status read's thread ends, posted or dropped.
    var artistsStatusReadFinishedForTest: (() -> Void)?
    /// Whether a watch status read is out, for tests.
    var artistsStatusReadInFlightForTest: Bool { inboxLock.lock(); defer { inboxLock.unlock() }; return artistsStatusInFlight }
    private let kittyEnabled: Bool
    // Placement-dedup (render-thread-only, per design doc Feature 2 §3): the
    // last kitty placement this scene emitted, so an unchanged frame emits
    // nothing (the placement persists on screen across text repaints) and a
    // changed one deletes the old placement before drawing the new one.
    private var lastPlaced: (id: UInt32, row: Int, col: Int, cols: Int, rows: Int)? = nil

    /// Seams for the collection reads, so a test can prove the routing binding
    /// without `swift test` running AppleScript against the user's Music.app.
    /// Live by default: no call site passes them.
    private let resolveAlbum: (AppleScriptBackend, String, String) -> AlbumResolution
    private let resolveArtist: (AppleScriptBackend, String, ClosedRange<Int>?) -> AlbumResolution

    /// Where the lists' rows come from, asked FRESH at each load and each play
    /// so a mid-session switch of data source is honoured.
    ///
    /// Non-nil means SpanDAC is MusicTUI's data source: the rows are SpanDAC
    /// on this Mac's own MusicKit library, whichever output is selected, and a
    /// row plays by the id SpanDAC gave it ("two modes, two libraries",
    /// Anthony 2026-09-23). Nil means MusicTUI's own data and the AppleScript
    /// path below, unchanged. The default returns nil, so nothing that does
    /// not ask for a provider gets one. The shell's is `spanDACDataProvider`.
    private let makeProvider: () -> MusicDataProvider?

    /// How a SpanDAC library row plays on the MusicTUI output (C-HANDOFF):
    /// `RoutingCoordinator.perform` names that path, and this runs it. The
    /// shell passes the refusing stub until owned songs play by persistent ID.
    private let handoff: MusicTUIHandoff

    /// `routing.dataEpoch` as of this scene's last provenance check: a switch
    /// of data source moves it, and every list loaded before it resets.
    private var provenanceDataEpoch: Int

    /// How the Bridge walk waits out a "not ready yet". A seam for the same
    /// reason `resolveAlbum` is one: the bounded-retry rule is worth a test, and
    /// a test should not pay seconds of real wall clock to prove it.
    private let warmUpSleep: (TimeInterval) -> Void
    /// The clock the tab-is-live heartbeat reads; a seam so a test can "leave
    /// the tab" without waiting.
    private let now: () -> Date
    /// The terminal width the three-zone layout test reads in `tick`; a seam so
    /// a test does not depend on the width of the terminal it happens to run in.
    private let screenWidth: () -> Int

    /// The tier filter's SWR cache (`rememberArtistTiers` / `cachedArtistTiers`),
    /// Music.app's own — never fed from Bridge rows (see the `a` handler and
    /// the walk-done branch in `tick`). Injectable so a test proves its own
    /// behaviour against a temp directory instead of the real
    /// `~/.config/music/artist-tiers.json`; the real cache by default, so
    /// production is unchanged.
    private let resultCache: ResultCache

    /// SpanDAC's covers for the top-level Albums hero (the shell's one fetcher).
    let libraryCovers: LibraryCoverFetcher?

    // Last rendered mouse hit geometry (cleared on render start and resignedActive).
    private var lastRenderedFrame: ShellFrame? = nil
    private var lastSubViewHits: [SubViewHitRange] = []
    private var lastRailHit: ListHitRegion? = nil
    private var lastTracksHit: ListHitRegion? = nil

    /// The rows marked with `m` to play together, shared with the Playlists
    /// tab (one store, built by the shell), so marks survive a tab switch.
    let marks: MarkedSetStore
    /// What a marked play reads (`MarkedSetReaders.live` over `backend`
    /// unless a test injects fakes).
    private let markedSetReaders: MarkedSetReaders

    init(backend: AppleScriptBackend,
         routing: RoutingCoordinator, sources: LibraryDataSources,
         appQueue: AppQueueStore, status: StatusStore, actions: ActionRunner,
         kittyEnabled: Bool = false,
         libraryCovers: LibraryCoverFetcher? = nil,
         artwork: ArtworkStore = ArtworkStore(),
         resolveAlbum: @escaping (AppleScriptBackend, String, String) -> AlbumResolution
             = { resolveAlbumPlaybackTracks(backend: $0, title: $1, artist: $2) },
         resolveArtist: @escaping (AppleScriptBackend, String, ClosedRange<Int>?) -> AlbumResolution
             = { resolveListedArtistPlaybackTracks(backend: $0, credit: $1, trackRange: $2) },
         makeProvider: @escaping () -> MusicDataProvider? = { nil },
         handoff: MusicTUIHandoff = RefusingHandoff(),
         warmUpSleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
         resultCache: ResultCache = ResultCache(),
         now: @escaping () -> Date = { Date() },
         screenWidth: @escaping () -> Int = { ScreenFrame.current().width },
         marks: MarkedSetStore = MarkedSetStore(),
         markedSetReaders: MarkedSetReaders? = nil) {
        self.now = now
        self.screenWidth = screenWidth
        self.marks = marks
        self.markedSetReaders = markedSetReaders ?? .live(backend: backend)
        self.libraryCovers = libraryCovers
        self.artwork = artwork
        self.resolveAlbum = resolveAlbum
        self.resolveArtist = resolveArtist
        self.makeProvider = makeProvider
        self.handoff = handoff
        self.provenanceDataEpoch = routing.dataEpoch
        self.warmUpSleep = warmUpSleep
        self.resultCache = resultCache
        self.routing = routing
        self.backend = backend
        self.sources = sources
        self.appQueue = appQueue
        self.status = status
        self.actions = actions
        self.kittyEnabled = kittyEnabled
        // All three sub-view lists load lazily the first time they're shown (see
        // tick). The default sub-view is Artists, so the first tick kicks that;
        // Albums/Songs load only when the user switches to them — no wasted
        // (now-paginated) fetch of a list you never open.
    }

    func artPlacementsInvalidated() { lastPlaced = nil }

    // MARK: background loads

    /// Perform the shared bulk read exactly once per round, whichever list asks.
    ///
    /// BACKGROUND THREAD ONLY: it can block in `awaitInFlight`, so it must never
    /// be reached from render or input. A refused caller either waits for the
    /// leader and re-claims (riding a warm cache for free, or becoming the next
    /// budgeted attempt) or stops when the budget is spent. Every hop re-checks
    /// `self`, so nothing retries once the scene is gone.
    private func runSharedRead(_ invoke: @escaping () -> Bool, markDone: @escaping (_ ok: Bool) -> Void) {
        // The coordinator is captured directly rather than reached through
        // `self`: `awaitInFlight` blocks, and going through `self` would hold a
        // strong reference for the whole wait, keeping a dismissed scene alive
        // and letting its retry continue. Held weakly, the next hop sees nil and
        // stops.
        let coordinator = loads
        Thread.detachNewThread { [weak self] in
            var outcome: Bool?
            while outcome == nil {
                guard self != nil else { return }     // scene gone -> stop entirely
                switch coordinator.claim() {
                case .granted:
                    let ok = invoke()
                    coordinator.finishRead(success: ok)
                    outcome = ok
                case .inFlight:
                    coordinator.awaitInFlight()       // no strong self held here
                case .stopped:
                    outcome = false
                }
            }
            guard let self else { return }
            let succeeded = outcome ?? false
            self.publishReadOutcome(ok: succeeded)
            markDone(succeeded)
        }
    }

    /// Hand the read outcome back through the scene's existing serialized path.
    private func publishReadOutcome(ok: Bool) {
        inboxLock.lock()
        pendingReadFailed = !ok
        pendingExhausted = loads.exhausted
        inboxLock.unlock()
        if !ok { scheduleSharedRetry() }
    }

    /// One retry chain for the whole tab, never one per sub-view. A second
    /// caller finds `retryScheduled` already set and returns.
    ///
    /// Measured live 2026-09-01, and the behaviour to preserve: leaving the
    /// Library tab PARKS the chain once any in-flight read finishes, because
    /// `restartRequested` is drained in `tick` and `tick` does not run for an
    /// inactive scene. Returning resumes the remaining bounded attempts. It
    /// neither multiplies the budget nor resets it - eight sub-view switches
    /// during a live chain produced three reads, not nine.
    private func scheduleSharedRetry() {
        guard !loads.exhausted else { return }   // budget spent: wait for `r`
        inboxLock.lock()
        let already = retryScheduled
        retryScheduled = true
        inboxLock.unlock()
        guard !already else { return }           // a chain is already pending
        let delay = loads.retryDelay
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }           // scene gone -> chain dies
            self.inboxLock.lock()
            self.retryScheduled = false
            self.restartRequested = true
            self.inboxLock.unlock()
        }
    }

    /// Failure text for a sub-view with nothing to show, or nil when the normal
    /// empty/loading text applies. A failure REPLACES the empty state: "(no
    /// albums)" must never stand in for "couldn't read the library".
    /// Bridge's failures keep Bridge's own sentence. The generic "Couldn't read
    /// the Music library" would be a lie in Bridge mode — it names the wrong
    /// library — and it would hide the one thing a person could act on ("Bridge
    /// has not been granted Apple Music access"). Only the retry affordance is
    /// this scene's to add.
    ///
    /// `bridgeFailure` is per-LIST, not per-scene: a caller passes its OWN
    /// list's Bridge sentence (nil when that list is Music.app-sourced), so
    /// only the list whose rows Bridge actually serves ever speaks for Bridge.
    private func unreadableMessage(_ st: LibraryStatus, bridgeFailure: String? = nil) -> String? {
        guard st == .unreadableRetrying || st == .unreadableExhausted else { return nil }
        guard let bridgeFailure else { return libraryStatusMessage(st) }
        return st == .unreadableExhausted ? "\(bridgeFailure) - press r to retry"
                                          : "\(bridgeFailure) - retrying"
    }

    /// Off-thread album fetch (D1/C2). In Bridge mode this is MusicKit's own
    /// album entities via `albumsFeed`, drained in `tick`; otherwise the
    /// existing AppleScript-backed shared read, unchanged except for the
    /// epoch guard D7 adds so a page from an abandoned Music.app read (the
    /// output switched to Bridge while it was in flight) cannot land after
    /// the list has already reloaded from Bridge. The onPage closure returns
    /// false if the scene has deallocated OR the epoch has moved on, either of
    /// which aborts the read. albumsDone is set once the read finishes so
    /// tick can flip albumsLoaded. Kicked once (guarded by albumsFetchStarted)
    /// when the Albums sub-view first becomes active.
    private func loadAlbums() {
        albumsFetchStarted = true
        albumsMusicAppReadFailed = false
        if makeProvider() != nil {
            albumsSource = .bridge
            albumsFeed.start()
            return
        }
        albumsSource = .musicApp
        let sources = self.sources
        let epoch = albumsSourceEpoch
        runSharedRead({ [weak self] in
            sources.onAlbums { page in
                guard let self else { return false }   // scene gone -> stop the walk
                self.inboxLock.lock()
                guard self.albumsSourceEpoch == epoch else { self.inboxLock.unlock(); return false }
                self.albumsPending.append(contentsOf: page)
                self.inboxLock.unlock()
                return true
            }
        }, markDone: { [weak self] ok in
            guard let self else { return }
            self.inboxLock.lock()
            defer { self.inboxLock.unlock() }
            guard self.albumsSourceEpoch == epoch else { return }
            self.albumsDone = true
            self.albumsDoneFailed = !ok
        })
    }

    /// Off-thread streaming song fetch — same page-by-page discipline as loadAlbums.
    /// Kicked once (guarded by songsFetchStarted) when the Songs sub-view first
    /// becomes active.
    private func loadSongs() {
        if let provider = makeProvider() { return loadSongsFromBridge(provider) }
        songsSource = .musicApp
        songsFetchStarted = true
        songsMusicAppReadFailed = false
        let sources = self.sources
        let epoch = songsWalkEpoch
        runSharedRead({ [weak self] in
            sources.onSongs { page in
                guard let self else { return false }   // scene gone -> stop the walk
                self.inboxLock.lock()
                guard self.songsWalkEpoch == epoch else { self.inboxLock.unlock(); return false }
                self.songsPending.append(contentsOf: page)
                self.inboxLock.unlock()
                return true
            }
        }, markDone: { [weak self] ok in
            guard let self else { return }
            self.inboxLock.lock()
            defer { self.inboxLock.unlock() }
            guard self.songsWalkEpoch == epoch else { return }
            self.songsDone = true
            self.songsDoneFailed = !ok
        })
    }

    /// The Songs list from BRIDGE's own MusicKit library, page by page into the
    /// same inbox the AppleScript path uses — so the list streams exactly as it
    /// does today: the first page visible fast, the rest arriving behind it.
    ///
    /// **The row's id is Bridge's and travels unchanged.** It is what playback
    /// now uses (`playSong`), which is the whole of the 2026-09-23 decision: no
    /// `(title, artist, album)` join, so the 338 rows that join could not resolve
    /// stop being a category.
    ///
    /// **There is no fall back to AppleScript here.** A Bridge failure is
    /// reported as Bridge's failure, in Bridge's own sentence (rule 3), and it
    /// never quietly becomes a Music.app library instead.
    ///
    /// **It does not go through `runSharedRead`, and that is the point.** The
    /// shared `LibraryLoadCoordinator` exists to serialise EXPENSIVE AppleScript
    /// reads of Music.app and to share one retry budget across the three lists
    /// that come from that one bulk read. A Bridge page walk contends for none
    /// of it: it is a socket round trip, ~1ms a page once the app has drained
    /// (measured 2026-09-23: 6.4s for the drain on the first page, then 157
    /// pages in 0.18s). Routing it through the coordinator made the two
    /// backends speak for each other — a Bridge refusal set `readFailed` for
    /// the whole tab, so Albums said "Couldn't read the Music library -
    /// retrying" without Music.app having been asked anything, and a Music.app
    /// failure marked the Bridge list unreadable. Under "two modes, two
    /// libraries" neither is entitled to report the other's state, so this walk
    /// has its own in-flight guard and its own failure state and touches
    /// neither the coordinator's outcome nor its budget.
    ///
    /// **No automatic retry chain.** The shared one exists because a Music.app
    /// bulk read fails transiently under load; Bridge's failures here are a
    /// refusal, a missing authorization or a missing app, none of which a
    /// second attempt two seconds later fixes. It stops and says so, and `r`
    /// asks again — one cheap round trip, on a person's decision.
    private func loadSongsFromBridge(_ provider: MusicDataProvider) {
        inboxLock.lock()
        let alreadyWalking = bridgeWalkInFlight
        if !alreadyWalking {
            bridgeWalkInFlight = true
            bridgeSongsWalkToken += 1
            bridgeFailurePending = nil
        }
        inboxLock.unlock()
        guard !alreadyWalking else { return }   // one walk at a time, this list's own guard
        songsSource = .bridge
        songsFetchStarted = true
        let sleep = self.warmUpSleep
        // D7: captured once, so a page from THIS walk landing after a
        // provenance reset bumped the epoch (the output switched away from
        // Bridge while this walk was in flight) is dropped rather than
        // resurrecting a list that has already reloaded from the other
        // backend.
        let epoch = songsWalkEpoch
        inboxLock.lock(); let token = bridgeSongsWalkToken; inboxLock.unlock()
        // `self` is captured weakly and touched only per page, so a walk of 157
        // pages cannot keep a dismissed scene alive to its end, and a torn-down
        // scene stops the walk at its next page.
        Thread.detachNewThread { [weak self] in
            // One full read of the list. Run once for the walk itself and again
            // for each re-ask that follows a stale snapshot; `flagged` says
            // whether any page of THIS read was stale or refreshing.
            func readList(reask: Bool = false) -> (failure: MusicProviderError?, flagged: Bool) {
                var flagged = false
                // A re-ask collects the WHOLE list and posts it once, so the
                // swap is wholesale and the selected row can be found by id in
                // the finished list (a first page alone may not contain it).
                var collected: [LibrarySong] = []
                var collectedRows: [MusicRow] = []
                var collectedTotal: Int? = nil
                let failure = walkLibrarySongs(provider, limit: 100,
                onPage: { [weak self] page in
                    guard let self else { return false }   // scene gone -> stop the walk
                    // Freshness is information, never a failure: a page from an
                    // older snapshot renders exactly as a fresh one's does. It
                    // is noted so the list can ask again (`LibraryReask`).
                    if LibraryReask.flagged(page) { flagged = true }
                    let rows = page.rows.map {
                        LibrarySong(id: $0.id, title: $0.title, artist: $0.artist, album: $0.album ?? "")
                    }
                    self.inboxLock.lock()
                    defer { self.inboxLock.unlock() }
                    guard self.songsWalkEpoch == epoch, self.bridgeSongsWalkToken == token else { return false }   // reset (or a newer walk) since -> stop
                    if reask {
                        collected.append(contentsOf: rows)
                        collectedRows.append(contentsOf: page.rows)
                        if let total = page.total { collectedTotal = total }
                        return true
                    }
                    for row in page.rows { self.bridgeSongRowsByID[row.id] = row }
                    if self.songsAwaitingReplacement {
                        // First page of the new generation: it REPLACES what is
                        // on screen, wholesale, in one drain.
                        self.songsAwaitingReplacement = false
                        self.songsReplacePending = true
                        self.songsPending = rows
                    } else {
                        self.songsPending.append(contentsOf: rows)
                    }
                    if let total = page.total { self.songsTotalPending = total }
                    self.bridgeWarmingPending = false
                    return true
                },
                onRestart: { [weak self] in
                    guard let self else { return }
                    // One lock acquisition: the flag and the discarded inbox can
                    // never be observed apart, so no page straddles the restart.
                    //
                    // The rows ALREADY on screen are deliberately left alone
                    // here. They are the last complete thing this list had, and
                    // they stay until the new generation's page 1 lands — the
                    // list never blinks to empty just because the library moved
                    // underneath it.
                    self.inboxLock.lock()
                    defer { self.inboxLock.unlock() }
                    guard self.songsWalkEpoch == epoch, self.bridgeSongsWalkToken == token else { return }
                    flagged = false
                    if reask { collected = []; collectedRows = []; collectedTotal = nil; return }
                    self.songsAwaitingReplacement = true
                    self.songsPending = []
                    self.songsTotalPending = nil
                },
                onWarming: { [weak self] _ in
                    guard let self else { return }
                    self.inboxLock.lock()
                    defer { self.inboxLock.unlock() }
                    guard self.songsWalkEpoch == epoch, self.bridgeSongsWalkToken == token else { return }
                    self.bridgeWarmingPending = true
                },
                sleep: sleep)
                // `scene`, not `let self`: macOS 14's Swift rejects the
                // shorthand inside a nested function ("implicit use of
                // 'self' in closure"; bottles run 38089514252).
                if reask, failure == nil, let scene = self {
                    scene.inboxLock.lock()
                    if scene.songsWalkEpoch == epoch, scene.bridgeSongsWalkToken == token {
                        for row in collectedRows { scene.bridgeSongRowsByID[row.id] = row }
                        scene.songsPending = collected
                        scene.songsReplacePending = true
                        scene.songsReplaceIsReask = true
                        scene.songsTotalPending = collectedTotal
                    }
                    scene.inboxLock.unlock()
                }
                return (failure, flagged)
            }

            /// A failure ends the read in Bridge's own sentence, on the footer
            /// too, because the list's own message only shows while the list is
            /// EMPTY (`libraryStatus` has no "rows present but the read failed"
            /// state). A walk that dies after its third page would otherwise
            /// leave a partial library looking complete — exactly the silence
            /// rule 3 forbids.
            func finish(_ failure: MusicProviderError?, firstRead: Bool) -> Bool {
                guard let scene = self else { return false }   // see `scene` above
                let sentence = failure.map { $0.errorDescription ?? "\(companionName) couldn't read your library" }
                scene.inboxLock.lock()
                if firstRead, scene.bridgeSongsWalkToken == token { scene.bridgeWalkInFlight = false }
                let stillCurrent = scene.songsWalkEpoch == epoch   // else: reset since -> the ending is dropped too
                    && scene.bridgeSongsWalkToken == token
                if stillCurrent {
                    scene.songsDone = true
                    scene.bridgeFailurePending = sentence
                    scene.bridgeWarmingPending = false   // it is over, one way or the other
                }
                scene.inboxLock.unlock()
                if stillCurrent, let sentence { scene.status.post(sentence, error: true) }
                return stillCurrent
            }

            let first = readList()
            // `bridgeWalkInFlight` is released by the first read's ending alone:
            // a re-ask must never hold `r` off.
            let current = finish(first.failure, firstRead: true)
            guard current, first.failure == nil, first.flagged else { return }

            // SpanDAC answered from a snapshot it was still refreshing and will
            // never push the result: keep what is shown and ask again.
            LibraryReask.run(
                sleep: sleep,
                isCurrent: { [weak self] in self?.bridgeSongsWalkIsCurrent(epoch: epoch, token: token) ?? false },
                probe: { try provider.librarySongs(cursor: nil, limit: 100) },
                rewalk: { [weak self] in
                    guard let self, self.bridgeSongsWalkIsCurrent(epoch: epoch, token: token) else { return false }
                    let again = readList(reask: true)
                    return finish(again.failure, firstRead: false) && again.failure == nil && again.flagged
                })
            self?.reaskFinishedForTest?()
        }
    }

    private func bridgeSongsWalkIsCurrent(epoch: Int, token: Int) -> Bool {
        inboxLock.lock(); defer { inboxLock.unlock() }
        return songsWalkEpoch == epoch && bridgeSongsWalkToken == token
    }

    /// Ask Bridge for the Songs list again, on a person's `r`. Its own retry,
    /// because its failure is its own: the shared budget is not spent, reset or
    /// consulted here.
    private func retryBridgeSongs() {
        inboxLock.lock()
        // Invalidate the old walk (and any re-ask following it) at the
        // keypress, not at the next tick's load: until then it could still
        // send one more read or publish into the list `r` just cleared. The
        // old walk's ending clears `bridgeWalkInFlight` only for its own
        // token, so the flag is released here for the walk `r` is about to start.
        bridgeSongsWalkToken += 1
        bridgeWalkInFlight = false
        songsResetPending = true
        songsPending = []
        songsTotalPending = nil
        bridgeFailurePending = nil
        bridgeWarmingPending = false
        songsAwaitingReplacement = false
        songsReplacePending = false
        songsDone = false
        inboxLock.unlock()
        songsLoaded = false
        songsFetchStarted = false   // tick re-kicks the one-shot load
    }

    /// Off-thread streaming artist-list fetch (D1/C2). Bridge mode drains
    /// `artistsFeed`; otherwise the existing AppleScript-backed shared read,
    /// with the same epoch guard `loadAlbums` adds. Kicked once (guarded by
    /// artistsFetchStarted) when the Artists sub-view first becomes active.
    private func loadArtists() {
        artistsFetchStarted = true
        artistsMusicAppReadFailed = false
        if let provider = makeProvider() {
            artistsSource = .bridge
            startArtistsWalk(provider: provider)
            return
        }
        artistsSource = .musicApp
        let sources = self.sources
        let epoch = artistsSourceEpoch
        runSharedRead({ [weak self] in
            sources.onArtists { page in
                guard let self else { return false }   // scene gone -> stop the walk
                self.inboxLock.lock()
                guard self.artistsSourceEpoch == epoch else { self.inboxLock.unlock(); return false }
                self.artistsPending.append(contentsOf: page)
                self.inboxLock.unlock()
                return true
            }
        }, markDone: { [weak self] ok in
            guard let self else { return }
            self.inboxLock.lock()
            defer { self.inboxLock.unlock() }
            guard self.artistsSourceEpoch == epoch else { return }
            self.artistsDone = true
            self.artistsDoneFailed = !ok
        })
    }

    /// Off-thread fetch of one artist's albums, posted to artistAlbumsInbox and
    /// drained in tick. Unlike loadArtists this refetches every time an artist is
    /// opened, so it clears the prior list first (render shows "Loading albums…").
    ///
    /// C3 item 4: in Bridge mode this reads `slice.libraryArtistAlbums` by id —
    /// `sources.onArtistAlbums` (the AppleScript join) is never called.
    private func loadArtistAlbums(artistID: String) {
        artistAlbums = []
        artistAlbumsLoaded = false
        artistAlbumsFailure = nil
        bridgeArtistAlbumsGeneration = nil
        bridgeArtistAlbumsInstance = nil
        artistAlbumsReread.reset()
        // Captured at kick time: whichever result lands, it is only accepted
        // if `artistsSourceEpoch` is STILL this value when it lands — a
        // provenance switch (or a manual Bridge retry) bumps it, and either
        // branch below (Bridge or Music.app) can equally outlive one.
        let epoch = artistsSourceEpoch
        // One token per open, for both branches: only the latest open's reads
        // may post. Without it the single-slot inboxes let an ABANDONED
        // artist's slow first read land after the current artist's and
        // overwrite it, and the tick then drops the overwriter, leaving the
        // current artist on "Loading albums…" for good.
        inboxLock.lock()
        artistAlbumsReaskToken += 1
        let token = artistAlbumsReaskToken
        artistAlbumsStaleFor = nil
        artistAlbumsReaskRunning = nil
        artistAlbumsSpentFor = nil
        artistAlbumsReaskWanted = artistID
        inboxLock.unlock()
        if let provider = makeProvider() {
            let sleep = warmUpSleep
            Thread.detachNewThread { [weak self] in
                do {
                    let list = try retryingWhileWarming(sleep: sleep) {
                        try provider.artistAlbums(artistID: artistID)
                    }
                    guard let self else { return }
                    // Posted as it came. If it is flagged the tick notes that
                    // and, while this artist stays open, asks again
                    // (`syncArtistAlbumsReask`): SpanDAC never pushes the
                    // refreshed list.
                    self.inboxLock.lock()
                    if self.artistsSourceEpoch == epoch, self.artistAlbumsReaskToken == token {
                        self.artistAlbumsInbox = (artistID, epoch, Self.libraryAlbums(from: list),
                                                  LibraryReask.flagged(list), list.generation, list.libraryInstance)
                    }
                    self.inboxLock.unlock()
                    self.artistAlbumsReadFinishedForTest?()
                } catch {
                    guard let self else { return }
                    let sentence = (error as? MusicProviderError)?.errorDescription
                        ?? "Couldn't read that artist's albums from \(companionName)."
                    self.inboxLock.lock()
                    if self.artistsSourceEpoch == epoch, self.artistAlbumsReaskToken == token {
                        self.pendingArtistAlbumsFailure = (artistID, epoch, sentence)
                    }
                    self.inboxLock.unlock()
                    self.artistAlbumsReadFinishedForTest?()
                }
            }
            return
        }
        let sources = self.sources
        Thread.detachNewThread { [weak self] in
            let fetched = sources.onArtistAlbums(artistID)
            guard let self else { return }
            self.inboxLock.lock()
            if self.artistsSourceEpoch == epoch, self.artistAlbumsReaskToken == token {
                self.artistAlbumsInbox = (artistID, epoch, fetched, false, nil, nil)
            }
            self.inboxLock.unlock()
        }
    }

    private static func libraryAlbums(from list: MusicList) -> [LibraryAlbum] {
        list.rows.map {
            LibraryAlbum(id: $0.id, name: $0.title, artist: $0.artist, trackCount: $0.trackCount ?? 0)
        }
    }

    /// Current = same provenance, same open, and the Library tab still ticking.
    /// Under `inboxLock`.
    private func artistAlbumsReaskIsCurrent(epoch: Int, token: Int) -> Bool {
        inboxLock.lock(); defer { inboxLock.unlock() }
        return artistsSourceEpoch == epoch && artistAlbumsReaskToken == token && tabIsLiveLocked()
    }

    private func tabIsLiveLocked() -> Bool {
        now().timeIntervalSince(lastTickAt) <= Self.tabLiveWindow
    }

    /// One worker asking for the open artist's albums again until SpanDAC
    /// answers unflagged, posting each read to `artistAlbumsInbox`; the tick
    /// applies it only if that artist is still the open level and the epoch
    /// matches. Static, holding the scene weakly, so a closed scene is not
    /// kept alive for up to 600 s. On return it records whether the attempt is
    /// spent (still current but not fresh) or merely ended (resumable).
    private static func reaskArtistAlbums(scene ref: WeakScene, provider: MusicDataProvider,
                                          artistID: String, epoch: Int, token: Int,
                                          sleep: @escaping (TimeInterval) -> Void) {
        let weakScene = ref   // box: `scene` below is re-read on every call
        var fresh = false
        LibraryReask.run(
            sleep: sleep,
            isCurrent: { weakScene.scene?.artistAlbumsReaskIsCurrent(epoch: epoch, token: token) ?? false },
            probe: {
                let list = try provider.artistAlbums(artistID: artistID)
                return MusicPage(rows: list.rows, nextCursor: nil, total: list.rows.count, generation: list.generation,
                                 stale: list.stale, refreshing: list.refreshing)
            },
            rewalk: {
                // Re-check BEFORE the read (no request for a stale open), and
                // again under the lock before posting.
                guard let scene = weakScene.scene,
                      scene.artistAlbumsReaskIsCurrent(epoch: epoch, token: token),
                      let list = try? provider.artistAlbums(artistID: artistID) else { return false }
                let flagged = LibraryReask.flagged(list)
                scene.inboxLock.lock()
                let post = scene.artistsSourceEpoch == epoch && scene.artistAlbumsReaskToken == token
                    && scene.tabIsLiveLocked()
                if post {
                    scene.artistAlbumsInbox = (artistID, epoch, Self.libraryAlbums(from: list), flagged,
                                               list.generation, list.libraryInstance)
                }
                scene.inboxLock.unlock()
                if post && !flagged { fresh = true }
                return post && flagged
            })
        guard let scene = weakScene.scene else { return }
        scene.inboxLock.lock()
        if scene.artistAlbumsReaskRunning == token { scene.artistAlbumsReaskRunning = nil }
        let current = scene.artistsSourceEpoch == epoch && scene.artistAlbumsReaskToken == token
            && scene.tabIsLiveLocked()
        if current && !fresh { scene.artistAlbumsSpentFor = artistID }
        scene.inboxLock.unlock()
        scene.reaskFinishedForTest?()
    }

    private final class WeakScene {
        weak var scene: LibraryScene?
        init(_ scene: LibraryScene?) { self.scene = scene }
    }

    private func tracksReaskIsCurrent(token: Int, source: AlbumRailEpochSource, epoch: Int) -> Bool {
        inboxLock.lock(); defer { inboxLock.unlock() }
        return tracksReaskToken == token && tabIsLiveLocked()
            && (source == .artists ? artistsSourceEpoch : albumsSourceEpoch) == epoch
    }

    /// Runs on the main thread each tick. Ties the tracks re-ask to the album
    /// the person is looking at (the drilled one, or the focused rail row):
    /// when that changes, the token moves and any older worker stops at its
    /// next check; then, if that album's cached tracks are flagged and nothing
    /// is polling for it, one worker starts.
    ///
    /// **One current album, not one worker per album.** A poller per visited
    /// album would leave up to 600 s of probing behind every row scrolled past.
    /// A single token is the simplest thing that bounds it, and an album the
    /// person comes back to is restarted from `bridgeTracksStale` rather than
    /// lost.
    private func syncTracksReask() {
        var wantedID: String? = nil
        var source: AlbumRailEpochSource = .albums
        var epoch = 0
        if currentAlbumSource == .bridge, isTracksLevel || isAlbumRail, let a = focusedAlbum() {
            wantedID = a.id
            source = albumRailEpochSource
            epoch = source == .artists ? artistsSourceEpoch : albumsSourceEpoch
        }
        let focus = wantedID.map { "\(source)/\(epoch)/\($0)" }
        inboxLock.lock()
        if focus != tracksReaskFocus { tracksReaskFocus = focus; tracksReaskToken += 1 }
        let token = tracksReaskToken
        let start = wantedID.map {
            bridgeTracksStale.contains($0) && !tracksReaskGaveUp.contains($0) && tracksReaskRunning != token
        } ?? false
        if start { tracksReaskRunning = token }
        inboxLock.unlock()
        guard start, let albumID = wantedID else { return }
        guard let provider = makeProvider() else {
            inboxLock.lock(); if tracksReaskRunning == token { tracksReaskRunning = nil }; inboxLock.unlock()
            return
        }
        let sleep = warmUpSleep
        Thread.detachNewThread { [weak self] in
            // `self` is weak here and in every closure below: nothing holds the
            // scene across `run`'s waits, and each probe/rewalk re-checks.
            var fresh = false
            LibraryReask.run(
                sleep: sleep,
                isCurrent: { [weak self] in
                    self?.tracksReaskIsCurrent(token: token, source: source, epoch: epoch) ?? false
                },
                probe: {
                    let list = try provider.albumTracks(albumID: albumID)
                    return MusicPage(rows: list.rows, nextCursor: nil, total: list.rows.count,
                                     generation: list.generation, stale: list.stale, refreshing: list.refreshing)
                },
                rewalk: { [weak self] in
                    guard let scene = self,
                          scene.tracksReaskIsCurrent(token: token, source: source, epoch: epoch),
                          let list = try? provider.albumTracks(albumID: albumID) else { return false }
                    let flagged = LibraryReask.flagged(list)
                    scene.inboxLock.lock()
                    let post = scene.tracksReaskToken == token && scene.tabIsLiveLocked()
                        && (source == .artists ? scene.artistsSourceEpoch : scene.albumsSourceEpoch) == epoch
                    if post {
                        scene.bridgeTracksInbox.append((albumID, source, epoch,
                            .success(list.rows, listRev: list.listRev, flagged: flagged), nil))
                    }
                    scene.inboxLock.unlock()
                    if post && !flagged { fresh = true }
                    return post && flagged
                })
            guard let scene = self else { return }
            scene.inboxLock.lock()
            if scene.tracksReaskRunning == token { scene.tracksReaskRunning = nil }
            // Still current yet not fresh: the bound ran out or a read failed.
            // (A worker ended by a focus change, tab leave or switch is not
            // spent: it restarts when the album is current again.)
            let current = scene.tracksReaskToken == token && scene.tabIsLiveLocked()
                && (source == .artists ? scene.artistsSourceEpoch : scene.albumsSourceEpoch) == epoch
            if current && !fresh { scene.tracksReaskGaveUp.insert(albumID) }
            scene.inboxLock.unlock()
            scene.reaskFinishedForTest?()
        }
    }

    /// Runs on the main thread each tick: the artist whose albums are open
    /// decides which artist-albums worker may live. Backing out, changing
    /// sub-view or opening another artist moves the token.
    private func syncArtistAlbumsReask() {
        let open = nav.subView == .artists ? currentArtistID() : nil
        let epoch = artistsSourceEpoch
        inboxLock.lock()
        if open != artistAlbumsReaskWanted {
            artistAlbumsReaskWanted = open
            artistAlbumsReaskToken += 1
        }
        let token = artistAlbumsReaskToken
        let start = open != nil && artistAlbumsStaleFor == open && artistAlbumsSpentFor != open
            && artistAlbumsReaskRunning != token
        if start { artistAlbumsReaskRunning = token }
        inboxLock.unlock()
        guard start, let artistID = open else { return }
        guard let provider = makeProvider() else {
            inboxLock.lock(); if artistAlbumsReaskRunning == token { artistAlbumsReaskRunning = nil }; inboxLock.unlock()
            return
        }
        let sleep = warmUpSleep
        let ref = WeakScene(self)
        Thread.detachNewThread {
            Self.reaskArtistAlbums(scene: ref, provider: provider, artistID: artistID,
                                   epoch: epoch, token: token, sleep: sleep)
        }
    }

    /// Kick a serial background fetch of one album's tracks, unless it's already
    /// cached or in flight. Serial so a fast scroll can't pile concurrent
    /// full-library predicate scans onto Music. Called only from the main thread.
    ///
    /// C3 item 2: for a Bridge-sourced album (`currentAlbumSource == .bridge`)
    /// this reads `slice.libraryAlbumTracks` by id instead of AppleScript.
    /// A previously-failed Bridge album is NOT retried by this call (the tick
    /// preview-kick calls this on every focus) — only `execute`'s
    /// `.fetchAlbumTracks` (an explicit Enter/drill) clears the failure first,
    /// which is what "fetched again on the next Enter, not on every focus"
    /// means in practice.
    private func kickTrackFetch(albumID: String, title: String, artist: String, explicit: Bool = false) {
        guard trackCache[albumID] == nil else { return }
        if currentAlbumSource == .bridge {
            if previewInFlight.contains(albumID) {
                // Already asked for. An Enter reuses a read that is out, and
                // takes over one still waiting its turn (or dropped, with the
                // notice not yet drained) rather than wait behind the queue.
                guard explicit, let job = bridgeTrackJobs[albumID], job.takeOver(),
                      let provider = makeProvider() else { return }
                let (epochSource, epoch) = bridgeReadEpoch()
                let sleep = warmUpSleep
                Thread.detachNewThread { [weak self] in
                    self?.runBridgeTrackRead(albumID: albumID, job: job, provider: provider, epochSource: epochSource,
                                             epoch: epoch, sleep: sleep)
                }
                return
            }
            guard bridgeTrackFailures[albumID] == nil else { return }
            guard let provider = makeProvider() else { return }   // output changed under us; do nothing
            previewInFlight.insert(albumID)
            let sleep = warmUpSleep
            // Captured at kick time, same reasoning as `loadArtistAlbums`:
            // whichever rail this album's tracks belong to (`currentAlbumSource`
            // already tells us it is Bridge's; this remembers WHICH Bridge
            // epoch), a result that lands after that rail's provenance has
            // moved on is dropped, even if the same album id is reopened
            // under the new output before it lands.
            let (epochSource, epoch) = bridgeReadEpoch()
            let job = BridgeTrackJob()
            bridgeTrackJobs[albumID] = job
            if explicit {
                _ = job.takeOver()
                Thread.detachNewThread { [weak self] in
                    self?.runBridgeTrackRead(albumID: albumID, job: job, provider: provider, epochSource: epochSource,
                                             epoch: epoch, sleep: sleep)
                }
                return
            }
            let want = BridgePreviewWant(albumID: albumID, source: epochSource, epoch: epoch)
            bridgePreviewQueue.async { [weak self] in
                guard let self else { return }
                self.inboxLock.lock()
                let wanted = self.bridgePreviewWanted == want && self.tabIsLiveLocked()
                self.inboxLock.unlock()
                guard job.startFromQueue(wanted: wanted) else {
                    // Dropped unsent (the cursor left it), or an Enter took it
                    // over and is reading it.
                    if job.current == .dropped {
                        self.inboxLock.lock()
                        self.bridgeTracksDropped.append((albumID, job))
                        self.inboxLock.unlock()
                    }
                    return
                }
                self.runBridgeTrackRead(albumID: albumID, job: job, provider: provider, epochSource: epochSource,
                                        epoch: epoch, sleep: sleep)
            }
            return
        }
        if previewInFlight.contains(albumID) {
            // Already asked for. An Enter promotes a job still waiting its turn
            // (or dropped, the notice not yet drained) to explicit, which goes
            // ahead of every unsent decorative job; a read already running is
            // reused. Never a second concurrent scan.
            guard explicit else { return }
            inboxLock.lock()
            let generation = appleGeneration
            var added = false
            if let i = appleTrackJobs.firstIndex(where: { $0.albumID == albumID && $0.generation == generation }) {
                appleTrackJobs[i].explicit = true
                added = true
            } else if let i = appleDropped.firstIndex(where: {
                $0.kind == .track && $0.albumID == albumID && $0.generation == generation
            }) {
                appleDropped.remove(at: i)
                appleTrackJobs.append(AppleTrackJob(albumID: albumID, title: title, artist: artist,
                                                    explicit: true, generation: generation))
                added = true
            }
            inboxLock.unlock()
            if added { previewQueue.async { [weak self] in self?.runNextAppleJob() } }
            return
        }
        previewInFlight.insert(albumID)
        inboxLock.lock()
        appleTrackJobs.append(AppleTrackJob(albumID: albumID, title: title, artist: artist,
                                            explicit: explicit, generation: appleGeneration))
        inboxLock.unlock()
        previewQueue.async { [weak self] in self?.runNextAppleJob() }
    }

    // Music.app (AppleScript) preview and cover reads: one scan at a time,
    // newest focus wins, an Enter first.
    //
    // Each kick adds a pending job and one task to `previewQueue`; the task
    // runs whichever pending job is best AT THAT MOMENT, not the one that
    // queued it. Best is: the newest explicit drill-in, else the focused
    // album's decorative preview, else the focused album's cover. A decorative
    // job for an album the cursor has left is dropped unsent (the tick clears
    // its in-flight mark), so scrolling past N albums costs N cheap drops, not
    // N full-library scans ahead of the album finally opened. The queue stays
    // serial, so concurrency is still one.

    private struct AppleTrackJob {
        let albumID: String
        let title: String
        let artist: String
        var explicit: Bool
        let generation: Int
    }
    private enum AppleJob {
        case tracks(AppleTrackJob)
        case cover(albumID: String, generation: Int)
    }
    private enum AppleDroppedKind { case track, cover }

    /// What the tick says is wanted now, under `inboxLock`: the focused album
    /// for the decorative preview and for the cover (nil: none).
    private func setAppleWanted(preview: String?, cover: String?) {
        inboxLock.lock(); appleWantedPreview = preview; appleWantedCover = cover; inboxLock.unlock()
    }

    private func takeNextAppleJob() -> AppleJob? {
        inboxLock.lock(); defer { inboxLock.unlock() }
        let live = tabIsLiveLocked()
        let generation = appleGeneration
        // A job from before a provenance reset belongs to a library that is
        // gone; the reset already cleared its in-flight mark, so it just goes.
        appleTrackJobs = appleTrackJobs.filter { job in
            guard job.generation == generation else { return false }
            if job.explicit || (live && job.albumID == appleWantedPreview) { return true }
            appleDropped.append((.track, job.albumID, generation))
            return false
        }
        appleCoverJobs = appleCoverJobs.filter { job in
            guard job.generation == generation else { return false }
            if live && job.albumID == appleWantedCover { return true }
            appleDropped.append((.cover, job.albumID, generation))
            return false
        }
        if let i = appleTrackJobs.lastIndex(where: { $0.explicit }) {
            return .tracks(appleTrackJobs.remove(at: i))
        }
        if !appleTrackJobs.isEmpty { return .tracks(appleTrackJobs.removeFirst()) }
        if !appleCoverJobs.isEmpty {
            let job = appleCoverJobs.removeFirst()
            return .cover(albumID: job.albumID, generation: job.generation)
        }
        return nil
    }

    /// Runs on `previewQueue`: one pending job, if any is still worth running.
    private func runNextAppleJob() {
        guard let job = takeNextAppleJob() else { return }
        switch job {
        case .tracks(let job):
            let fetched = sources.onAlbumTracks(job.title, job.artist)
            inboxLock.lock()
            previewInbox.append((job.albumID, fetched, job.generation))
            inboxLock.unlock()
        case .cover(let albumID, let generation):
            let hit = sources.onAlbumCover(albumID)
            inboxLock.lock()
            coverInbox.append((albumID, hit, generation))
            inboxLock.unlock()
        }
    }

    /// Which Bridge rail epoch the album read being kicked belongs to.
    private func bridgeReadEpoch() -> (AlbumRailEpochSource, Int) {
        let source = albumRailEpochSource
        return (source, source == .artists ? artistsSourceEpoch : albumsSourceEpoch)
    }

    /// Which list the album being read belongs to: an artist's albums in the
    /// Artists sub-view, except an Uploaded album, which is an Albums row.
    private var albumRailEpochSource: AlbumRailEpochSource {
        nav.subView == .artists && !inUploadedDrill ? .artists : .albums
    }

    /// The read itself, on whichever thread won the job: posts its outcome to
    /// `bridgeTracksInbox` for tick to drain.
    private func runBridgeTrackRead(albumID: String, job: BridgeTrackJob, provider: MusicDataProvider,
                                    epochSource: AlbumRailEpochSource, epoch: Int,
                                    sleep: @escaping (TimeInterval) -> Void) {
        do {
            let list = try retryingWhileWarming(sleep: sleep) { try provider.albumTracks(albumID: albumID) }
            // Posted as it came; if flagged, the tick notes it and asks
            // again while this is the album being looked at
            // (`syncTracksReask`), since SpanDAC never pushes the
            // refreshed list.
            inboxLock.lock()
            bridgeTracksInbox.append((albumID, epochSource, epoch,
                .success(list.rows, listRev: list.listRev, flagged: LibraryReask.flagged(list)), job))
            inboxLock.unlock()
        } catch {
            let sentence = (error as? MusicProviderError)?.errorDescription
                ?? "Couldn't read that album's tracks from \(companionName)."
            inboxLock.lock()
            bridgeTracksInbox.append((albumID, epochSource, epoch, .failure(sentence), job))
            inboxLock.unlock()
        }
    }

    /// Tick's Bridge preview kick for the focused album: say what is wanted,
    /// and send the read only once the cursor has rested on the row.
    private func syncBridgePreview(_ album: LibraryAlbum?) {
        guard let a = album else { setBridgePreviewWanted(nil); return }
        let (source, epoch) = bridgeReadEpoch()
        setBridgePreviewWanted(BridgePreviewWant(albumID: a.id, source: source, epoch: epoch))
        guard trackCache[a.id] == nil, !previewInFlight.contains(a.id), bridgeTrackFailures[a.id] == nil else { return }
        let t = now()
        if bridgePreviewRestOn?.id != a.id { bridgePreviewRestOn = (a.id, t) }
        if let rest = bridgePreviewRestOn, t.timeIntervalSince(rest.since) >= Self.bridgePreviewRest {
            kickTrackFetch(albumID: a.id, title: a.name, artist: a.artist)
        }
    }

    /// Whether the cursor has stayed on this Music.app album for the rest
    /// interval (nil: no album, so no rest). Main thread only.
    private func appleFocusHasRested(_ album: LibraryAlbum?) -> Bool {
        guard let a = album else { appleRestOn = nil; return false }
        let t = now()
        if appleRestOn?.id != a.id { appleRestOn = (a.id, t) }
        guard let rest = appleRestOn else { return false }
        return t.timeIntervalSince(rest.since) >= Self.bridgePreviewRest
    }

    private func setBridgePreviewWanted(_ want: BridgePreviewWant?) {
        inboxLock.lock(); bridgePreviewWanted = want; inboxLock.unlock()
        if want == nil { bridgePreviewRestOn = nil }
    }

    /// Kick a serial background run of the cover ladder for one album, unless
    /// it's already cached (hit or negative) or in flight. Shares previewQueue
    /// with kickTrackFetch so at most one full-library AppleScript scan is in
    /// flight for previews and covers together. Called only from the main
    /// thread.
    private func kickCoverFetch(albumID: String) {
        guard coverCache[albumID] == nil, !coverInFlight.contains(albumID) else { return }
        coverInFlight.insert(albumID)
        inboxLock.lock()
        appleCoverJobs.append((albumID, appleGeneration))
        inboxLock.unlock()
        previewQueue.async { [weak self] in self?.runNextAppleJob() }
    }

    // MARK: Scene

    @discardableResult
    /// Put the cursor on the playing song when the tab is opened — once, on
    /// arrival, never while the person is browsing (2026-09-22, from the
    /// competitor scan's "scroll/focus to the currently playing row"). Held as
    /// a flag because the songs may not have streamed in yet at the moment of
    /// arrival; `tick` spends it on the first snapshot that can answer.
    func becameActive() {
        if pendingJump == nil { snapToPlayingPending = true }
    }

    func resignedActive() {
        pendingJump = nil
        pendingJumpNeedsCheck = false
        lastRenderedFrame = nil
        lastSubViewHits = []
        lastRailHit = nil
        lastTracksHit = nil
    }

    // MARK: cross-tab quick jump (Phase 2.1)

    /// True only when the target list is already authoritatively loaded for the current
    /// provenance (no pending data-source switch, no warming state, no stale replacement
    /// or undrained feed rows, and no list failure).
    private func targetListReadyForCurrentProvenance(_ sub: LibrarySubView) -> Bool {
        let want: ListSource = makeProvider() != nil ? .bridge : .musicApp
        guard routing.dataEpoch == provenanceDataEpoch else { return false }
        switch sub {
        case .artists:
            guard artistsSource == want, artistsLoaded else { return false }
            if want == .bridge {
                return bridgeArtistsFailure == nil && !bridgeArtistsWarming
                    && !bridgeArtistsStalePending && !bridgeArtistsSnapshotStale
                    && !artistsFeed.hasPendingReplacementOrReask && !artistsFeed.isSnapshotStale
            }
            return !artistsMusicAppReadFailed
        case .albums:
            guard albumsSource == want, albumsLoaded else { return false }
            if want == .bridge {
                return bridgeAlbumsFailure == nil && !bridgeAlbumsWarming
                    && !bridgeAlbumsStalePending && !bridgeAlbumsSnapshotStale
                    && !albumsFeed.hasPendingReplacementOrReask && !albumsFeed.isSnapshotStale
            }
            return !albumsMusicAppReadFailed
        case .songs:
            guard songsSource == want, songsLoaded else { return false }
            return want == .bridge ? (bridgeFailure == nil && !bridgeWarming) : !readFailed
        }
    }

    /// Synchronous pre-switch check invoked from Now Playing before pushing `.library`.
    /// When the target list is already authoritatively loaded for the current provenance and
    /// does not uniquely contain the target, returns `.notInLoadedLibrary` or
    /// `.ambiguousInLoadedLibrary` so Now Playing can post an honest toast without leaving Now.
    func precheckJump(_ target: LibraryJumpTarget) -> LibraryJumpPrecheck {
        guard targetListReadyForCurrentProvenance(target.subView) else { return .readyToSwitch }
        let match: LibraryJumpMatchResult
        switch target {
        case .artist(let name):
            match = matchLibraryArtist(name: name, in: artists, authoritative: true)
        case .album(let title, let artist):
            match = matchLibraryAlbum(title: title, artist: artist, in: albums, authoritative: true)
        }
        switch match {
        case .notFound:
            return .notInLoadedLibrary(target.notFoundMessage)
        case .ambiguous:
            return .ambiguousInLoadedLibrary(target.ambiguousMessage)
        case .matched, .waitForMore:
            return .readyToSwitch
        }
    }

    /// Stage a jump to `target` from Now Playing. Switches immediately to the target
    /// sub-view root (clearing filters and artist tier so nothing hides the match) and
    /// lets `tick(snapshot:)` resolve it after provenance validation and inbox drains.
    func requestJump(_ target: LibraryJumpTarget) {
        pendingJump = target
        pendingJumpNeedsCheck = true
        snapToPlayingPending = false
        capturing = false
        filter = ""
        railScroll = 0
        trackScroll = 0
        drillReturns = []
        switch target {
        case .artist:
            artistFilter = .all
            nav = LibraryNav(subView: .artists, stack: [.artistList], cursor: 0)
        case .album:
            nav = LibraryNav(subView: .albums, stack: [.albumList], cursor: 0)
        }
    }

    /// Resolve a staged cross-tab jump only when relevant list state changed (I5).
    /// - Exact matches resolve even while streaming or refreshing.
    /// - Fallbacks, ambiguity, and absence wait until the list is authoritative
    ///   (no stale Bridge replacement pending and no scheduled Music.app retry pending).
    /// - Terminal read failures clear `pendingJump` without posting a misleading absence toast.
    private func resolvePendingJumpIfPossible() -> Bool {
        guard let target = pendingJump, pendingJumpNeedsCheck else { return false }
        pendingJumpNeedsCheck = false

        switch target {
        case .artist(let name):
            let authoritative: Bool
            let staleExhausted: Bool
            if artistsSource == .bridge {
                if bridgeArtistsFailure != nil { pendingJump = nil; return false }
                if bridgeArtistsWarming { return false }
                authoritative = artistsLoaded && !bridgeArtistsStalePending && !bridgeArtistsSnapshotStale
                staleExhausted = artistsLoaded && !bridgeArtistsStalePending && bridgeArtistsSnapshotStale
            } else if artistsSource == .musicApp {
                if artistsMusicAppReadFailed {
                    if retriesExhausted { pendingJump = nil }
                    return false
                }
                authoritative = artistsLoaded
                staleExhausted = false
            } else {
                return false
            }

            switch matchLibraryArtist(name: name, in: artists, authoritative: authoritative) {
            case .waitForMore:
                if staleExhausted {
                    pendingJump = nil
                    jumpToasts.post(LibraryJumpTarget.staleLibraryMessage, to: status)
                    return true
                }
                return false
            case .notFound:
                pendingJump = nil
                jumpToasts.post(target.notFoundMessage, to: status)
                return true
            case .ambiguous:
                pendingJump = nil
                jumpToasts.post(target.ambiguousMessage, to: status)
                return true
            case .matched(let idx):
                pendingJump = nil
                jumpToasts.withdraw(from: status)
                let artist = artists[idx]
                artistFilter = .all
                filter = ""
                capturing = false
                railScroll = 0
                trackScroll = 0
                nav = LibraryNav(
                    subView: .artists,
                    stack: [.artistList, .artistAlbums(artistID: artist.id, artistName: artist.name)],
                    cursor: 0,
                    returnCursors: [idx]
                )
                drillReturns = [DrillReturn(id: artist.id, artistRow: .artist(artist.id), scroll: 0, filtered: false)]
                loadArtistAlbums(artistID: artist.id)
                return true
            }

        case .album(let title, let artist):
            let authoritative: Bool
            let staleExhausted: Bool
            if albumsSource == .bridge {
                if bridgeAlbumsFailure != nil { pendingJump = nil; return false }
                if bridgeAlbumsWarming { return false }
                authoritative = albumsLoaded && !bridgeAlbumsStalePending && !bridgeAlbumsSnapshotStale
                staleExhausted = albumsLoaded && !bridgeAlbumsStalePending && bridgeAlbumsSnapshotStale
            } else if albumsSource == .musicApp {
                if albumsMusicAppReadFailed {
                    if retriesExhausted { pendingJump = nil }
                    return false
                }
                authoritative = albumsLoaded
                staleExhausted = false
            } else {
                return false
            }

            switch matchLibraryAlbum(title: title, artist: artist, in: albums, authoritative: authoritative) {
            case .waitForMore:
                if staleExhausted {
                    pendingJump = nil
                    jumpToasts.post(LibraryJumpTarget.staleLibraryMessage, to: status)
                    return true
                }
                return false
            case .notFound:
                pendingJump = nil
                jumpToasts.post(target.notFoundMessage, to: status)
                return true
            case .ambiguous:
                pendingJump = nil
                jumpToasts.post(target.ambiguousMessage, to: status)
                return true
            case .matched(let idx):
                pendingJump = nil
                jumpToasts.withdraw(from: status)
                let album = albums[idx]
                filter = ""
                capturing = false
                railScroll = 0
                trackScroll = 0
                nav = LibraryNav(
                    subView: .albums,
                    stack: [.albumList, .tracks(albumID: album.id, albumTitle: album.name, artist: album.artist)],
                    cursor: 0,
                    returnCursors: [idx]
                )
                drillReturns = [DrillReturn(id: album.id, artistRow: nil, scroll: 0, filtered: false)]
                bridgeTrackFailures.removeValue(forKey: album.id)
                kickTrackFetch(albumID: album.id, title: album.name, artist: album.artist, explicit: true)
                return true
            }
        }
    }

    // MARK: provenance (D7)

    /// Once per tick, compute which library the DATA selection implies and
    /// reset any list whose recorded source no longer matches it. Called
    /// before the inbox drain and the lazy-loader kicks below, so a list this
    /// tick resets is also reloaded from the right source this same tick.
    /// Returns whether anything reset, so the caller knows to redraw and post
    /// the one shared message.
    ///
    /// Provenance tracks the DATA selection (score: data route and output,
    /// step 4): `makeProvider` follows it, and a moved `routing.dataEpoch`
    /// resets every loaded list even when the kind reads the same (stopped
    /// and accepted again while this tab was not ticking). An output switch
    /// alone resets nothing: a SpanDAC list is still SpanDAC on this Mac's.
    private func applyProvenance() -> Bool {
        let want: ListSource = makeProvider() != nil ? .bridge : .musicApp
        let dataEpoch = routing.dataEpoch
        let dataMoved = dataEpoch != provenanceDataEpoch
        provenanceDataEpoch = dataEpoch
        var resetAny = false
        if let source = songsSource, source != want || dataMoved { resetSongsList(); resetAny = true }
        if let source = albumsSource, source != want || dataMoved { resetAlbumsList(); resetAny = true }
        if let source = artistsSource, source != want || dataMoved { resetArtistsList(); resetAny = true }
        if resetAny {
            clearAlbumCentricCaches()
            status.post(want == .bridge ? LibraryProvenance.bridgeLibraryShown : LibraryProvenance.musicAppLibraryShown)
        }
        return resetAny
    }

    private func resetSongsList() {
        songs = []
        songsLoaded = false
        songsFetchStarted = false
        songsMusicAppReadFailed = false
        bridgeSongTotal = nil
        bridgeFailure = nil
        bridgeWarming = false
        songsSource = nil
        // One critical section: the epoch bump that stops every walk and EVERY
        // Songs inbox field a walk may already have posted. `tick` applies this
        // reset before it drains, so anything left here (a finished re-ask's
        // whole list, its flags, total, failure) would be applied on top of
        // the new provenance in the same tick. `songsDone` is a walk's write
        // under this lock too.
        inboxLock.lock()
        songsWalkEpoch += 1
        bridgeSongRowsByID = [:]
        songsPending = []
        songsDone = false
        songsDoneFailed = false
        songsResetPending = false
        songsReplacePending = false
        songsReplaceIsReask = false
        songsAwaitingReplacement = false
        songsTotalPending = nil
        bridgeFailurePending = nil
        bridgeWarmingPending = false
        inboxLock.unlock()
        if nav.subView == .songs { returnToRoot(.songs) }
    }

    private func resetAlbumsList() {
        albums = []
        albumsLoaded = false
        albumsFetchStarted = false
        albumsMusicAppReadFailed = false
        bridgeAlbumTotal = nil
        bridgeAlbumsFailure = nil
        bridgeAlbumsWarming = false
        bridgeAlbumsStalePending = false
        bridgeAlbumsSnapshotStale = false
        albumsSource = nil
        bridgeAlbumsGeneration = nil
        bridgeAlbumsInstance = nil
        albumsReread.reset()
        // The epoch and everything a worker keyed on it may have posted move in
        // ONE critical section (mirroring `resetSongsList`): pending Music.app
        // rows, completion flags, and failure flags are cleared alongside the
        // epoch bump so undrained rows from an older provenance can never leak
        // into the new list on the same tick (Phase 2.1 B1).
        inboxLock.lock()
        albumsSourceEpoch += 1
        albumsPending = []
        albumsDone = false
        albumsDoneFailed = false
        tracksReaskToken += 1
        tracksReaskFocus = nil
        bridgeTracksInbox = []
        inboxLock.unlock()
        albumsFeed.reset()
        // Tier sets are derived from `albums`; a library switch invalidates
        // them along with it.
        epArtists = []
        albumArtists = []
        if nav.subView == .albums { returnToRoot(.albums) }
        if inUploadedDrill { returnToRoot(.artists) }
    }

    private func resetArtistsList() {
        artists = []
        artistsLoaded = false
        artistsFetchStarted = false
        artistsMusicAppReadFailed = false
        bridgeArtistTotal = nil
        bridgeArtistsFailure = nil
        bridgeArtistsWarming = false
        bridgeArtistsStalePending = false
        bridgeArtistsSnapshotStale = false
        artistsSource = nil
        // See `resetAlbumsList`: epoch bump, pending row/done/failure clears,
        // and re-ask invalidation in one critical section (Phase 2.1 B1).
        inboxLock.lock()
        artistsSourceEpoch += 1
        artistsPending = []
        artistsDone = false
        artistsDoneFailed = false
        artistAlbumsReaskToken += 1
        tracksReaskToken += 1
        tracksReaskFocus = nil
        artistAlbumsInbox = nil
        pendingArtistAlbumsFailure = nil
        bridgeTracksInbox = []
        artistAlbumsStaleFor = nil
        artistAlbumsReaskRunning = nil
        artistAlbumsSpentFor = nil
        artistAlbumsReaskWanted = nil
        // The refresh watch's status read in flight, and any reply it posted, belong
        // to the list this reset discards.
        artistsStatusSerial += 1
        artistsStatusInbox = nil
        artistsWalkToken += 1
        inboxLock.unlock()
        artistsFeed.reset()
        artistsReread.reset()
        artistsWatching = false
        artistsCheckpoint = nil
        artistsStatusDueAt = nil
        artistsStatusFailures = 0
        artistsStatusUnsupported = false
        artistAlbums = []
        artistAlbumsLoaded = false
        artistAlbumsFailure = nil
        bridgeArtistAlbumsGeneration = nil
        bridgeArtistAlbumsInstance = nil
        artistAlbumsReread.reset()
        if nav.subView == .artists { returnToRoot(.artists) }
    }

    /// Album-preview and cover caches are keyed by album id, and both the
    /// Music.app and Bridge album rails share them — a provenance switch
    /// invalidates every entry regardless of which list triggered the reset,
    /// because an id from the OLD library means nothing to the new one (the
    /// two id spaces never collide, but a stale entry would still paint the
    /// wrong tracks/cover under a NEW row that happens to reuse a position).
    private func clearAlbumCentricCaches() {
        libraryCovers?.cancelAll()
        trackCache = [:]
        previewInFlight = []
        bridgeTrackJobs = [:]
        bridgePreviewRestOn = nil
        appleRestOn = nil
        coverCache = [:]
        coverInFlight = []
        inboxLock.lock()
        appleGeneration += 1
        appleTrackJobs = []; appleCoverJobs = []; appleDropped = []
        inboxLock.unlock()
        bridgeTracks = [:]
        bridgeTrackRevs = [:]
        bridgeTrackFailures = [:]
        // Same defense-in-depth as `resetArtistsList`'s inbox clear: the
        // epoch bumps in `resetAlbumsList`/`resetArtistsList` already make
        // tick's drain drop a stale entry on arrival, but dropping it here
        // too means it is gone immediately.
        inboxLock.lock()
        bridgeTracksInbox = []
        tracksReaskGaveUp = []
        inboxLock.unlock()
        bridgeTracksStale = []
    }

    /// Drop back to a sub-view's root level when a provenance reset catches it
    /// mid-drill: the drilled identity (an album id, an artist id) belongs to
    /// the library that is no longer selected, so there is nothing left for it
    /// to mean.
    private func returnToRoot(_ sub: LibrarySubView) {
        nav = LibraryNav(subView: sub, stack: [LibraryNav.root(for: sub)], cursor: 0)
        drillReturns = []
        railScroll = 0
        trackScroll = 0
        filter = ""
    }

    func tick(snapshot: NowPlayingSnapshot) -> Bool {
        var changed = false
        inboxLock.lock()
        // A gap in the heartbeat is the tab having been left and come back to.
        let returnedToTab = !tabIsLiveLocked()
        lastTickAt = now()
        inboxLock.unlock()
        if snapToPlayingPending, case .songList = nav.current,
           case .active(let np) = snapshot.outcome, !songs.isEmpty {
            snapToPlayingPending = false
            let vis = visibleSongIndices()
            let rows = vis.map { (title: songs[$0].title, artist: songs[$0].artist) }
            if let row = indexOfPlayingRow(rows, track: np.track, artist: np.artist), row != nav.cursor {
                nav.cursor = row   // renderSongList moves `railScroll` to follow it
                changed = true
            }
        }

        // D7: before anything else this tick, so a list reset here also
        // reloads from the right source this same tick.
        if applyProvenance() {
            changed = true
            if pendingJump != nil { pendingJumpNeedsCheck = true }
        }
        // The demand belongs to the view as it stands now (focus, sub-view and
        // provenance all settled above), so it is validated before the pump can
        // re-issue a cover this view no longer shows (review, 2026-10-25).
        artwork.retainDemand(key: wantedHeroCover()?.key)
        artwork.pump()   // cover retry / stale-slot deadlines, independent of painting

        inboxLock.lock()
        let newAlbums = albumsPending; albumsPending = []
        let albumsWalkDone = albumsDone; albumsDone = false
        let albumsWalkFailed = albumsDoneFailed; albumsDoneFailed = false
        let newSongs = songsPending; songsPending = []
        let songsWalkDone = songsDone; songsDone = false
        let songsWalkFailed = songsDoneFailed; songsDoneFailed = false
        let songsRestarted = songsResetPending; songsResetPending = false
        let songsReplaced = songsReplacePending; songsReplacePending = false
        let songsReaskReplaced = songsReplaceIsReask; songsReplaceIsReask = false
        let landedSongTotal = songsTotalPending
        let landedBridgeFailure = bridgeFailurePending
        let landedWarming = bridgeWarmingPending
        let newArtists = artistsPending; artistsPending = []
        let artistsWalkDone = artistsDone; artistsDone = false
        let artistsWalkFailed = artistsDoneFailed; artistsDoneFailed = false
        let freshArtistAlbums = artistAlbumsInbox; artistAlbumsInbox = nil
        let freshArtistAlbumsFailure = pendingArtistAlbumsFailure; pendingArtistAlbumsFailure = nil
        let landedPreviews = previewInbox; previewInbox = []
        let landedCovers = coverInbox; coverInbox = []
        let droppedApple = appleDropped; appleDropped = []
        let appleNow = appleGeneration
        let artLanded = artDirty; artDirty = false
        let landedReadFailed = pendingReadFailed; pendingReadFailed = nil
        let landedExhausted = pendingExhausted
        let wantsRestart = restartRequested; restartRequested = false
        let landedBridgeTracks = bridgeTracksInbox; bridgeTracksInbox = []
        let droppedPreviews = bridgeTracksDropped; bridgeTracksDropped = []
        inboxLock.unlock()

        // Mirror the shared load state so render and input never touch the
        // coordinator's lock.
        if let landedReadFailed {
            if landedReadFailed != readFailed || landedExhausted != retriesExhausted {
                changed = true
                if pendingJump != nil { pendingJumpNeedsCheck = true }
            }
            readFailed = landedReadFailed
            retriesExhausted = landedExhausted
        }

        // One shared retry: reopen ONLY Music.app lists whose own attempt has
        // already completed unsuccessfully — never reopen an in-flight read or a
        // succeeded list, or a retry triggered by Artists would start a second
        // concurrent Albums read under the same epoch and duplicate rows.
        var albumsReopenedThisTick = false
        var songsReopenedThisTick = false
        var artistsReopenedThisTick = false
        if wantsRestart {
            let albumsAttemptFailed = (albumsLoaded && albumsMusicAppReadFailed) || (albumsWalkDone && albumsWalkFailed)
            if albums.isEmpty, albumsSource == .musicApp, albumsAttemptFailed {
                albumsFetchStarted = false; albumsLoaded = false; albumsMusicAppReadFailed = false
                albumsReopenedThisTick = true
            }
            let songsAttemptFailed = (songsLoaded && songsMusicAppReadFailed) || (songsWalkDone && songsWalkFailed)
            if songs.isEmpty, songsSource == .musicApp, songsAttemptFailed {
                songsFetchStarted = false; songsLoaded = false; songsMusicAppReadFailed = false
                songsReopenedThisTick = true
            }
            let artistsAttemptFailed = (artistsLoaded && artistsMusicAppReadFailed) || (artistsWalkDone && artistsWalkFailed)
            if artists.isEmpty, artistsSource == .musicApp, artistsAttemptFailed {
                artistsFetchStarted = false; artistsLoaded = false; artistsMusicAppReadFailed = false
                artistsReopenedThisTick = true
            }
            if pendingJump != nil { pendingJumpNeedsCheck = true }
            changed = true
        }

        // Streaming lists only grow (append), so a landed page can't push the cursor
        // out of range (the count only rises) — no clamp needed here, unlike the old
        // whole-list replace. `*Loaded` flips only when the walk reports done, so a
        // genuinely empty library reads as "(no …)" instead of a stuck "Loading …".
        // Album rows move the Artists list too (tier membership, the Uploaded
        // rows): note what the cursor is on before any lands, follow it after.
        // Bridge's feed is drained here, ahead of Music.app's rows, so the note
        // is taken only when rows of either library are about to land.
        let albumsDrain = albumsFeed.drain()
        let albumRowsComing = !newAlbums.isEmpty || (albumsWalkDone && !albumsLoaded)
            || albumsDrain.replace != nil || !albumsDrain.append.isEmpty
        let artistRowAnchor = isArtistList && albumRowsComing ? artistRowUnderCursor().map(artistRowIdentity) : nil
        var albumRowsLanded = false
        if !newAlbums.isEmpty {
            albumRowsLanded = true
            albums.append(contentsOf: newAlbums)
            // Feed the tier filter as pages stream in. 1-track stubs (loose playlist
            // songs) fall in neither tier; 2–5 tracks → 12"/EP, 6+ → full album.
            epArtists.formUnion(albumArtistSet(from: newAlbums, minTracks: 2, maxTracks: 5))
            albumArtists.formUnion(albumArtistSet(from: newAlbums, minTracks: 6))
            if case .album? = pendingJump { pendingJumpNeedsCheck = true }
            changed = true
        }
        if albumsWalkDone && !albumsLoaded && !albumsReopenedThisTick {
            albumsLoaded = true
            albumsMusicAppReadFailed = albumsWalkFailed
            if case .album? = pendingJump { pendingJumpNeedsCheck = true }
            // Walk finished: rebuild the tier sets authoritatively from the full
            // album list (drops any stale cache-seeded names that no longer qualify)
            // and refresh the SWR cache off the main thread (best-effort).
            //
            // This branch only ever fires for the Music.app path: `albumsDone`
            // is set only by `loadAlbums`'s AppleScript closure, never by
            // `albumsFeed`, so a Bridge-sourced album list finishing (drained
            // below) cannot reach here. That is D1's tier-filter rule (C2
            // item 8): Bridge's tiers are session-local and never touch
            // Music.app's SWR cache.
            epArtists = albumArtistSet(from: albums, minTracks: 2, maxTracks: 5)
            albumArtists = albumArtistSet(from: albums, minTracks: 6)
            albumRowsLanded = true
            let (ep, alb) = (epArtists, albumArtists)
            let cache = resultCache
            Thread.detachNewThread { cache.rememberArtistTiers(ep: ep, albums: alb) }
            changed = true
        }

        // D1/C2: Albums and Artists from Bridge, drained the same way Songs'
        // walk is — a replace (first page of a fresh attempt) then appends,
        // total/failure/warming as level state, and `done` becoming `*Loaded`.
        // A feed drains to nothing when its list isn't Bridge-sourced, so this
        // runs unconditionally rather than gated on `albumsSource == .bridge`.
        // (`albumsDrain` itself is taken above, before Music.app's rows land.)
        // FIX (live-gate finding, 2026-09-23): `replace` and `append` are NOT
        // mutually exclusive within one drain. `BridgeListFeed` accumulates
        // every page an attempt lands between two `drain()` calls — page 1
        // into `replace`, every later page into `append` — and a fast local
        // socket walk (measured elsewhere at ~1ms/page) routinely finishes
        // ALL of a multi-thousand-row list before the scene's first tick ever
        // drains it. An `if replace … else if append …` here applied only
        // page 1 and SILENTLY DISCARDED every later page's rows on that same
        // drain, while the header still showed Bridge's wire `total` (read
        // separately, never from `albums.count`) — so the list looked
        // populated and the count looked right, but only the first page's
        // rows actually existed in `albums`. Filtering for anything past
        // page 1 (alphabetically: any title/artist starting after wherever
        // page 1's sort order ended) always found nothing, which is exactly
        // what the live gate saw ("Drone Logic" / "Daniel Avery", both
        // sorted well past a small first page). Both must apply, every tick.
        // A re-ask replacement is the same list read again: follow the selected
        // row by id rather than leave the cursor on whichever album moved into
        // its index. Only at the root list; a drilled level carries its own id.
        let albumAnchor = albumsDrain.reasked && albumsDrain.replace != nil && isAlbumList
            ? selectionUnderCursor()?.id : nil
        if let replace = albumsDrain.replace {
            albums = replace
        }
        if !albumsDrain.append.isEmpty {
            albums.append(contentsOf: albumsDrain.append)
        }
        if albumsDrain.replace != nil || !albumsDrain.append.isEmpty {
            // The pair describes the rows now on screen: it moves only when rows
            // are applied, never on a quiet tick.
            bridgeAlbumsGeneration = albumsDrain.generation
            bridgeAlbumsInstance = albumsDrain.libraryInstance
            if let albumAnchor, let pos = visibleAlbumIndices().firstIndex(where: { albums[$0].id == albumAnchor }) {
                nav.cursor = pos
            }
            epArtists = albumArtistSet(from: albums, minTracks: 2, maxTracks: 5)
            albumArtists = albumArtistSet(from: albums, minTracks: 6)
            let visible = visibleAlbumIndices().count
            if isAlbumRail, nav.cursor >= visible { nav.cursor = max(0, visible - 1); railScroll = 0 }
            albumRowsLanded = true
            if case .album? = pendingJump { pendingJumpNeedsCheck = true }
            changed = true
        }
        if albumRowsLanded, isArtistList { followArtistRow(artistRowAnchor) }
        if let newFailure = albumsDrain.failure, newFailure != bridgeAlbumsFailure {
            status.post(newFailure, error: true)
        }
        if bridgeAlbumTotal != albumsDrain.total { bridgeAlbumTotal = albumsDrain.total; changed = true }
        if bridgeAlbumsFailure != albumsDrain.failure {
            bridgeAlbumsFailure = albumsDrain.failure
            if case .album? = pendingJump { pendingJumpNeedsCheck = true }
            changed = true
        }
        if bridgeAlbumsWarming != albumsDrain.warming {
            bridgeAlbumsWarming = albumsDrain.warming
            if case .album? = pendingJump { pendingJumpNeedsCheck = true }
            changed = true
        }
        if bridgeAlbumsStalePending != albumsDrain.staleReplacementPending {
            bridgeAlbumsStalePending = albumsDrain.staleReplacementPending
            if case .album? = pendingJump { pendingJumpNeedsCheck = true }
            changed = true
        }
        if bridgeAlbumsSnapshotStale != albumsDrain.snapshotIsStale {
            bridgeAlbumsSnapshotStale = albumsDrain.snapshotIsStale
            if case .album? = pendingJump { pendingJumpNeedsCheck = true }
            changed = true
        }
        if albumsDrain.done && !albumsLoaded {
            albumsLoaded = true
            if case .album? = pendingJump { pendingJumpNeedsCheck = true }
            changed = true
        }

        let artistsDrain = artistsFeed.drain()
        // Same fix as Albums above, same reason: `replace` and `append` can
        // both be non-empty in one drain, and both must be applied.
        // Any page, not only a re-ask: an initial page can land above an Uploaded
        // row already on screen (Albums can finish before Artists).
        let artistAnchor = isArtistList && (artistsDrain.replace != nil || !artistsDrain.append.isEmpty)
            ? artistRowUnderCursor().map(artistRowIdentity) : nil
        if let replace = artistsDrain.replace {
            artists = replace
        }
        if !artistsDrain.append.isEmpty {
            artists.append(contentsOf: artistsDrain.append)
        }
        if artistsDrain.replace != nil || !artistsDrain.append.isEmpty {
            if isArtistList { followArtistRow(artistAnchor) }
            if case .artist? = pendingJump { pendingJumpNeedsCheck = true }
            changed = true
        }
        if let newFailure = artistsDrain.failure, newFailure != bridgeArtistsFailure {
            status.post(newFailure, error: true)
        }
        if bridgeArtistTotal != artistsDrain.total { bridgeArtistTotal = artistsDrain.total; changed = true }
        if bridgeArtistsFailure != artistsDrain.failure {
            bridgeArtistsFailure = artistsDrain.failure
            if case .artist? = pendingJump { pendingJumpNeedsCheck = true }
            changed = true
        }
        if bridgeArtistsWarming != artistsDrain.warming {
            bridgeArtistsWarming = artistsDrain.warming
            if case .artist? = pendingJump { pendingJumpNeedsCheck = true }
            changed = true
        }
        if bridgeArtistsStalePending != artistsDrain.staleReplacementPending {
            bridgeArtistsStalePending = artistsDrain.staleReplacementPending
            if case .artist? = pendingJump { pendingJumpNeedsCheck = true }
            changed = true
        }
        if bridgeArtistsSnapshotStale != artistsDrain.snapshotIsStale {
            bridgeArtistsSnapshotStale = artistsDrain.snapshotIsStale
            if case .artist? = pendingJump { pendingJumpNeedsCheck = true }
            changed = true
        }
        if artistsDrain.done && !artistsLoaded {
            artistsLoaded = true
            if case .artist? = pendingJump { pendingJumpNeedsCheck = true }
            changed = true
        }

        // A person asked for a fresh read (`r`): start from nothing, visibly.
        if songsRestarted {
            songs = []
            if case .songList = nav.current { nav.cursor = 0; railScroll = 0 }
            changed = true
        }
        if bridgeSongTotal != landedSongTotal { bridgeSongTotal = landedSongTotal; changed = true }
        if bridgeFailure != landedBridgeFailure { bridgeFailure = landedBridgeFailure; changed = true }
        if bridgeWarming != landedWarming { bridgeWarming = landedWarming; changed = true }
        // The new generation's first page. It REPLACES the list rather than
        // appending, in one drain, so the old observation's rows and the new
        // one's are never on screen together — the rule a restart exists for.
        // Until this lands the old rows stay up, which is the other half: a
        // library changing underneath must not blank the list a person is
        // reading.
        if songsReplaced {
            let songAnchor = songsReaskReplaced && isSongList ? selectionUnderCursor()?.id : nil
            songs = newSongs
            if let songAnchor, let pos = visibleSongIndices().firstIndex(where: { songs[$0].id == songAnchor }) {
                nav.cursor = pos
            }
            let visible = visibleSongIndices().count
            if case .songList = nav.current, nav.cursor >= visible {
                nav.cursor = max(0, visible - 1); railScroll = 0
            }
            changed = true
        } else if !newSongs.isEmpty { songs.append(contentsOf: newSongs); changed = true }
        if songsWalkDone && !songsLoaded && !songsReopenedThisTick {
            songsLoaded = true
            songsMusicAppReadFailed = songsWalkFailed
            changed = true
        }
        if !newArtists.isEmpty {
            artists.append(contentsOf: newArtists)
            if case .artist? = pendingJump { pendingJumpNeedsCheck = true }
            changed = true
        }
        if artistsWalkDone && !artistsLoaded && !artistsReopenedThisTick {
            artistsLoaded = true
            artistsMusicAppReadFailed = artistsWalkFailed
            if case .artist? = pendingJump { pendingJumpNeedsCheck = true }
            changed = true
        }
        // Apply an artist-albums fetch only if it's still for the current artist
        // (id in the stack's .artistAlbums level) AND the same provenance epoch
        // it was kicked under: an id match alone is not enough (Codex review) —
        // a fetch that outlives a provenance switch must be dropped even if the
        // person has reopened the SAME artist id under the new output by the
        // time it lands, or a Music.app result could paint under a
        // Bridge-labelled artist (or the reverse).
        if let freshArtistAlbums, freshArtistAlbums.artistID == currentArtistID(),
           freshArtistAlbums.epoch == artistsSourceEpoch {
            // A re-ask replaces a list already on screen (a first read starts
            // from an emptied, not-yet-loaded one): follow the selected album
            // by id rather than leave the cursor on whichever moved into its
            // index.
            var albumAnchor: String? = nil
            if artistAlbumsLoaded, case .artistAlbums = nav.current { albumAnchor = selectionUnderCursor()?.id }
            artistAlbums = freshArtistAlbums.albums
            // The pair describes the rows now on screen, as `bridgeAlbumsGeneration` does.
            bridgeArtistAlbumsGeneration = freshArtistAlbums.generation
            bridgeArtistAlbumsInstance = freshArtistAlbums.instance
            inboxLock.lock()
            if freshArtistAlbums.flagged {
                artistAlbumsStaleFor = freshArtistAlbums.artistID
            } else {
                artistAlbumsStaleFor = nil
                artistAlbumsSpentFor = nil
            }
            inboxLock.unlock()
            artistAlbumsLoaded = true
            artistAlbumsFailure = nil
            if case .artistAlbums = nav.current {
                if let albumAnchor, let pos = visibleAlbumIndices().firstIndex(where: { artistAlbums[$0].id == albumAnchor }) {
                    nav.cursor = pos
                }
                let count = visibleAlbumIndices().count
                if nav.cursor >= count { nav.cursor = max(0, count - 1) }
            }
            changed = true
        }
        // C3 item 4: same last-writer-wins-and-same-epoch guard as the
        // success case above — a failure for an artist the person has since
        // backed out of, OR whose output has since switched, is dropped
        // rather than painting under the current breadcrumb.
        if let freshArtistAlbumsFailure, freshArtistAlbumsFailure.artistID == currentArtistID(),
           freshArtistAlbumsFailure.epoch == artistsSourceEpoch {
            artistAlbumsFailure = freshArtistAlbumsFailure.sentence
            changed = true
        }
        // Lazily load each list the first time its sub-view is shown.
        if nav.subView == .albums && !albumsFetchStarted { loadAlbums() }
        if nav.subView == .songs && !songsFetchStarted { loadSongs() }
        if nav.subView == .artists && !artistsFetchStarted { loadArtists() }
        // Unsent Music.app jobs the cursor left: free the album to be asked
        // again if it comes back. A notice from before a provenance reset
        // belongs to a library that is gone (the reset cleared its marks).
        for dropped in droppedApple where dropped.generation == appleNow {
            switch dropped.kind {
            case .track: previewInFlight.remove(dropped.albumID)
            case .cover: coverInFlight.remove(dropped.albumID)
            }
        }
        for item in landedPreviews where item.generation == appleNow {
            trackCache[item.id] = item.tracks
            previewInFlight.remove(item.id)
            changed = true
        }
        for item in landedCovers where item.generation == appleNow {
            coverCache[item.id] = item.cover
            coverInFlight.remove(item.id)
            changed = true
        }
        // C3 item 2: Bridge album-tracks reads, drained like `previewInbox`
        // but into the separate `bridgeTracks`/`bridgeTrackFailures` caches so
        // a Bridge failure never looks like a cached Music.app miss.
        //
        // Every item's epoch is checked against whichever rail's CURRENT
        // epoch it claims to belong to, same reasoning as the artist-albums
        // guard above: `previewInFlight` is cleared for the result's own job (the fetch
        // this album was waiting on is over, one way or the other, so a fresh
        // kick must be allowed), but the cache writes only happen for a
        // result whose provenance hasn't moved on since it was kicked.
        for dropped in droppedPreviews {
            // Only if the album's job is still the dropped one: an Enter may
            // have taken it over, or a reset cleared it.
            guard bridgeTrackJobs[dropped.albumID] === dropped.job, dropped.job.current == .dropped else { continue }
            bridgeTrackJobs.removeValue(forKey: dropped.albumID)
            previewInFlight.remove(dropped.albumID)
        }
        for item in landedBridgeTracks {
            // Retire the album's bookkeeping only when THIS read's job is the
            // album's current one. A read kicked before a provenance reset
            // lands after the reset cleared its job and, for the same album id,
            // a newer job may already be out: clearing here would let a second
            // current read go out beside it.
            if let job = item.job, bridgeTrackJobs[item.albumID] === job {
                previewInFlight.remove(item.albumID)
                bridgeTrackJobs.removeValue(forKey: item.albumID)
            }
            let currentEpoch = item.epochSource == .artists ? artistsSourceEpoch : albumsSourceEpoch
            guard item.epoch == currentEpoch else { continue }   // obsolete output/list -> drop
            // A re-ask overwrites tracks already on screen: follow the selected
            // track by id. The clamp after this loop covers a track that left.
            var trackAnchor: String? = nil
            if case .tracks(let openID, _, _) = nav.current, openID == item.albumID,
               let shown = bridgeTracks[openID], nav.cursor >= 0, nav.cursor < shown.count {
                trackAnchor = shown[nav.cursor].id
            }
            switch item.result {
            case .success(let rows, let listRev, let flagged):
                if flagged {
                    bridgeTracksStale.insert(item.albumID)
                } else {
                    bridgeTracksStale.remove(item.albumID)
                    inboxLock.lock(); tracksReaskGaveUp.remove(item.albumID); inboxLock.unlock()
                }
                if let trackAnchor, let pos = rows.firstIndex(where: { $0.id == trackAnchor }) { nav.cursor = pos }
                bridgeTracks[item.albumID] = rows
                bridgeTrackRevs[item.albumID] = listRev
                // Also into `trackCache`, so the existing render, count and
                // cursor-clamp code (all keyed by title strings) works
                // unchanged for a Bridge-sourced album exactly as it does for
                // a Music.app one — `bridgeTracks` exists ADDITIONALLY, so
                // `playBridgeAlbum` can queue by the rows' own ids.
                trackCache[item.albumID] = rows.map(\.title)
                bridgeTrackFailures.removeValue(forKey: item.albumID)
            case .failure(let sentence):
                // `trackCache` deliberately left unset: the right pane reads
                // `bridgeTrackFailures` first and shows the sentence exactly
                // where it would otherwise say "Loading…".
                bridgeTrackFailures[item.albumID] = sentence
            }
            changed = true
        }
        if artLanded { changed = true }
        if resolvePendingJumpIfPossible() {
            artwork.retainDemand(key: wantedHeroCover()?.key)
            changed = true
        }
        syncArtistAlbumsReask()
        // Clamp the track cursor once the drilled album's tracks land.
        if case .tracks(let id, _, _) = nav.current, let t = trackCache[id], nav.cursor >= t.count {
            nav.cursor = max(0, t.count - 1)
        }

        // Lazily fetch the focused album's preview when the right pane is visible
        // (three-zone layout) — mirrors PlaylistsScene's preview kick in tick.
        // Covers both the Albums rail and an artist's albums rail (same layout).
        let previewShown = isAlbumRail && playlistZones(width: screenWidth()).mode == .three
        // Music.app: say which album the decorative preview and the cover are
        // wanted for, BEFORE either is kicked, so a queued job for an album the
        // cursor has left is dropped unsent (`takeNextAppleJob`).
        let appleFocus = currentAlbumSource == .bridge ? nil : focusedAlbum()
        setAppleWanted(preview: previewShown ? appleFocus?.id : nil,
                       cover: (isAlbumRail || isTracksLevel) ? appleFocus?.id : nil)
        let appleRested = appleFocusHasRested(appleFocus)
        if previewShown, currentAlbumSource == .bridge {
            // Bridge: only a row the cursor has rested on, one read at a time
            // (`bridgePreviewRest`).
            syncBridgePreview(focusedAlbum())
        } else {
            setBridgePreviewWanted(nil)
            if previewShown, appleRested, let a = focusedAlbum(), trackCache[a.id] == nil, !previewInFlight.contains(a.id) {
                kickTrackFetch(albumID: a.id, title: a.name, artist: a.artist)
            }
        }
        // Cover ladder kick: after the preview kick so the tracklist lands
        // first on the shared serial previewQueue. The hero renders in every
        // zone mode (not just .three, unlike the track preview above), so no
        // .three gate here.
        //
        // NEVER for a Bridge-sourced album: SpanDAC's covers come from the shell's
        // `LibraryCoverFetcher`, for the Albums list, an artist's albums rail and
        // the tracks view drilled from either (`coverTarget`, below).
        // Decorative on the rail, so it waits for the rest too; on the tracks
        // level the person has already opened the album, so it does not.
        if (isAlbumRail || isTracksLevel), currentAlbumSource != .bridge, let a = focusedAlbum(),
           appleRested || isTracksLevel {
            kickCoverFetch(albumID: a.id)
        }
        syncTracksReask()
        watchArtistsRefresh(returnedToTab: returnedToTab)
        if let libraryCovers {
            libraryCovers.focus(focusedAlbum().flatMap(coverTarget(for:)))
            rereadAlbumsIfStale(libraryCovers)
            rereadArtistAlbumsIfStale(libraryCovers)
            let landed = libraryCovers.landed
            if landed != lastCoverLanded { lastCoverLanded = landed; changed = true }
        }
        return changed
    }

    func render(frame: ShellFrame, snapshot: NowPlayingSnapshot) -> String {
        var out = ""
        for r in frame.bodyY..<(frame.bodyY + frame.bodyHeight) {
            out += ANSICode.moveTo(row: r, col: 1) + ANSICode.clearLine
        }
        let z = playlistZones(width: frame.width)
        let bodyTop = frame.bodyY
        let bodyBottom = frame.bodyY + frame.bodyHeight - 1
        lastRenderedFrame = frame
        lastSubViewHits = []
        lastRailHit = nil
        lastTracksHit = nil

        // Sub-view header: Artists · Albums · Songs (active = cyan/bold). Uses
        // the shared width-budgeted header layout so rendering and mouse hit-testing
        // stay in lockstep and never wrap on narrow terminals. When drilled into an
        // artist, a clipped breadcrumb (▸ <artistName>) trails the header if room permits.
        let headerSegments = layoutLibrarySubViewHeader(row: bodyTop, startCol: z.railX, maxCol: frame.width)
        lastSubViewHits = headerSegments.map {
            SubViewHitRange(subView: $0.subView, row: $0.row, startCol: $0.startCol, endCol: $0.endCol)
        }
        out += ANSICode.moveTo(row: bodyTop, col: z.railX) + subViewHeader(segments: headerSegments)
        if let artistName = breadcrumbArtistName() ?? (inUploadedDrill ? "Uploaded" : nil) {
            let headerEnd = headerSegments.last?.endCol ?? (z.railX - 1)
            let remaining = frame.width - (headerEnd + 4)
            if remaining >= 1 {
                out += "  \(ANSICode.dim)\u{25B8}\(ANSICode.reset) \(ANSICode.brightWhite)\(clipToDisplayColumns(artistName, maxColumns: remaining))\(ANSICode.reset)"
            }
        }

        var contentTop = bodyTop + 2
        guard contentTop <= bodyBottom else { return out }

        // Which library this list is showing. Drawn HERE rather than inside each
        // list so the rail, the hero and the preview pane all start on the same
        // row: shifting only the rail would misalign the three-zone layout.
        if let line = librarySourceLine() {
            out += ANSICode.moveTo(row: contentTop, col: z.railX)
            out += "\(ANSICode.dim)\(line)\(ANSICode.reset)"
            contentTop += 1
            guard contentTop <= bodyBottom else { return out }
        }

        switch nav.subView {
        case .albums:
            renderRail(z, into: &out, contentTop: contentTop, bodyBottom: bodyBottom)
            renderHero(z, into: &out, contentTop: contentTop, bodyBottom: bodyBottom, cellW: frame.cellW, cellH: frame.cellH)
            renderRightPane(z, into: &out, contentTop: contentTop, bodyBottom: bodyBottom)
        case .songs:
            // Flat filterable list — rail zone only, no hero/preview pane.
            renderSongList(z, into: &out, contentTop: contentTop, bodyBottom: bodyBottom)
        case .artists:
            if case .artistList = nav.current {
                // Flat filterable artist list — rail zone only, like Songs.
                renderArtistList(z, into: &out, contentTop: contentTop, bodyBottom: bodyBottom)
            } else {
                // Drilled into an artist: .artistAlbums (and .tracks below it) are
                // album lists, so reuse the album three-zone render sourced from
                // this artist's albums (currentAlbums switches on nav.subView).
                renderRail(z, into: &out, contentTop: contentTop, bodyBottom: bodyBottom)
                renderHero(z, into: &out, contentTop: contentTop, bodyBottom: bodyBottom, cellW: frame.cellW, cellH: frame.cellH)
                renderRightPane(z, into: &out, contentTop: contentTop, bodyBottom: bodyBottom)
            }
        }

        if capturing || !filter.isEmpty {
            out += ANSICode.moveTo(row: bodyTop + 1, col: z.railX)
            out += "\(ANSICode.cyan)/\(ANSICode.reset) \(ANSICode.brightWhite)\(filter)\(ANSICode.reset)\(capturing ? "\u{2588}" : "")"
        }
        return out
    }

    func handle(_ key: KeyPress) -> SceneAction {
        let action = handleLibraryKey(key)
        // Cancel a waiting cross-tab jump only on meaningful Library actions
        // (navigation, filtering, tier toggle, Back, Play) — never on an
        // unrecognized no-op key or a manual `r` retry of a failed load.
        if action != .none {
            pendingJump = nil
            pendingJumpNeedsCheck = false
        }
        return action
    }

    func handleMouse(_ event: MouseEvent, frame: ShellFrame) -> SceneAction {
        let action = handleLibraryMouse(event, frame: frame)
        // Share exact pending-jump cancellation semantics with keyboard `handle(_:)`:
        // cancel only on meaningful actions (never on no-ops).
        if action != .none {
            pendingJump = nil
            pendingJumpNeedsCheck = false
        }
        return action
    }

    private func handleLibraryMouse(_ event: MouseEvent, frame: ShellFrame) -> SceneAction {
        guard !capturesAllInput, lastRenderedFrame == frame else { return .none }
        switch event.kind {
        case .scrollUp, .scrollDown:
            // Only scroll when the pointer is over a visibly rendered list pane
            // so scrolling the header/footer/hero or an unrendered narrow tracks
            // pane never mutates hidden state.
            let activeHit = isTracksLevel ? lastTracksHit : lastRailHit
            guard let hit = activeHit, hit.contains(col: event.col, row: event.row) else { return .none }
            let count = currentRowCount()
            guard count > 0 else { return .none }
            if event.kind == .scrollUp {
                guard nav.cursor > 0 else { return .none }
                nav.cursor -= 1
                return .redraw
            } else {
                guard nav.cursor < count - 1 else { return .none }
                nav.cursor += 1
                return .redraw
            }
        case .leftClick:
            if let sub = hitTestSubView(col: event.col, row: event.row, ranges: lastSubViewHits) {
                if nav.subView == sub && nav.stack.count == 1 { return .none }
                nav = LibraryNav(subView: sub, stack: [LibraryNav.root(for: sub)], cursor: 0)
                drillReturns = []
                filter = ""
                railScroll = 0
                trackScroll = 0
                return .redraw
            }
            if isTracksLevel {
                if let hit = lastTracksHit,
                   let index = hit.hitIndex(col: event.col, row: event.row),
                   index < currentRowCount() {
                    if nav.cursor == index {
                        return handleLibraryKey(.enter)
                    }
                    nav.cursor = index
                    return .redraw
                }
                // Clicking the visible album rail while drilled into tracks pops
                // back through the normal Back path (preserving drill-return
                // restoration) and resolves the clicked album by ID — handling
                // both album rails and Uploaded drills from Artists cleanly.
                if let railHit = lastRailHit,
                   let railPos = railHit.hitIndex(col: event.col, row: event.row) {
                    let wasUploadedDrill = inUploadedDrill
                    let visBefore = visibleAlbumIndices()
                    let clickedID = railPos < visBefore.count ? currentAlbums[visBefore[railPos]].id : nil
                    let backed = handleLibraryKey(.left)
                    if let clickedID {
                        if wasUploadedDrill {
                            if let pos = artistRowPosition(.uploadedAlbum(clickedID)) {
                                nav.cursor = pos
                            }
                        } else if isAlbumRail {
                            let visAfter = visibleAlbumIndices()
                            if let matchedPos = visAfter.firstIndex(where: { currentAlbums[$0].id == clickedID }) {
                                nav.cursor = matchedPos
                            }
                        }
                    }
                    return backed == .none ? .redraw : backed
                }
                return .none
            }
            if let hit = lastRailHit,
               let index = hit.hitIndex(col: event.col, row: event.row),
               index < currentRowCount() {
                if nav.cursor == index {
                    return handleLibraryKey(.enter)
                }
                nav.cursor = index
                return .redraw
            }
            return .none
        }
    }

    private func handleLibraryKey(_ key: KeyPress) -> SceneAction {
        // Raw filter entry (fzf-style: arrows move the filtered list while typing).
        if capturing {
            switch key {
            case .enter: capturing = false
            case .escape: capturing = false; filter = ""; clampFilterCursor()
            case .up: nav.cursor = max(0, nav.cursor - 1)
            case .down: nav.cursor = min(max(0, currentRowCount() - 1), nav.cursor + 1)
            case .char(let c) where c == "\u{7F}" || c == "\u{8}":
                if !filter.isEmpty { filter.removeLast() }; clampFilterCursor()
            case .char(let c): filter.append(c); clampFilterCursor()
            case .space: filter.append(" "); clampFilterCursor()
            default: break
            }
            return .redraw
        }

        // Vim aliases: j/k/h/l/g/G/ctrl-d/ctrl-u. Applied here, after the raw
        // filter-text capture above returns, so typing an album/artist name
        // containing those letters into the filter box isn't intercepted.
        let key = vimAlias(key, listScene: true)

        // pageUp/pageDown/home/end aren't reducer keys (LibraryKey has no page
        // concept) — handled directly against nav.cursor, same idiom as the
        // filter-capture block above and the .up/.down cases in libraryReduce.
        switch key {
        case .pageUp:
            nav.cursor = max(0, nav.cursor - 10)
            return .redraw
        case .pageDown:
            nav.cursor = min(max(0, currentRowCount() - 1), nav.cursor + 10)
            return .redraw
        case .home:
            nav.cursor = 0
            return .redraw
        case .end:
            nav.cursor = max(0, currentRowCount() - 1)
            return .redraw
        default:
            break
        }

        // Combined play: Esc clears the marks first, at any level; its back
        // and leave-the-tab meanings apply only once nothing is marked. (The
        // filter's own Esc, above, still only closes the filter.)
        if case .escape = key, !marks.isEmpty {
            marks.clear()
            status.post(marksClearedLine)
            return .redraw
        }

        let libKey: LibraryKey
        switch key {
        case .up: libKey = .up
        case .down: libKey = .down
        case .enter: libKey = .enter
        case .right:
            // → drills in like Enter (vim `l` arrives here as .right),
            // symmetric with ← back — but only at levels where Enter means
            // open/drill (album rails, artist list). At the Songs list and
            // the tracks level Enter means play, so → stays a no-op.
            guard isAlbumRail || isArtistList else { return .none }
            libKey = .enter
        case .left, .escape: libKey = .back
        // Manual retry: resets the shared budget and asks tick to start exactly
        // one new load. Never blocks the input loop, and is only claimed while a
        // failure is showing, so `r` keeps any other meaning the rest of the time.
        case .char("r") where retryOffered, .char("R") where retryOffered:
            // Each backend's own retry. A Bridge failure never resets the shared
            // AppleScript budget and a Music.app failure never re-walks Bridge:
            // "press r to retry" retries the list the person is looking at.
            if songsFromBridge, isSongList, bridgeFailure != nil {
                retryBridgeSongs()
                status.post("Asking \(companionName) for your library again\u{2026}")
                return .none
            }
            // C2 item 7: a failed Bridge Albums or Artists list resets and
            // restarts only that list's own feed — never the shared budget
            // `loads` owns, which is Music.app's alone.
            if albumsSource == .bridge, isAlbumList, bridgeAlbumsFailure != nil {
                // The feed's reset drops an outstanding automatic re-read's ending, so its
                // claim goes with it (as `resetAlbumsList` pairs them), or recovery would
                // wait out the lost-outcome bound.
                albumsFeed.reset()
                albumsReread.reset()
                albumsFetchStarted = false
                inboxLock.lock(); albumsDone = false; albumsDoneFailed = false; inboxLock.unlock()
                bridgeAlbumsFailure = nil
                bridgeAlbumsStalePending = false
                bridgeAlbumsSnapshotStale = false
                status.post("Asking \(companionName) for your library again\u{2026}")
                return .none
            }
            if artistsSource == .bridge, isArtistList, bridgeArtistsFailure != nil {
                // As for Albums: the feed's reset drops an automatic re-read's ending,
                // so its claim goes with it. A walk start still waiting on its status
                // read is not this one's.
                inboxLock.lock(); artistsWalkToken += 1; inboxLock.unlock()
                artistsFeed.reset()
                artistsReread.reset()
                artistsFetchStarted = false
                inboxLock.lock(); artistsDone = false; artistsDoneFailed = false; inboxLock.unlock()
                bridgeArtistsFailure = nil
                bridgeArtistsStalePending = false
                bridgeArtistsSnapshotStale = false
                status.post("Asking \(companionName) for your library again\u{2026}")
                return .none
            }
            loads.manualRetry()
            inboxLock.lock()
            pendingReadFailed = false
            pendingExhausted = false
            restartRequested = true
            inboxLock.unlock()
            status.post("Retrying the Music library read\u{2026}")
            return .none
        case .char("m"):
            return toggleMarkUnderCursor()
        case .char("["): libKey = .switchPrev
        case .char("]"): libKey = .switchNext
        // Combined play: with marks, `p` / `s` on an album rail play the
        // marked set; with none they mean what they always did.
        case .char("p") where isAlbumRail && !marks.isEmpty, .char("P") where isAlbumRail && !marks.isEmpty:
            playMarks(shuffle: false)
            return .push(.nowPlaying)
        case .char("s") where isAlbumRail && !marks.isEmpty, .char("S") where isAlbumRail && !marks.isEmpty:
            playMarks(shuffle: true)
            return .push(.nowPlaying)
        case .char("p"), .char("P"): libKey = .play
        case .char("s"), .char("S"): libKey = .shuffle
        case .char("/"):
            // Filterable at every list level (albums, an artist's albums, artists,
            // songs); a no-op only at the tracks level.
            if isAlbumRail || isSongList || isArtistList { capturing = true; return .redraw }
            return .none
        case .char("a"), .char("A"):
            // Tier filter — Artists list only. `a` cycles All → 12"/EP → Albums.
            // Entering a filtered tier seeds the sets from the SWR cache (instant
            // first paint) and kicks the album walk if it hasn't started (the tiers
            // need album track counts, which otherwise load only when Albums is
            // opened); albums stream, so the walk corrects the seeded sets in the
            // background. Clamp the cursor — the row count can drop when a tier engages.
            guard isArtistList else { return .none }
            artistFilter = artistFilter.next
            if artistFilter != .all {
                // C2 item 8: the SWR cache is Music.app's alone. Seeding from
                // it ahead of a Bridge album load would paint Music.app
                // artist names as this tier's members until Bridge's own
                // rows land and correct them — a real (if brief) library mix.
                // Once Bridge rows exist, `epArtists`/`albumArtists` are
                // already computed live from them (the feed's drain), so this
                // seed only ever matters for the empty, not-yet-loaded case.
                if makeProvider() == nil, epArtists.isEmpty, albumArtists.isEmpty,
                   let cached = resultCache.cachedArtistTiers() {
                    epArtists = cached.ep; albumArtists = cached.albums
                }
                if !albumsFetchStarted { loadAlbums() }
            }
            clampFilterCursor()
            return .redraw
        default:
            return .none
        }

        // Back at the root level leaves the tab (mirrors PlaylistsScene's left/esc).
        if libKey == .back && nav.stack.count == 1 { return .pop }

        // The Artists list's Uploaded rows. Enter (or →) on the header opens or
        // closes it in place; `p`/`s` there play nothing and say what to do. Its
        // albums are album rows: the reducer opens and plays them as such.
        var albumRow = false
        if isArtistList {
            switch artistRowUnderCursor() {
            case .uploadedHeader?:
                switch libKey {
                case .enter:
                    uploadedExpanded.toggle()
                    return .redraw
                case .play, .shuffle:
                    status.post("Open Uploaded and pick an album")
                    return .none
                default:
                    break
                }
            case .uploadedAlbum?:
                albumRow = true
            default:
                break
            }
        }

        let count = currentRowCount()
        let sel = selectionUnderCursor()
        let (newNav, action) = libraryReduce(nav, libKey, itemCount: count, selection: sel, albumRow: albumRow)
        let subViewChanged = newNav.subView != nav.subView
        let levelChanged = newNav.stack != nav.stack
        let drilled = newNav.stack.count > nav.stack.count
        let backed = !subViewChanged && newNav.stack.count < nav.stack.count
        // What Back restores: the opened row's id and scroll. The reducer's
        // saved cursor indexes the rows as filtered at drill time, and the
        // filter is cleared below, so a filtered drill is restored by id.
        if drilled {
            drillReturns.append(DrillReturn(id: sel?.id,
                                            artistRow: isArtistList ? artistRowUnderCursor().map(artistRowIdentity) : nil,
                                            scroll: railScroll, filtered: !filter.isEmpty))
        }
        let returned = backed ? drillReturns.popLast() : nil
        if subViewChanged { drillReturns = [] }
        nav = newNav
        // Clear the filter on a level change too (drill/back), not just a sub-view
        // switch: a leftover artist-name query would otherwise narrow the drilled
        // artist's ALBUMS wrongly and keep painting a stale /query line.
        if subViewChanged || levelChanged { filter = ""; railScroll = 0; trackScroll = 0 }
        if let returned {
            // The parent list can be replaced under a drill (automatic re-read),
            // filtered or not, so the saved index is never trusted: follow the
            // opened row by id, and if it is gone keep the cursor on a real row.
            //
            // An Uploaded album opened from a filter shows only while the header
            // is open once the filter is cleared, so Back opens it.
            if case .uploadedAlbum? = returned.artistRow { uploadedExpanded = true }
            let last = max(0, currentRowCount() - 1)
            let found = returned.artistRow.map(artistRowPosition) ?? returned.id.flatMap(rowPosition(ofID:))
            if let pos = found {
                nav.cursor = pos
                railScroll = (!returned.filtered && pos == newNav.cursor) ? min(returned.scroll, last) : 0
            } else {
                nav.cursor = min(max(0, nav.cursor), last)
                railScroll = returned.filtered ? 0 : min(returned.scroll, last)
            }
        }

        execute(action)
        switch action {
        case .play, .shuffle:
            return .push(.nowPlaying)   // jump to Now Playing on a play, like Playlists
        default:
            return .redraw
        }
    }

    // MARK: action execution

    private func execute(_ action: LibraryAction) {
        switch action {
        case .fetchArtistAlbums(let artistID, _):
            loadArtistAlbums(artistID: artistID)
        case .fetchAlbumTracks(let albumID, let title, let artist):
            // A retry on Enter: clearing the failure first is what lets a
            // person retry a failed Bridge album by drilling in again,
            // without the tick-driven preview kick retrying it on every focus
            // (kickTrackFetch's own guard).
            bridgeTrackFailures.removeValue(forKey: albumID)
            // Reuse the shared cache: if the preview already loaded it, this is a
            // no-op and the tracks level paints instantly; otherwise it kicks the
            // same serial fetch and the pane shows "loading…" until it lands.
            kickTrackFetch(albumID: albumID, title: title, artist: artist, explicit: true)
        case .play(.album(let id, let title, let artist)):
            // Enter on a row in the album tracklist starts the queue AT that track
            // (nav.cursor is the track index there); elsewhere it's whole-album.
            // Addendum U: the SAME `isTracksLevel` check also decides
            // `startRequired` — a track-level `.play` (Enter, or `p` pressed
            // while browsing that row) is the person choosing exactly where
            // to start, whether `nav.cursor` happens to be 0 or not; at the
            // rail level `.play` always starts the whole album from track 1,
            // never a chosen row.
            dispatchAlbumPlay(id: id, title: title, artist: artist, shuffle: false,
                              startAt: isTracksLevel ? nav.cursor + 1 : 1, startRequired: isTracksLevel)
        case .shuffle(.album(let id, let title, let artist)):
            // Shuffle always plays the whole set in random order (D3/6.5) —
            // never a chosen start song, so never `startRequired`.
            dispatchAlbumPlay(id: id, title: title, artist: artist, shuffle: true, startAt: 1, startRequired: false)
        case .play(.song(let id, let title, let artist)):
            // Enter (and `p`) on a Songs row plays ONLY that song, whatever SpanDAC
            // advertises (Anthony, 2026-10-06 11:38: a whole-library queue takes longer
            // to prepare than MusicKit allows).
            dispatchSongPlay(id: id, title: title, artist: artist, shuffle: false)
        case .shuffle(.song(let id, let title, let artist)):
            dispatchSongPlay(id: id, title: title, artist: artist, shuffle: true)
        case .play(.artist(let id, let name)):
            dispatchArtistPlay(id: id, name: name, shuffle: false)
        case .shuffle(.artist(let id, let name)):
            dispatchArtistPlay(id: id, name: name, shuffle: true)
        case .none:
            break
        }
    }

    /// `m` on an album rail (the Albums list or an artist's albums): marks or
    /// unmarks the highlighted album, recorded with the source of the list it
    /// is on. Anywhere else `m` does nothing.
    private func toggleMarkUnderCursor() -> SceneAction {
        guard isAlbumRail, let source = currentAlbumSource else { return .none }
        let vis = visibleAlbumIndices()
        guard nav.cursor >= 0, nav.cursor < vis.count else { return .none }
        let album = currentAlbums[vis[nav.cursor]]
        marks.toggle(markedAlbum(album, source: source), source: source)
        status.post(markedCountLine(marks.count))
        return .redraw
    }

    /// An album row as a mark: on SpanDAC data it carries SpanDAC's album ID,
    /// which a marked play reads its tracks by.
    private func markedAlbum(_ album: LibraryAlbum, source: ListSource?) -> MarkedItem {
        .album(title: album.name, artist: album.artist, id: source == .bridge ? album.id : "")
    }

    /// The marked set as one queue (`playMarkedSet`).
    private func playMarks(shuffle: Bool) {
        let makeProvider = self.makeProvider
        playMarkedSet(marks.snapshot, shuffle: shuffle, backend: backend, appQueue: appQueue, routing: routing,
                      actions: actions, status: status, spanDACData: { makeProvider() != nil },
                      readers: markedSetReaders,
                      spanDAC: MarkedSetSpanDAC(makeProvider: makeProvider, handoff: handoff, sleep: warmUpSleep))
    }

    /// C3 item 5: decided by the source of the list the action came from, not
    /// by the live output alone — a stale Music.app-sourced list played while
    /// Bridge is now selected refuses, exactly as a stale Bridge-sourced one
    /// played after switching to Music.app does (rule 3, both directions).
    private func dispatchAlbumPlay(id: String, title: String, artist: String, shuffle: Bool, startAt: Int,
                                   startRequired: Bool) {
        // C-EPOCH: stamped at the keypress, the moment the person chose from
        // the list on screen; anything this play reads after it (an album's
        // tracks) is checked against it before anything plays.
        if currentAlbumSource == .bridge {
            playBridgeAlbum(albumID: id, title: title, shuffle: shuffle, startAt: startAt,
                            startRequired: startRequired, rows: bridgeTracks[id],
                            listRev: bridgeTrackRevs[id])
        } else if makeProvider() != nil {
            actions.run("Play") { throw ActionError(message: LibraryProvenance.bridgeSelectedMusicAppList) }
        } else {
            playAlbum(title: title, artist: artist, shuffle: shuffle, startAt: startAt)
        }
    }

    private func dispatchArtistPlay(id: String, name: String, shuffle: Bool) {
        // The tier on screen is part of what the row lists: in the Albums or
        // 12"/EP view the drill-in shows only that tier's albums, so play does too.
        if artistsSource == .bridge {
            playBridgeArtist(artistID: id, name: name, shuffle: shuffle, trackRange: artistFilter.trackRange)
        } else if makeProvider() != nil {
            actions.run("Play") { throw ActionError(message: LibraryProvenance.bridgeSelectedMusicAppList) }
        } else {
            playArtist(name: name, shuffle: shuffle, trackRange: artistFilter.trackRange)
        }
    }

    private func dispatchSongPlay(id: String, title: String, artist: String, shuffle: Bool) {
        if songsFromBridge, makeProvider() == nil {
            actions.run("Play") { throw ActionError(message: LibraryProvenance.musicAppSelectedBridgeList) }
            return
        }
        if !songsFromBridge, makeProvider() != nil {
            actions.run("Play") { throw ActionError(message: LibraryProvenance.bridgeSelectedMusicAppList) }
            return
        }
        playSong(id: id, title: title, artist: artist, shuffle: shuffle)
    }

    /// Whole-album (or from-a-track) play via the app-owned queue. macOS 26.x
    /// roots ANY scripted play in the whole library (probed live 2026-07-12), so
    /// native `play <tracks>` gives an all-library Up Next that wanders past the
    /// album. Instead we build an AppQueue of just the album's tracks (sourced
    /// from "Library" by position) and let the poller drive it: scoped Up Next,
    /// navigable, stops at the album's end. Autoplay (∞) must be OFF. Track-by-
    /// track, so not gapless — the accepted trade-off. On the action queue; the
    /// bulk fetch never freezes the UI and failures toast.
    // Internal, not private, so the routing binding is reachable from a test.
    //
    // C3 item 8: this is now the MUSIC.APP-SOURCED album's play path only.
    // Bridge-sourced albums play through `playBridgeAlbum`, dispatched by
    // `execute` from `currentAlbumSource`; a Music.app-sourced album played
    // while Bridge is selected refuses here (rule 3: no join, in either
    // direction) rather than resolving by title against whichever backend
    // Bridge would otherwise join to.
    func playAlbum(title: String, artist: String, shuffle: Bool, startAt: Int = 1) {
        let backend = self.backend
        let store = self.appQueue
        let routing = self.routing
        let status = self.status
        let resolve = self.resolveAlbum
        let makeProvider = self.makeProvider
        let stamp = routing.stamp
        actions.run("Play") {
            // Before any AppleScript read: a list from before the switch to
            // SpanDAC data, or a blocked stored output (C-REPAIR), refuses
            // here and reads nothing.
            try refuseOpenDataPlayBeforeReading(.libraryPlay, routing: routing, spanDACData: makeProvider() != nil)
            // Binding rule 9's named exception: the library READ stays on
            // AppleScript in BOTH modes, so the two branches resolve from the
            // same rows and cannot play a different album than the one listed.
            // A read is not a playback action, so rule 3 is untouched.
            //
            // resolveAlbumPlaybackTracks tries the strict album+artist clause first
            // (remix/compilation albums credit each track to the remixer, so
            // `album artist` catches those, and the artist clause disambiguates
            // same-named albums), then falls back to matching by album title alone
            // when the library credit has drifted from the stored album artist:
            // the pre-release "Mere Mortals" case, where the exact clause
            // matched 0 of 14 tracks. It also drops tracks Music can't play yet
            // (pre-release/removed), on which `play track` would silently no-op.
            let res = resolve(backend, title, artist)
            try require(!res.tracks.isEmpty, emptyResolutionMessage(res, name: title,
                unavailable: "'\(title)': no tracks available to play yet.",
                notFound: "Couldn't load '\(title)'."))
            do {
                // The coordinator picks the destination inside its own lock,
                // against the keypress's stamp; the row's origin is MusicTUI's
                // own data, so any other data source refuses it there.
                try routing.perform(.libraryPlay, expecting: stamp, origin: .openData(resultNumber: nil),
                    musicApp: { path in
                        guard path == .shipped else { throw ActionError(message: pickASpanDACOutput) }
                        let ordered = shuffle ? res.tracks.shuffled() : res.tracks
                        let idx = shuffle ? 1 : min(max(1, startAt), ordered.count)
                        store.set(AppQueue(playlistName: mainLibraryQueueSource, tracks: ordered, currentIndex: idx, displayName: title))
                        try require(playRequestedQueueTrack(backend: backend, appQueue: store, playlist: mainLibraryQueueSource,
                                                            position: ordered[idx - 1].index, title: title,
                                                            notice: partialAvailabilityNotice(queued: ordered.count,
                                                                                              matched: res.matched),
                                                            restore: partialAvailabilityPlayingLine(queued: ordered.count,
                                                                                                    matched: res.matched)),
                                    "Couldn't play '\(title)'.")
                        // Pre-release albums surface every planned track but only stream some;
                        // say so rather than silently playing a partial album.
                        if res.matched > ordered.count {
                            status.post("Playing \(ordered.count) of \(res.matched) — the rest aren't available yet.",
                                        untilStateChange: true)
                        }
                    },
                    source: { _ in
                        // The join is gone: a list from MusicTUI's own data
                        // never reaches SpanDAC on `(title, artist, album)`.
                        throw ActionError(message: LibraryProvenance.bridgeSelectedMusicAppList)
                    },
                    unaffected: {})
            } catch let error as SourceAppError {
                // ActionRunner prints an ActionError's message and reduces
                // anything else to "Play failed.", which would hide the
                // 100-song bound and "no unique match" alike.
                throw ActionError(message: error.message)
            }
        }
    }

    /// Play one library song as a 1-track app-owned queue — plays it and stops,
    /// instead of the old native `play some track` that dropped into the whole
    /// library and bled into Autoplay. Autoplay (∞) must be OFF. Shuffle is a
    /// no-op for a single track (the param stays for a uniform call site).
    ///
    /// **No `album` parameter.** Before C3 this needed the song's album to
    /// build Bridge's `(title, artist, album)` queue row when there was no
    /// provider; that fallback is gone (D3/C3 item 8 — a Music.app-sourced
    /// song played while Bridge is selected refuses in `dispatchSongPlay`
    /// before this function is ever called), so nothing here reads it any
    /// more. `songs[].album` still exists on the row for display.
    ///
    /// `id` is the id of whichever backend produced the row, and it is opaque
    /// here: in Bridge mode it is the MusicKit library id a Bridge page carried,
    /// and it is what plays the row. Nothing compares it to a Music.app id.
    private func playSong(id: String, title: String, artist: String, shuffle: Bool) {
        let backend = self.backend
        let store = self.appQueue
        let routing = self.routing
        let provider = makeProvider()
        let status = self.status
        let warmUpSleep = self.warmUpSleep
        let handoff = self.handoff
        let stamp = routing.stamp
        inboxLock.lock()
        let songRow = bridgeSongRowsByID[id]
        inboxLock.unlock()
        actions.run("Play") {
            // SpanDAC data: the row plays by the id SpanDAC gave it. No
            // `(title, artist, album)` triple is built, and no album is required
            // — the whole reason a row with no album used to refuse.
            if provider != nil {
                do {
                    // A cold Bridge answers a queue with `warming` rather than
                    // blocking for its drain, so the play waits on the hint
                    // exactly as the library read does — bounded, visible, and
                    // never a silent failure to play. Re-sending is safe:
                    // Bridge acquires its snapshot before it touches the player,
                    // so a queue that answered `warming` mutated nothing.
                    //
                    // **The wait is OUTSIDE `perform`, one attempt at a time.**
                    // Sleeping inside the branch would hold the coordinator's
                    // ordering lock for the whole warm-up and block every other
                    // playback action and mode switch behind it. Taking the lock
                    // per attempt also means the route is re-decided each time,
                    // which is the rule that lock exists for.
                    // Set when the output accepted the queue and the status read after it
                    // failed: the play started, unconfirmed. It is never replayed (a
                    // `warming` status after an ACCEPTED queue is not the warming above).
                    var unconfirmedPlay = false
                    try retryingWhileWarming(
                        onWarming: { _ in
                            status.post("Preparing your library \u{2014} '\(title)' will play when it's ready\u{2026}")
                        },
                        sleep: warmUpSleep) {
                        // The destination is chosen inside the coordinator's
                        // lock, against the keypress's stamp: a switch that
                        // commits between the keypress and this closure plays
                        // nothing. A SpanDAC output plays the row by its id on
                        // THAT output's client; the MusicTUI output hands the
                        // row to the hand-off (C-HANDOFF), never a title search.
                        try routing.perform(.libraryPlay, expecting: stamp, origin: .spandacLibrary,
                            musicApp: { path in
                                guard path == .handoff else { throw ActionError(message: pickASpanDACOutput) }
                                // The row SpanDAC gave; rebuilt only if the walk's
                                // record is gone, which can only lose what the
                                // hand-off needs, so it can only refuse.
                                let row = songRow ?? MusicRow(id: id, title: title, artist: artist, album: nil, kind: .song)
                                // One song, picked: unavailable refuses by name.
                                try playThroughHandoff(handoff, rows: [row], startAt: 1, startRequired: true,
                                                       shuffle: shuffle, title: title)
                            },
                            source: { client in
                                let played = try spanDACOutputPlayer(client).playReportingUnconfirmedStatus(
                                    ids: [id], startRequired: true)
                                unconfirmedPlay = played.statusUnconfirmed != nil
                                routing.recordSpanDACPlay(
                                    [songRow ?? MusicRow(id: id, title: title, artist: artist, album: nil, kind: .song)],
                                    token: played.queueToken)
                            },
                            unaffected: {})
                    }
                    if unconfirmedPlay {
                        status.post(bridgePlaylistPlayUnconfirmedMessage(
                                        name: title, skippedVideos: 0, skippedUnavailable: 0,
                                        skippedNotInLibrary: 0, skippedRepeated: 0),
                                    untilStateChange: true)
                    }
                } catch let error as MusicProviderError {
                    // Bridge's own sentence, or the footer reduces it to the
                    // four useless words "Play failed."
                    throw ActionError(message: error.errorDescription ?? "Couldn't play '\(title)' on \(companionShortName).")
                } catch let error as SourceAppError {
                    throw ActionError(message: error.message)
                }
                return
            }
            // C3 item 8: the join is gone. A song from MusicTUI's own data
            // never reaches SpanDAC: a blocked stored output refuses here,
            // before any AppleScript read, and the coordinator decides again
            // below. After this, this file sends no title-and-credit queue
            // shape at all.
            try refuseOpenDataPlayBeforeReading(.libraryPlay, routing: routing, spanDACData: false)
            // Same credit drift as playAlbum: the song row's artist is the library
            // credit and can differ from the stored credit (comma vs ampersand,
            // per-track soloists), so the strict name+artist clause matches nothing.
            // Falls back to a title-only fetch resolved in Swift, and refuses
            // rather than guesses when nothing folds.
            let res = resolveSongPlaybackTrack(backend: backend, title: title, artist: artist)
            try require(!res.tracks.isEmpty, emptyResolutionMessage(res, name: title,
                unavailable: "'\(title)' isn't available to play yet.",
                notFound: "Couldn't play '\(title)'."))
            let one = Array(res.tracks.prefix(1))
            try routing.perform(.libraryPlay, expecting: stamp, origin: .openData(resultNumber: nil),
                musicApp: { path in
                    guard path == .shipped else { throw ActionError(message: pickASpanDACOutput) }
                    store.set(AppQueue(playlistName: mainLibraryQueueSource, tracks: one, currentIndex: 1, displayName: title))
                    try require(playRequestedQueueTrack(backend: backend, appQueue: store, playlist: mainLibraryQueueSource,
                                                        position: one[0].index, title: title),
                                "Couldn't play '\(title)'.")
                },
                source: { _ in throw ActionError(message: LibraryProvenance.bridgeSelectedMusicAppList) },
                unaffected: {})
        }
    }

    /// Play every library track by one artist as an app-owned queue (scoped,
    /// navigable, stops at the end — same rationale as playAlbum). Autoplay OFF.
    // Internal, not private, so the routing binding is reachable from a test.
    //
    // C3 item 8: Music.app-sourced artists only, same as `playAlbum`.
    // Bridge-sourced artists play through `playBridgeArtist`.
    func playArtist(name: String, shuffle: Bool, trackRange: ClosedRange<Int>? = nil) {
        let backend = self.backend
        let store = self.appQueue
        let routing = self.routing
        let status = self.status
        let resolve = self.resolveArtist
        let makeProvider = self.makeProvider
        let stamp = routing.stamp
        actions.run("Play") {
            try refuseOpenDataPlayBeforeReading(.libraryPlay, routing: routing, spanDACData: makeProvider() != nil)
            // Rule 9's named exception again: the read runs in both modes.
            //
            // `name` is the library credit (album artist, else artist), and the
            // default resolver plays exactly the rows the drill-in lists under it,
            // in that order and within the tier on screen, minus tracks Music
            // silently refuses to play (`resolveListedArtistPlaybackTracks`;
            // ruling 2026-10-27 15:04).
            let res = resolve(backend, name, trackRange)
            try require(!res.tracks.isEmpty, emptyResolutionMessage(res, name: name,
                unavailable: "'\(name)': no tracks available to play yet.",
                notFound: "Couldn't load '\(name)'."))
            do {
                try routing.perform(.libraryPlay, expecting: stamp, origin: .openData(resultNumber: nil),
                    musicApp: { path in
                        guard path == .shipped else { throw ActionError(message: pickASpanDACOutput) }
                        let ordered = shuffle ? res.tracks.shuffled() : res.tracks
                        store.set(AppQueue(playlistName: mainLibraryQueueSource, tracks: ordered, currentIndex: 1, displayName: name))
                        try require(playRequestedQueueTrack(backend: backend, appQueue: store, playlist: mainLibraryQueueSource,
                                                            position: ordered[0].index, title: name,
                                                            notice: partialAvailabilityNotice(queued: ordered.count,
                                                                                              matched: res.matched),
                                                            restore: partialAvailabilityPlayingLine(queued: ordered.count,
                                                                                                    matched: res.matched)),
                                    "Couldn't play '\(name)'.")
                        if res.matched > ordered.count {
                            status.post("Playing \(ordered.count) of \(res.matched) — the rest aren't available yet.",
                                        untilStateChange: true)
                        }
                    },
                    source: { _ in
                        throw ActionError(message: LibraryProvenance.bridgeSelectedMusicAppList)
                    },
                    unaffected: {})
            } catch let error as SourceAppError {
                throw ActionError(message: error.message)
            }
        }
    }

    /// C3 item 6: whole-album (or from-a-track) play via Bridge, by the ids
    /// the rows this person was looking at carry. `rows`, when non-nil, is
    /// the already-cached list — captured on the main thread by `execute`, so
    /// it is exactly the list `nav.cursor` indexed; a fresh read only happens
    /// when nothing is cached yet.
    // Internal, not private, so it is reachable from a test.
    func playBridgeAlbum(albumID: String, title: String, shuffle: Bool, startAt: Int, startRequired: Bool,
                         rows: [MusicRow]?, listRev: String? = nil) {
        let routing = self.routing
        let status = self.status
        let makeProvider = self.makeProvider
        let sleep = self.warmUpSleep
        let handoff = self.handoff
        let stamp = routing.stamp
        actions.run("Play") {
            guard let provider = makeProvider() else {
                // MusicTUI stopped using SpanDAC for music data between the
                // keypress and this closure running: the list WAS SpanDAC's.
                throw ActionError(message: LibraryProvenance.musicAppSelectedBridgeList)
            }
            do {
                // ONE budget for the whole action (read + queue), so D5's
                // 60s is the action's total patience, not 60s per call.
                let budget = WarmUpBudget()
                let onWarming: (TimeInterval) -> Void = { _ in
                    status.post("Preparing your library \u{2014} '\(title)' will play when it's ready\u{2026}")
                }
                // A SpanDAC that plays containers whole is sent the album's id (and
                // the start row, when one was picked) with the album's `list_rev`:
                // the rev that came with the rows on screen, else `slice.listRev`
                // (no rows read, so an album over the listing's 1,000-song bound
                // plays whole too). See `planLibraryPlay`.
                let planned = try planLibraryPlay(
                    routing: routing, stamp: stamp, provider: provider, rows: rows, listRev: listRev,
                    startAt: startAt, startRequired: startRequired, shuffle: shuffle,
                    emptyMessage: "'\(title)' has no songs \(companionName) can play.",
                    readRevision: {
                        try retryingWhileWarming(budget: budget, onWarming: onWarming, sleep: sleep) {
                            try provider.listRev(kind: .album, id: albumID)
                        }
                    },
                    readRows: {
                        let list = try retryingWhileWarming(budget: budget, onWarming: onWarming, sleep: sleep) {
                            try provider.albumTracks(albumID: albumID)
                        }
                        return (list.rows, list.listRev)
                    })
                let plan = planned.plan
                let trackRows = planned.rows
                let sent = trackRows.map { bridgeQueueRows($0, shuffle: shuffle, startAt: startAt) }
                let ids = sent?.map(\.id)
                // Addendum U: how many of `ids` Bridge dropped as unavailable,
                // set only on the attempt that actually succeeds (U-R5/U-R6).
                var skippedUnavailable = 0
                // Set when the output accepted the queue and the status read after it
                // failed: the play started, unconfirmed (never an error, never replayed).
                var unconfirmedPlay = false
                var handedOff: HandoffPlayReport?
                var wholeResult: SpanDACPlayResult?
                var wholeSerial: Int?
                try retryingWhileWarming(budget: budget, onWarming: onWarming, sleep: sleep) {
                    // Stamped at the keypress: a switch that committed while
                    // the tracks were read plays nothing (C-EPOCH).
                    try routing.perform(.libraryPlay, expecting: stamp, origin: .spandacLibrary,
                        musicApp: { path in
                            guard path == .handoff else { throw ActionError(message: pickASpanDACOutput) }
                            // The hand-off needs the rows: a MusicTUI output never
                            // chose the whole-play plan, so they were read.
                            guard let trackRows else { throw ActionError(message: sourceChangedNothingPlayed) }
                            handedOff = try playThroughHandoff(handoff, rows: trackRows, startAt: startAt,
                                                               startRequired: startRequired,
                                                               shuffle: shuffle, title: title)
                        },
                        source: { client in
                            if case .whole(let start, let rev) = plan {
                                let result = try spanDACOutputPlayer(client).playLibrary(
                                    kind: .album, id: albumID, start: start, listRev: rev, shuffle: shuffle)
                                wholeResult = result
                                wholeSerial = routing.recordSpanDACPlay(trackRows ?? [], token: result.queueToken,
                                                                        listRev: rev, sentOrderUnreliable: shuffle)
                                return
                            }
                            guard let ids, let sent else { throw ActionError(message: sourceChangedNothingPlayed) }
                            let played = try spanDACOutputPlayer(client).playReportingUnconfirmedStatus(
                                ids: ids, startRequired: startRequired)
                            skippedUnavailable = played.skippedUnavailable
                            unconfirmedPlay = played.statusUnconfirmed != nil
                            // SpanDAC's `row` / `next_rows` index the request sent, but a status
                            // without `next_rows` would list a song it left out: an order the
                            // sent rows cannot stand in for when it left any out.
                            routing.recordSpanDACPlay(sent, token: played.queueToken,
                                                      sentOrderUnreliable: played.skippedUnavailable > 0)
                        },
                        unaffected: {})
                }
                if let handedOff {
                    status.post(LibraryProvenance.playingOnMusicTUI(title, report: handedOff),
                                untilStateChange: handedOff.notice != nil)
                    return
                }
                if let wholeResult {
                    // Nothing was cached, so no rows were recorded: read them after the
                    // play, off this action, so Up Next has a list to index.
                    if trackRows == nil, let wholeSerial {
                        fillUpNextRowsInBackground(routing: routing, serial: wholeSerial, token: wholeResult.queueToken) { stillNeeded in
                            let list = try retryingWhileWarming(sleep: sleep) {
                                guard stillNeeded() else { throw UpNextFillStopped() }
                                return try provider.albumTracks(albumID: albumID)
                            }
                            return (list.rows, list.listRev)
                        }
                    }
                    status.post(bridgeWholePlayMessage(name: title, result: wholeResult),
                                untilStateChange: bridgeWholePlayNeedsAttention(wholeResult))
                    return
                }
                if unconfirmedPlay {
                    status.post(bridgePlaylistPlayUnconfirmedMessage(
                                    name: title, skippedVideos: 0, skippedUnavailable: skippedUnavailable,
                                    skippedNotInLibrary: 0, skippedRepeated: 0),
                                untilStateChange: true)
                    return
                }
                let queuedCount = (ids?.count ?? 0) - skippedUnavailable
                var footer = "Playing '\(title)' on \(companionShortName) \u{2014} \(queuedCount) tracks."
                if skippedUnavailable > 0 { footer += " " + bridgeUnavailableSongsNotice(skippedUnavailable) }
                status.post(footer, untilStateChange: skippedUnavailable > 0)
            } catch let error as MusicProviderError {
                throw ActionError(message: error.errorDescription ?? "Couldn't play '\(title)' on \(companionShortName).")
            } catch let error as SourceAppError {
                throw ActionError(message: error.message)
            }
        }
    }

    /// C3 item 7, reshaped by the ruling of 2026-10-27 15:04: an artist plays
    /// exactly the albums listed under them. The artist's albums are read (the
    /// drill-in need not have been opened), scoped to `trackRange` as the drill-in
    /// is, and each listed album's tracks are read and queued in listed order as
    /// one id list. Never SpanDAC's own artist play, which follows Apple's
    /// artist-songs relationship and so can play appearances on other people's
    /// albums and every tier. A failed read refuses the whole play.
    // Internal, not private, so it is reachable from a test.
    func playBridgeArtist(artistID: String, name: String, shuffle: Bool, trackRange: ClosedRange<Int>? = nil) {
        let routing = self.routing
        let status = self.status
        let makeProvider = self.makeProvider
        let sleep = self.warmUpSleep
        let handoff = self.handoff
        let stamp = routing.stamp
        actions.run("Play") {
            guard let provider = makeProvider() else {
                throw ActionError(message: LibraryProvenance.musicAppSelectedBridgeList)
            }
            do {
                let budget = WarmUpBudget()
                let onWarming: (TimeInterval) -> Void = { _ in
                    status.post("Preparing your library \u{2014} '\(name)' will play when it's ready\u{2026}")
                }
                let stillCurrent = { routing.playOutputKind(expecting: stamp) != .stale }
                // Every read is fenced on both sides, inside the warming retry: a
                // source change is reported as one, never as a read that failed or
                // went on warming after it (Codex 13).
                func fenced<T>(_ read: () throws -> T) throws -> T {
                    try retryingWhileWarming(budget: budget, onWarming: onWarming, sleep: sleep) {
                        guard stillCurrent() else { throw ActionError(message: sourceChangedNothingPlayed) }
                        let answer: T
                        do { answer = try read() } catch {
                            guard stillCurrent() else { throw ActionError(message: sourceChangedNothingPlayed) }
                            throw error
                        }
                        guard stillCurrent() else { throw ActionError(message: sourceChangedNothingPlayed) }
                        return answer
                    }
                }
                let albums = try fenced { try provider.artistAlbums(artistID: artistID) }
                let listed = try listedArtistAlbumRows(
                    albums: albums, trackRange: trackRange, name: name, stillCurrent: stillCurrent,
                    readTracks: { albumID in try fenced { try provider.albumTracks(albumID: albumID) } },
                    rereadAlbums: { try fenced { try provider.artistAlbums(artistID: artistID) } })
                // The rows are given, so no revision is read and the plan is the id
                // list: there is no SpanDAC container that is exactly these albums.
                let planned = try planLibraryPlay(
                    routing: routing, stamp: stamp, provider: provider, rows: listed, listRev: nil,
                    startAt: 1, startRequired: false, shuffle: shuffle,
                    emptyMessage: "'\(name)' has no songs \(companionName) can play.",
                    readRevision: { throw ActionError(message: sourceChangedNothingPlayed) },
                    readRows: { (listed, nil) })
                let songRows = planned.rows ?? listed
                let sent = bridgeQueueRows(songRows, shuffle: shuffle, startAt: 1)
                let ids = sent.map(\.id)
                // Addendum U: same as playBridgeAlbum above. An artist play is
                // always whole-collection — there is no track-level entry for
                // an artist, so `startRequired` is always false.
                var skippedUnavailable = 0
                // As the album play above: an accepted queue whose status read failed.
                var unconfirmedPlay = false
                var handedOff: HandoffPlayReport?
                try retryingWhileWarming(budget: budget, onWarming: onWarming, sleep: sleep) {
                    try routing.perform(.libraryPlay, expecting: stamp, origin: .spandacLibrary,
                        musicApp: { path in
                            guard path == .handoff else { throw ActionError(message: pickASpanDACOutput) }
                            handedOff = try playThroughHandoff(handoff, rows: songRows, startAt: 1,
                                                               startRequired: false,
                                                               shuffle: shuffle, title: name)
                        },
                        source: { client in
                            let played = try spanDACOutputPlayer(client).playReportingUnconfirmedStatus(
                                ids: ids, startRequired: false)
                            skippedUnavailable = played.skippedUnavailable
                            unconfirmedPlay = played.statusUnconfirmed != nil
                            // SpanDAC's `row` / `next_rows` index the request sent, but a status
                            // without `next_rows` would list a song it left out: an order the
                            // sent rows cannot stand in for when it left any out.
                            routing.recordSpanDACPlay(sent, token: played.queueToken,
                                                      sentOrderUnreliable: played.skippedUnavailable > 0)
                        },
                        unaffected: {})
                }
                if let handedOff {
                    status.post(LibraryProvenance.playingOnMusicTUI(name, report: handedOff),
                                untilStateChange: handedOff.notice != nil)
                    return
                }
                if unconfirmedPlay {
                    status.post(bridgePlaylistPlayUnconfirmedMessage(
                                    name: name, skippedVideos: 0, skippedUnavailable: skippedUnavailable,
                                    skippedNotInLibrary: 0, skippedRepeated: 0),
                                untilStateChange: true)
                    return
                }
                let queuedCount = ids.count - skippedUnavailable
                var footer = "Playing '\(name)' on \(companionShortName) \u{2014} \(queuedCount) tracks."
                if skippedUnavailable > 0 { footer += " " + bridgeUnavailableSongsNotice(skippedUnavailable) }
                status.post(footer, untilStateChange: skippedUnavailable > 0)
            } catch let error as MusicProviderError {
                throw ActionError(message: error.errorDescription ?? "Couldn't play '\(name)' on \(companionShortName).")
            } catch let error as SourceAppError {
                throw ActionError(message: error.message)
            }
        }
    }

    // MARK: level helpers

    /// Whether `r` means anything right now. Either backend can be the one
    /// offering it, and neither answers for the other.
    private var retryOffered: Bool {
        readFailed
            || (songsFromBridge && isSongList && bridgeFailure != nil)
            || (albumsSource == .bridge && isAlbumList && bridgeAlbumsFailure != nil)
            || (artistsSource == .bridge && isArtistList && bridgeArtistsFailure != nil)
    }

    private var isAlbumList: Bool { if case .albumList = nav.current { return true }; return false }
    private var isSongList: Bool { if case .songList = nav.current { return true }; return false }
    private var isArtistList: Bool { if case .artistList = nav.current { return true }; return false }
    private var isTracksLevel: Bool { if case .tracks = nav.current { return true }; return false }
    /// True at either album-rail level: the Albums root or an artist's albums.
    /// Both drive the same three-zone rail·hero·preview render + preview kick.
    private var isAlbumRail: Bool {
        switch nav.current { case .albumList, .artistAlbums: return true; default: return false }
    }

    /// The album collection backing the rail/hero/preview at the current level.
    /// In the Artists sub-view (both .artistAlbums and the .tracks below it) that's
    /// the drilled artist's albums; otherwise the whole-library albums.
    private var currentAlbums: [LibraryAlbum] {
        nav.subView == .artists && !inUploadedDrill ? artistAlbums : albums
    }

    /// Which library the album rail/hero/preview at the CURRENT level is
    /// showing (C3 item 1). At `.albumList` it's `albumsSource`. At
    /// `.artistAlbums`, and at `.tracks` inside the Artists sub-view, it's
    /// `artistsSource` (an artist's albums are Artists' rows, not Albums').
    /// At `.tracks` inside the Albums sub-view it's `albumsSource`. `nil`
    /// (the Songs sub-view, or nothing drilled) means the question does not
    /// apply here.
    private var currentAlbumSource: ListSource? {
        switch nav.current {
        case .albumList:
            return albumsSource
        case .artistAlbums:
            return artistsSource
        case .tracks:
            return nav.subView == .artists && !inUploadedDrill ? artistsSource : albumsSource
        case .artistList:
            // An Uploaded album row plays as the Albums row it is.
            if case .uploadedAlbum? = artistRowUnderCursor() { return albumsSource }
            return nil
        default:
            return nil
        }
    }

    /// The drilled artist's name, if we're anywhere inside an artist (.artistAlbums
    /// or the .tracks under it). Read from the stack so it survives the drill into
    /// tracks. nil at .artistList / in other sub-views → no breadcrumb.
    private func breadcrumbArtistName() -> String? {
        for level in nav.stack {
            if case .artistAlbums(_, let name) = level { return name }
        }
        return nil
    }

    /// The drilled artist's id (from the stack's .artistAlbums level), or nil when
    /// not inside an artist. Used to reject stale artist-album fetches in tick.
    private func currentArtistID() -> String? {
        for level in nav.stack {
            if case .artistAlbums(let id, _) = level { return id }
        }
        return nil
    }

    private func currentRowCount() -> Int {
        switch nav.current {
        case .albumList, .artistAlbums: return visibleAlbumIndices().count
        case .songList: return visibleSongIndices().count
        case .artistList: return visibleArtistRows().count
        case .tracks(let id, _, _): return trackCache[id]?.count ?? 0
        }
    }

    private func selectionUnderCursor() -> LibrarySelection? {
        switch nav.current {
        case .albumList, .artistAlbums:
            let vis = visibleAlbumIndices()
            guard nav.cursor >= 0, nav.cursor < vis.count else { return nil }
            let a = currentAlbums[vis[nav.cursor]]
            return LibrarySelection(id: a.id, primary: a.name, secondary: a.artist)
        case .artistList:
            switch artistRowUnderCursor() {
            case .artist(let i)?:
                return LibrarySelection(id: artists[i].id, primary: artists[i].name, secondary: "")
            case .uploadedAlbum(let i)?:
                return LibrarySelection(id: albums[i].id, primary: albums[i].name, secondary: albums[i].artist)
            // The header is no row to open or play; `handle` answers it itself.
            case .uploadedHeader?, nil:
                return nil
            }
        case .songList:
            let vis = visibleSongIndices()
            guard nav.cursor >= 0, nav.cursor < vis.count else { return nil }
            let s = songs[vis[nav.cursor]]
            return LibrarySelection(id: s.id, primary: s.title, secondary: s.artist)
        case .tracks(let albumID, let albumTitle, let artist):
            // The reducer plays the album (from the level's stored identity) and
            // ignores the selection's contents at this level, but its Enter path
            // still guards on selection != nil — so hand back the album identity.
            return LibrarySelection(id: albumID, primary: albumTitle, secondary: artist)
        }
    }

    /// Where the album or artist `id` sits in the rows now showing, nil when it is gone.
    private func rowPosition(ofID id: String) -> Int? {
        switch nav.current {
        case .albumList, .artistAlbums: return visibleAlbumIndices().firstIndex { currentAlbums[$0].id == id }
        case .artistList: return artistRowPosition(.artist(id))
        default: return nil
        }
    }

    private func visibleAlbumIndices() -> [Int] {
        // An Uploaded album's tracks: the rail beside them is the Uploaded albums,
        // in the order the header lists them.
        if inUploadedDrill { return uploadedOrder }
        // Tier-scope the drilled album list to match the tier you came from (Albums
        // view → 6+ albums, 12"/EP → 2–5), so an artist's albums don't mix tiers on
        // drill-in. Only in the Artists sub-view and only when a tier is active; the
        // Albums root sub-view has no tier.
        let range = (nav.subView == .artists) ? artistFilter.trackRange : nil
        return filteredAlbumIndices(albums: currentAlbums, trackRange: range, filter: filter)
    }

    private func visibleArtistIndices() -> [Int] {
        let tierSet: Set<String>?
        switch artistFilter {
        case .all: tierSet = nil
        case .epOr12: tierSet = epArtists
        case .albums: tierSet = albumArtists
        }
        return filteredArtistIndices(artists: artists, albumArtistNames: tierSet, filter: filter)
    }

    /// The Artists list as shown: the tier's artists, then the Uploaded header
    /// (and its albums) where it applies (`artistListRows`).
    private func visibleArtistRows() -> [ArtistListRow] {
        artistListRows(artistIndices: visibleArtistIndices(), albums: albums, uploaded: uploadedOrder,
                       showUploaded: showsUploadedHeader(tier: artistFilter, albumsFromSpanDAC: albumsSource == .bridge,
                                                         albumsLoaded: albumsLoaded),
                       expanded: uploadedExpanded, filter: filter)
    }

    private func artistRowUnderCursor() -> ArtistListRow? {
        let rows = visibleArtistRows()
        return nav.cursor >= 0 && nav.cursor < rows.count ? rows[nav.cursor] : nil
    }

    private func artistRowIdentity(_ row: ArtistListRow) -> ArtistRowIdentity {
        switch row {
        case .artist(let i): return .artist(artists[i].id)
        case .uploadedHeader: return .uploadedHeader
        case .uploadedAlbum(let i): return .uploadedAlbum(albums[i].id)
        }
    }

    /// Where the row `id` is in the Artists list now showing, nil when it is gone.
    private func artistRowPosition(_ id: ArtistRowIdentity) -> Int? {
        visibleArtistRows().firstIndex { artistRowIdentity($0) == id }
    }

    /// After the Artists list's rows were replaced or moved: back onto the row
    /// `anchor` names, and if it is gone, onto a real row.
    private func followArtistRow(_ anchor: ArtistRowIdentity?) {
        if let anchor, let pos = artistRowPosition(anchor) { nav.cursor = pos; return }
        let count = visibleArtistRows().count
        if nav.cursor >= count { nav.cursor = max(0, count - 1); railScroll = 0 }
    }

    /// At the tracks of an album opened from the Artists list's Uploaded header:
    /// the only `.tracks` directly under `.artistList`. That album is an Albums
    /// row (`albums`, `albumsSource`, the Albums epoch and covers), not an artist's.
    private var inUploadedDrill: Bool {
        nav.subView == .artists && nav.stack.count == 2 && isTracksLevel
    }

    private func visibleSongIndices() -> [Int] {
        guard !filter.isEmpty else { return Array(0..<songs.count) }
        let q = filter.lowercased()
        return (0..<songs.count).filter {
            "\(songs[$0].title) \(songs[$0].artist)".lowercased().contains(q)
        }
    }

    /// Clamp the cursor to the current level's filtered row count. Used by the
    /// filter-capture path, which is shared by the album and song lists.
    private func clampFilterCursor() {
        let count = currentRowCount()
        if nav.cursor >= count { nav.cursor = max(0, count - 1) }
        railScroll = 0
    }

    /// The cover target for `a`, only where SpanDAC's covers are in scope: the
    /// top-level Albums list, or the tracks view of an album opened from it; and,
    /// in the Artists sub-view, the open artist's albums rail or the tracks view of
    /// an album opened from it. Bridge must be the list's source and a generation
    /// and instance applied. The Artists list and Songs are never in scope.
    private func coverTarget(for a: LibraryAlbum) -> LibraryCoverFetcher.Target? {
        guard currentAlbumSource == .bridge else { return nil }
        // An Uploaded album's tracks view is the Albums list's, one level down.
        switch inUploadedDrill ? .albums : nav.subView {
        case .albums:
            guard isAlbumList || (isTracksLevel && nav.stack.count == 2),
                  let generation = bridgeAlbumsGeneration, let instance = bridgeAlbumsInstance
            else { return nil }
            return LibraryCoverFetcher.Target(owner: .libraryAlbums, kind: .album, id: a.id,
                                              generation: generation, libraryInstance: instance,
                                              dataEpoch: routing.dataEpoch)
        case .artists:
            let inRail: Bool
            if case .artistAlbums = nav.current { inRail = true } else { inRail = false }
            guard inRail || (isTracksLevel && nav.stack.count == 3),
                  let generation = bridgeArtistAlbumsGeneration, let instance = bridgeArtistAlbumsInstance
            else { return nil }
            return LibraryCoverFetcher.Target(owner: .libraryArtistAlbums, kind: .album, id: a.id,
                                              generation: generation, libraryInstance: instance,
                                              dataEpoch: routing.dataEpoch)
        case .songs:
            return nil
        }
    }

    /// A SpanDAC library refresh moves its snapshot's generation, and this list is
    /// load-once, so every cover asked under the rows on screen is refused as
    /// `stale_generation` from then on. A SpanDAC restart is the other way the list
    /// is left behind: the new process has a new library instance, the fetcher
    /// (rightly) asks for nothing under the old one, and no refusal ever arrives, so
    /// the readiness it reads for the focused row is the only sign. When the
    /// fetcher says either is the case for the list on screen, read it again in
    /// place, once per list (stale generation) or per pair of instances (restart):
    /// `BridgeListFeed.refresh`, the machinery `r` uses in Playlists, with nothing
    /// to ask SpanDAC and nothing to say. It posts ONE `reasked` replacement, which
    /// the drain applies like any re-ask: by row id at the root list (the cursor
    /// stays on its album), silently underneath when a tracks view is open. A failed
    /// or superseded read leaves the list and the gradient as they were; a read
    /// that FAILS is asked again after a delay, a bounded few times (`ListReread`),
    /// and one that succeeds is not asked again unless the list changes. A re-ask of the list's own (it was
    /// read while SpanDAC was still draining) that is running, or has posted and not
    /// been drained, is JOINED rather than taken over: one walk at a time, and the
    /// re-ask's read after the drain is the one that lands.
    private func rereadAlbumsIfStale(_ covers: LibraryCoverFetcher) {
        guard albumsSource == .bridge, let generation = bridgeAlbumsGeneration,
              let instance = bridgeAlbumsInstance else { return }
        let applied = LibraryCoverFetcher.StaleList(generation: generation, libraryInstance: instance)
        let ready = covers.readinessInstance()
        let at = now()
        let due = albumsReread.due(applied: applied, staleRefusal: covers.staleList(for: .libraryAlbums),
                                   readyInstance: ready, now: at)
        guard due.any else { return }
        let ticket = albumsReread.began(due, now: at)
        let reread = albumsReread
        switch albumsFeed.refresh(end: { reread.finished(ticket, succeeded: $0 != .readFailed) },
                                 // A person's `r` takes this read over and its `end` never comes.
                                 displaced: { reread.release(ticket) }, joinReask: true) {
        case .started, .tookOver: break
        // A walk or a person's refresh is running, or the list's own re-ask is (or has
        // just posted): it lands its own rows, and a second walk beside it would only
        // add load while SpanDAC drains. Ask again on a later tick if the list is
        // still the one left behind.
        case .busy, .alreadyRefreshing, .joined: reread.release(ticket)
        }
    }

    /// `rereadAlbumsIfStale` for the open artist's albums, which are read again on
    /// every open but not while open: a SpanDAC refresh moves the snapshot under the
    /// rows on screen (every cover is refused as `stale_generation`), and a restart
    /// leaves them under an instance no readiness names. When the fetcher says
    /// either, read the list once more in place: one read on a worker, posted to the
    /// same inbox a first read uses, so the drain keeps the cursor on its album by
    /// id and sets the new pair. Once per successful read, and a bounded, delayed retry after a
    /// failed one or a discarded reply (`ListReread`); the rows and the gradient stay
    /// as they were meanwhile.
    private func rereadArtistAlbumsIfStale(_ covers: LibraryCoverFetcher) {
        guard artistsSource == .bridge, nav.subView == .artists, let artistID = currentArtistID(),
              let generation = bridgeArtistAlbumsGeneration, let instance = bridgeArtistAlbumsInstance
        else { return }
        let applied = LibraryCoverFetcher.StaleList(generation: generation, libraryInstance: instance)
        let ready = covers.readinessInstance()
        let at = now()
        let due = artistAlbumsReread.due(applied: applied, staleRefusal: covers.staleList(for: .libraryArtistAlbums),
                                         readyInstance: ready, now: at)
        guard due.any, let provider = makeProvider() else { return }
        inboxLock.lock()
        let epoch = artistsSourceEpoch
        let token = artistAlbumsReaskToken
        // The artist's own re-ask (it was read while SpanDAC drained) is running, or
        // has posted its list and the drain has not applied it: that read is newer
        // than the rows on screen and lands by itself. Join it, one read at a time;
        // nothing is claimed, so a later tick asks again if the list is still behind.
        let joined = artistAlbumsReaskRunning == token || artistAlbumsInbox?.artistID == artistID
        inboxLock.unlock()
        if joined { return }
        let ticket = artistAlbumsReread.began(due, now: at)
        let reread = artistAlbumsReread
        let ref = WeakScene(self)
        Thread.detachNewThread {
            // A read that fails, or whose reply is discarded (the focus moved, the
            // tab stopped ticking), is a failed attempt: retried after a delay.
            var posted = false
            defer { reread.finished(ticket, succeeded: posted) }
            guard let list = try? provider.artistAlbums(artistID: artistID), let scene = ref.scene else { return }
            scene.inboxLock.lock()
            // The claim too: a read the retry bound has expired is no longer this
            // list's attempt, and its rows must not land over its replacement's.
            if scene.artistsSourceEpoch == epoch, scene.artistAlbumsReaskToken == token, scene.tabIsLiveLocked(),
               reread.isActive(ticket) {
                scene.artistAlbumsInbox = (artistID, epoch, Self.libraryAlbums(from: list),
                                           LibraryReask.flagged(list), list.generation, list.libraryInstance)
                posted = true
            }
            scene.inboxLock.unlock()
        }
    }

    /// The Artists list is load-once and has no covers, and SpanDAC's artist pages
    /// name no library instance, so nothing the Albums re-read hears ever speaks for
    /// it. Instead, while SpanDAC's Artists is the sub-view on screen (its list or
    /// an artist opened from it), the scene reads SpanDAC's own refresh record
    /// (`slice.status`) on a worker: one read at a time, every
    /// `artistsStatusInterval` seconds, at once on coming back to the view, and at
    /// once on coming back to the tab only after an absence longer than the tick
    /// heartbeat's liveness window (a shorter visit waits for the next regular
    /// read); never off it, and never on the render.
    ///
    /// A checkpoint is the process answering and the ticket of the latest rebuild it
    /// reports ended. A new process (a restart: its record starts empty and its
    /// tickets may repeat the old one's numbers) or a newly ended ticket (installed,
    /// or failed or cancelled, taken conservatively) is a checkpoint the rows have
    /// not been read for. So is the first one seen over rows whose walk got no
    /// checkpoint of its own before it (`startArtistsWalk`): one conservative
    /// re-read. Page generations are never compared.
    ///
    /// The re-read is the Albums one (`rereadAlbumsIfStale`): `BridgeListFeed.refresh`
    /// joining the list's own re-ask, posting ONE `reasked` replacement that the
    /// drain applies by artist id at the root and silently under a drill (Back
    /// follows the opened artist by id; that artist's albums and tracks are not
    /// read again). The checkpoint is captured before the read is asked for and only
    /// it is marked read (`ListReread`, which also bounds a failing read's retries),
    /// so one seen while that read is held stays due and earns exactly one more. A
    /// status read that fails backs off, capped; one that names no process (an older
    /// SpanDAC) is a no-op that turns the watch off until the view is shown again.
    private func watchArtistsRefresh(returnedToTab: Bool) {
        let watching = artistsSource == .bridge && nav.subView == .artists && artistsLoaded
            && bridgeArtistsFailure == nil
        let restarted = watching != artistsWatching || (watching && returnedToTab)
        inboxLock.lock()
        // Stopped or (re)started: whatever was asked or posted before is dropped.
        if restarted { artistsStatusSerial += 1; artistsStatusInbox = nil }
        let landed = artistsStatusInbox; artistsStatusInbox = nil
        let inFlight = artistsStatusInFlight
        let serial = artistsStatusSerial
        let epoch = artistsSourceEpoch
        inboxLock.unlock()
        if restarted {
            artistsCheckpoint = nil; artistsStatusDueAt = nil
            artistsStatusFailures = 0; artistsStatusUnsupported = false
        }
        artistsWatching = watching
        guard watching else { return }
        let at = now()
        switch landed {
        case .observed(let checkpoint)?:
            artistsCheckpoint = checkpoint
            artistsStatusFailures = 0
            artistsStatusDueAt = at.addingTimeInterval(Self.artistsStatusInterval)
        case .unsupported?:
            artistsStatusUnsupported = true
            artistsCheckpoint = nil
        case .failed?:
            artistsStatusFailures += 1
            artistsStatusDueAt = at.addingTimeInterval(
                min(Self.artistsStatusInterval * pow(3, Double(artistsStatusFailures)), Self.artistsStatusBackoffCap))
        case nil:
            break
        }
        if !artistsStatusUnsupported, !inFlight, at >= (artistsStatusDueAt ?? .distantPast),
           let provider = makeProvider() {
            readArtistsStatus(provider: provider, serial: serial, epoch: epoch)
        }
        rereadArtistsIfDue(at: at)
    }

    /// Starts the SpanDAC Artists walk, with one `slice.status` read before it so the
    /// rows it brings have a checkpoint and launch reads the list once, not twice.
    ///
    /// The status read is answered BEFORE the walk asks for its first page, so the
    /// rows are at least as fresh as what it names, and that checkpoint is recorded as
    /// read for (`ListReread.satisfied`). A refresh that ends during the walk is a
    /// newer checkpoint the watch sees afterwards: one re-read. The read is bounded
    /// (`artistsBaselineWait`): one that has not answered by then, fails, or names no
    /// process gives no baseline and the walk starts anyway, which leaves the watch's
    /// first checkpoint its one conservative re-read. It is the watch's one read in
    /// flight; if one is already out, the walk starts at once with no baseline. The
    /// walk is started on the waiting thread only if this start is still the current
    /// one (Artists epoch and walk token, checked and acted on under `inboxLock`, which
    /// a reset takes to move them before it resets the feed or the record).
    private func startArtistsWalk(provider: MusicDataProvider) {
        let feed = artistsFeed
        let reread = artistsReread
        inboxLock.lock()
        artistsWalkToken += 1
        let token = artistsWalkToken
        let epoch = artistsSourceEpoch
        let asks = !artistsStatusInFlight
        if asks { artistsStatusInFlight = true }
        inboxLock.unlock()
        guard asks else { feed.start(); return }
        let ref = WeakScene(self)
        Thread.detachNewThread {
            let answer = ArtistsStatusAnswer()
            Thread.detachNewThread {
                let read: ArtistsStatusRead
                do { read = Self.artistsStatusRead(try provider.libraryRefreshStatus()) } catch { read = .failed }
                let scene = ref.scene
                scene?.inboxLock.lock(); scene?.artistsStatusInFlight = false; scene?.inboxLock.unlock()
                answer.give(read)
                scene?.artistsStatusReadFinishedForTest?()
            }
            let read = answer.wait(Self.artistsBaselineWait)
            guard let scene = ref.scene else { return }
            scene.inboxLock.lock()
            if scene.artistsSourceEpoch == epoch, scene.artistsWalkToken == token {
                if case .observed(let checkpoint)? = read { reread.satisfied(checkpoint) }
                feed.start()
            }
            scene.inboxLock.unlock()
        }
    }

    /// A status read's answer, handed from its thread to the one waiting on it.
    private final class ArtistsStatusAnswer {
        private let lock = NSLock()
        private let given = DispatchSemaphore(value: 0)
        private var read: ArtistsStatusRead?
        func give(_ r: ArtistsStatusRead) { lock.lock(); read = r; lock.unlock(); given.signal() }
        /// The answer if it came within `seconds`, else nil.
        func wait(_ seconds: TimeInterval) -> ArtistsStatusRead? {
            guard given.wait(timeout: .now() + seconds) == .success else { return nil }
            lock.lock(); defer { lock.unlock() }; return read
        }
    }

    /// One `slice.status` read for the Artists watch, on its own thread. Its reply
    /// is posted only if the watch is still the one it was asked for (serial), on
    /// the same list (epoch), with the tab still ticking; it clears the in-flight
    /// mark whatever became of the reply.
    private func readArtistsStatus(provider: MusicDataProvider, serial: Int, epoch: Int) {
        inboxLock.lock(); artistsStatusInFlight = true; inboxLock.unlock()
        let ref = WeakScene(self)
        Thread.detachNewThread {
            let read: ArtistsStatusRead
            do { read = Self.artistsStatusRead(try provider.libraryRefreshStatus()) } catch { read = .failed }
            guard let scene = ref.scene else { return }
            scene.inboxLock.lock()
            scene.artistsStatusInFlight = false
            if scene.artistsStatusSerial == serial, scene.artistsSourceEpoch == epoch, scene.tabIsLiveLocked() {
                scene.artistsStatusInbox = read
            }
            scene.inboxLock.unlock()
            scene.artistsStatusReadFinishedForTest?()
        }
    }

    /// The checkpoint a status names: `library_instance` (else the rebuild record's
    /// own process), and that record's ticket when it is that process's. No process
    /// at all is a SpanDAC that does not report one.
    private static func artistsStatusRead(_ status: SpanDACLibraryRefreshStatus) -> ArtistsStatusRead {
        guard let instance = status.libraryInstance ?? status.completion?.instance else { return .unsupported }
        let ticket = status.completion.flatMap { $0.instance == instance ? $0.ticket : nil }
        return .observed(.refreshed(instance: instance, ticket: ticket))
    }

    /// Reads the Artists list again for the latest checkpoint, unless it has been
    /// read for already, is being read for, or is waiting out a failed read's delay.
    /// The claim is handed back whenever the feed takes no read (a walk, a refresh
    /// or the list's own re-ask is running, and lands its own rows), so a later tick
    /// asks again; `end` and `displaced` run under the feed's lock and touch only
    /// the claim.
    private func rereadArtistsIfDue(at: Date) {
        guard let checkpoint = artistsCheckpoint else { return }
        let due = artistsReread.due(checkpoint, now: at)
        guard due.any else { return }
        let ticket = artistsReread.began(due, now: at)
        let reread = artistsReread
        switch artistsFeed.refresh(end: { reread.finished(ticket, succeeded: $0 != .readFailed) },
                                   displaced: { reread.release(ticket) }, joinReask: true) {
        case .started, .tookOver: break
        case .busy, .alreadyRefreshing, .joined: reread.release(ticket)
        }
    }

    private func focusedAlbum() -> LibraryAlbum? {
        let src = currentAlbums
        switch nav.current {
        case .albumList, .artistAlbums:
            let vis = visibleAlbumIndices()
            guard nav.cursor >= 0, nav.cursor < vis.count else { return nil }
            return src[vis[nav.cursor]]
        case .tracks(let albumID, let albumTitle, let artist):
            return src.first { $0.id == albumID } ?? LibraryAlbum(id: albumID, name: albumTitle, artist: artist, trackCount: 0)
        default:
            return nil
        }
    }

    // MARK: render helpers

    private func subViewName(_ sv: LibrarySubView) -> String {
        librarySubViewLabel(sv)
    }

    /// True while this tab is showing MORE THAN ONE library: some list here is
    /// Bridge's and some Music.app's. Since D1 that can be Songs alongside a
    /// Music.app-sourced Albums/Artists only in the narrow window right after
    /// a provenance switch, before the lazy loaders have picked their branch
    /// (`applyProvenance` resets `*Source` to nil, and the SAME tick's lazy
    /// load fills it back in — see D7). In steady state Albums and Artists
    /// follow Songs to whichever library is selected.
    private var tabShowsTwoLibraries: Bool { songsFromBridge || routing.data == .spandacMac }

    /// Which library the showing list is reading, and how big it is once that is
    /// known.
    ///
    /// **Required by the design, not decoration.** A list that named neither
    /// library would be telling a person the same thing whichever one it
    /// happened to be showing. **No count is invented**: every branch shows
    /// the backend's own count — Bridge's wire `total` first, else the rows
    /// in hand once THAT list's own read is done — never a number computed
    /// here.
    private func librarySourceLine() -> String? {
        switch nav.subView {
        case .songs:
            guard songsFromBridge else { return nil }
            return sourceLine("Songs", "\(companionName) library",
                              count: bridgeSongTotal ?? (songsLoaded ? songs.count : nil))
        case .albums:
            switch albumsSource {
            case .bridge:
                return sourceLine("Albums", "\(companionName) library",
                                  count: bridgeAlbumTotal ?? (albumsLoaded ? albums.count : nil))
            case .musicApp:
                guard tabShowsTwoLibraries else { return nil }
                return sourceLine("Albums", "\(musicTUIOutputName) library", count: albumsLoaded ? albums.count : nil)
            case nil:
                return nil   // hasn't picked a branch yet this session
            }
        case .artists:
            // Drilled into one artist the rows are that artist's albums, so the
            // artist count would be a number about a different list. Left off
            // rather than made up — "Artists count shows only at the list level".
            switch artistsSource {
            case .bridge:
                return sourceLine("Artists", "\(companionName) library",
                                  count: (isArtistList && artistsLoaded) ? (bridgeArtistTotal ?? artists.count) : nil)
            case .musicApp:
                guard tabShowsTwoLibraries else { return nil }
                return sourceLine("Artists", "\(musicTUIOutputName) library",
                                  count: (isArtistList && artistsLoaded) ? artists.count : nil)
            case nil:
                return nil
            }
        }
    }

    private func sourceLine(_ list: String, _ library: String, count: Int?) -> String {
        guard let count else { return "\(list) \u{2014} \(library)" }
        return "\(list) \u{2014} \(library) (\(groupedCount(count)))"
    }

    private func subViewHeader(segments: [SubViewHeaderSegment]) -> String {
        var out = ""
        for seg in segments {
            if seg.subView == nav.subView {
                out += "\(ANSICode.bold)\(ANSICode.cyan)\(seg.text)\(ANSICode.reset)"
            } else {
                out += "\(ANSICode.dim)\(seg.text)\(ANSICode.reset)"
            }
            if !seg.trailingSeparator.isEmpty {
                out += "\(ANSICode.dim)\(seg.trailingSeparator)\(ANSICode.reset)"
            }
        }
        return out
    }

    private func renderRail(_ z: PlaylistZones, into out: inout String, contentTop: Int, bodyBottom: Int) {
        let listY = contentTop
        let maxVisible = max(1, bodyBottom - listY + 1)
        let vis = visibleAlbumIndices()
        if vis.isEmpty {
            out += ANSICode.moveTo(row: listY, col: z.railX)
            let msg: String
            if nav.subView == .artists && !inUploadedDrill {
                // The drilled artist's albums (C3 item 4): Bridge's own
                // sentence replaces "Loading albums…"/"(no albums)". No
                // separate `r` here — drilling out and back in retries it.
                if let failure = artistAlbumsFailure {
                    msg = failure
                } else {
                    msg = artistAlbumsLoaded ? (filter.isEmpty ? "(no albums)" : "(no matches)") : "Loading albums\u{2026}"
                }
            } else if albumsSource == .bridge {
                // C2 item 6: Bridge's own failure/warming, never the shared
                // `readFailed` — a Music.app read that failed says nothing
                // about a list Music.app was never asked for.
                let st = libraryStatus(hasData: !albums.isEmpty, lastReadFailed: bridgeAlbumsFailure != nil,
                                       retriesExhausted: true)
                if let failure = unreadableMessage(st, bridgeFailure: bridgeAlbumsFailure) { msg = failure }
                else if bridgeAlbumsWarming { msg = "Preparing your library\u{2026}" }
                else { msg = albumsLoaded ? (filter.isEmpty ? "(no albums)" : "(no matches)") : "Loading albums\u{2026}" }
            } else {
                let st = libraryStatus(hasData: !albums.isEmpty, lastReadFailed: readFailed,
                                       retriesExhausted: retriesExhausted)
                if let failure = unreadableMessage(st) { msg = failure }
                else { msg = albumsLoaded ? (filter.isEmpty ? "(no albums)" : "(no matches)") : "Loading albums\u{2026}" }
            }
            out += "\(ANSICode.dim)\(msg)\(ANSICode.reset)"
            return
        }
        // Which rail row is highlighted. renderRail runs at three levels: the
        // Albums root (.albumList), an artist's albums (.artistAlbums), and the
        // drilled-in .tracks. At the two LIST levels the highlight follows the
        // cursor; only at .tracks does it instead mark the album whose tracks are
        // showing. Gating on isAlbumList alone pinned the .artistAlbums highlight
        // to row 0 while the right-pane preview tracked the cursor — the bug where
        // the left selection "only appeared on Enter".
        let cursorDriven = !isTracksLevel
        let cursorPos: Int
        if cursorDriven {
            cursorPos = min(max(0, nav.cursor), vis.count - 1)
        } else {
            cursorPos = drilledAlbumPos(in: vis) ?? 0
        }
        if cursorPos < railScroll { railScroll = cursorPos }
        if cursorPos >= railScroll + maxVisible { railScroll = cursorPos - maxVisible + 1 }
        let end = min(vis.count, railScroll + maxVisible)
        let nameWidth = max(1, z.railWidth - 2)
        // Marks show only on a list from the source they were made on.
        let marked = marks.snapshot
        let showMarks = marked.source != nil && marked.source == currentAlbumSource
        if end > railScroll {
            let maxCol = lastRenderedFrame?.width ?? (z.railX + z.railWidth - 1)
            let colEnd = min(maxCol, z.railX + z.railWidth - 1)
            let rowEnd = min(bodyBottom, listY + (end - railScroll) - 1)
            if listY <= rowEnd && z.railX <= colEnd {
                lastRailHit = ListHitRegion(rowStart: listY, rowEnd: rowEnd,
                                            colStart: z.railX, colEnd: colEnd,
                                            scrollOffset: railScroll, itemCount: vis.count)
            }
        }
        for p in railScroll..<end {
            let i = vis[p]
            let row = listY + (p - railScroll)
            out += ANSICode.moveTo(row: row, col: z.railX)
            let a = currentAlbums[i]
            let label = markedRowLabel("\(a.name) \u{2014} \(a.artist)",
                                       marked: showMarks && marked.items.contains(markedAlbum(a, source: currentAlbumSource)))
            let nm = railName(label, nameWidth: nameWidth)
            let padName = nm + String(repeating: " ", count: max(0, nameWidth - nm.count))
            if p == cursorPos {
                if cursorDriven {
                    out += "\u{258C} \(ANSICode.inverse)\(padName)\(ANSICode.reset)"
                } else {
                    out += "\(ANSICode.dim)\u{258C}\(ANSICode.reset) \(ANSICode.brightWhite)\(padName)\(ANSICode.reset)"
                }
            } else {
                out += "  \(ANSICode.dim)\(padName)\(ANSICode.reset)"
            }
        }
    }

    private func drilledAlbumPos(in vis: [Int]) -> Int? {
        guard case .tracks(let albumID, _, _) = nav.current else { return nil }
        let src = currentAlbums
        return vis.firstIndex { src[$0].id == albumID }
    }

    /// Songs sub-view: a flat, filterable "<title> — <artist>" list in the rail
    /// zone only (no hero/preview). Cursor + scroll mirror renderRail's album path.
    private func renderSongList(_ z: PlaylistZones, into out: inout String, contentTop: Int, bodyBottom: Int) {
        let listY = contentTop
        let maxVisible = max(1, bodyBottom - listY + 1)
        let vis = visibleSongIndices()
        if vis.isEmpty {
            out += ANSICode.moveTo(row: listY, col: z.railX)
            // The Songs list reports its OWN backend. In Bridge mode that is
            // Bridge's failure state, never the shared AppleScript one: a
            // Music.app read that failed says nothing about a list Music.app
            // was never asked for. Bridge has no automatic retry chain, so a
            // failure is immediately "stopped, waiting for a person".
            let st = songsFromBridge
                ? libraryStatus(hasData: !songs.isEmpty, lastReadFailed: bridgeFailure != nil,
                                retriesExhausted: true)
                : libraryStatus(hasData: !songs.isEmpty, lastReadFailed: readFailed,
                                retriesExhausted: retriesExhausted)
            let msg: String
            if let failure = unreadableMessage(st, bridgeFailure: songsFromBridge ? bridgeFailure : nil) { msg = failure }
            // Not ready YET. Ahead of "Loading songs…" because it says something
            // truer — the wait is Bridge's, not the read's — and ahead of any
            // empty text, because an empty list here would be a lie.
            else if bridgeWarming { msg = "Preparing your library\u{2026}" }
            else { msg = songsLoaded ? (filter.isEmpty ? "(no songs)" : "(no matches)") : "Loading songs\u{2026}" }
            out += "\(ANSICode.dim)\(msg)\(ANSICode.reset)"
            return
        }
        let cursorPos = min(max(0, nav.cursor), vis.count - 1)
        if cursorPos < railScroll { railScroll = cursorPos }
        if cursorPos >= railScroll + maxVisible { railScroll = cursorPos - maxVisible + 1 }
        let end = min(vis.count, railScroll + maxVisible)
        let nameWidth = max(1, z.railWidth - 2)
        if end > railScroll {
            let maxCol = lastRenderedFrame?.width ?? (z.railX + z.railWidth - 1)
            let colEnd = min(maxCol, z.railX + z.railWidth - 1)
            let rowEnd = min(bodyBottom, listY + (end - railScroll) - 1)
            if listY <= rowEnd && z.railX <= colEnd {
                lastRailHit = ListHitRegion(rowStart: listY, rowEnd: rowEnd,
                                            colStart: z.railX, colEnd: colEnd,
                                            scrollOffset: railScroll, itemCount: vis.count)
            }
        }
        for p in railScroll..<end {
            let i = vis[p]
            let row = listY + (p - railScroll)
            out += ANSICode.moveTo(row: row, col: z.railX)
            let s = songs[i]
            let label = "\(s.title) \u{2014} \(s.artist)"
            let nm = railName(label, nameWidth: nameWidth)
            let padName = nm + String(repeating: " ", count: max(0, nameWidth - nm.count))
            if p == cursorPos {
                out += "\u{258C} \(ANSICode.inverse)\(padName)\(ANSICode.reset)"
            } else {
                out += "  \(ANSICode.dim)\(padName)\(ANSICode.reset)"
            }
        }
    }

    /// Artists sub-view root: a flat, filterable artist-name list in the rail zone
    /// only (no hero/preview). Cursor + scroll mirror renderSongList.
    private func renderArtistList(_ z: PlaylistZones, into out: inout String, contentTop: Int, bodyBottom: Int) {
        let listY = contentTop
        let maxVisible = max(1, bodyBottom - listY + 1)
        let vis = visibleArtistRows()
        if vis.isEmpty {
            out += ANSICode.moveTo(row: listY, col: z.railX)
            // With the album-artists toggle on, an empty list can mean "albums still
            // loading" (the set isn't populated yet) vs "loaded, none owned" — name
            // those honestly instead of a blanket "(no artists)".
            let msg: String
            if artistsSource == .bridge {
                // C2 item 6: Bridge's own failure/warming, never `readFailed`.
                let st = libraryStatus(hasData: !artists.isEmpty, lastReadFailed: bridgeArtistsFailure != nil,
                                       retriesExhausted: true)
                if let failure = unreadableMessage(st, bridgeFailure: bridgeArtistsFailure) { msg = failure }
                else if bridgeArtistsWarming { msg = "Preparing your library\u{2026}" }
                else if !artistsLoaded { msg = "Loading artists\u{2026}" }
                else if artistFilter != .all && albumsSource == .bridge && !albumsLoaded { msg = "Loading albums\u{2026}" }
                else if !filter.isEmpty { msg = "(no matches)" }
                else {
                    switch artistFilter {
                    case .all: msg = "(no artists)"
                    case .epOr12: msg = "(no 12\" / EP artists)"
                    case .albums: msg = "(no album artists)"
                    }
                }
            } else {
                let st = libraryStatus(hasData: !artists.isEmpty, lastReadFailed: readFailed,
                                       retriesExhausted: retriesExhausted)
                if let failure = unreadableMessage(st) { msg = failure }
                else if !artistsLoaded { msg = "Loading artists\u{2026}" }
                else if artistFilter != .all && !albumsLoaded { msg = "Loading albums\u{2026}" }
                else if !filter.isEmpty { msg = "(no matches)" }
                else {
                    switch artistFilter {
                    case .all: msg = "(no artists)"
                    case .epOr12: msg = "(no 12\" / EP artists)"
                    case .albums: msg = "(no album artists)"
                    }
                }
            }
            out += "\(ANSICode.dim)\(msg)\(ANSICode.reset)"
            return
        }
        let cursorPos = min(max(0, nav.cursor), vis.count - 1)
        if cursorPos < railScroll { railScroll = cursorPos }
        if cursorPos >= railScroll + maxVisible { railScroll = cursorPos - maxVisible + 1 }
        let end = min(vis.count, railScroll + maxVisible)
        let nameWidth = max(1, z.railWidth - 2)
        if end > railScroll {
            let maxCol = lastRenderedFrame?.width ?? (z.railX + z.railWidth - 1)
            let colEnd = min(maxCol, z.railX + z.railWidth - 1)
            let rowEnd = min(bodyBottom, listY + (end - railScroll) - 1)
            if listY <= rowEnd && z.railX <= colEnd {
                lastRailHit = ListHitRegion(rowStart: listY, rowEnd: rowEnd,
                                            colStart: z.railX, colEnd: colEnd,
                                            scrollOffset: railScroll, itemCount: vis.count)
            }
        }
        for p in railScroll..<end {
            let row = listY + (p - railScroll)
            out += ANSICode.moveTo(row: row, col: z.railX)
            let label: String
            switch vis[p] {
            case .artist(let i): label = artists[i].name
            case .uploadedHeader(let n):
                // Open while filtering, which shows its matches under it.
                let open = uploadedExpanded || !filter.isEmpty
                label = "\(open ? "\u{2304}" : "\u{203A}") Uploaded (\(n))"
            case .uploadedAlbum(let i): label = "  \(albums[i].name) \u{2014} \(albums[i].artist)"
            }
            let nm = railName(label, nameWidth: nameWidth)
            let padName = nm + String(repeating: " ", count: max(0, nameWidth - nm.count))
            if p == cursorPos {
                out += "\u{258C} \(ANSICode.inverse)\(padName)\(ANSICode.reset)"
            } else {
                out += "  \(ANSICode.dim)\(padName)\(ANSICode.reset)"
            }
        }
    }

    /// The store cover the hero draws for `a`: the Music.app ladder's, else
    /// SpanDAC's installed one. One definition for the render and the tick.
    private func heroCover(for a: LibraryAlbum) -> LibraryCover? {
        (coverCache[a.id] ?? nil) ?? coverTarget(for: a).flatMap { libraryCovers?.cover(for: $0) }
    }

    /// The store cover the CURRENT view shows, or nil: only the album views
    /// (Albums, an artist's albums, the tracks drilled from either) draw a hero;
    /// Songs and the root Artists list do not, and an empty or filtered-out
    /// rail has no focused album.
    private func wantedHeroCover() -> LibraryCover? {
        switch nav.subView {
        case .songs: return nil
        case .artists: if case .artistList = nav.current { return nil }
        case .albums: break
        }
        return focusedAlbum().flatMap(heroCover(for:))
    }

    private func renderHero(_ z: PlaylistZones, into out: inout String, contentTop: Int, bodyBottom: Int,
                            cellW: Double, cellH: Double) {
        guard let a = focusedAlbum() else { return }
        var y = contentTop
        out += ANSICode.moveTo(row: y, col: z.heroX)
        out += "\(ANSICode.bold)\(ANSICode.brightWhite)\(truncText(a.name, to: z.heroWidth))\(ANSICode.reset)"
        y += 1
        out += ANSICode.moveTo(row: y, col: z.heroX)
        out += "\(ANSICode.dim)\(truncText(a.artist, to: z.heroWidth))\(ANSICode.reset)"
        y += 2

        // Fill the hero pane, square: the full hero width and every row left
        // after the art (4 reserved below — blank, track count, blank, hint).
        // kittySquareRect derives the actual square placement from whichever
        // of gw/gh binds tighter, so this is no longer capped to the Now
        // tab's old 44x22.
        let gw = z.heroWidth
        let gh = max(0, bodyBottom - y - 4)
        artwork.dropDemand()   // the ask below, if this view has a store cover, re-sets it
        var artBlock: ArtBlock? = nil
        if let hit = heroCover(for: a) {
            artBlock = artwork.block(key: hit.key,
                                     url: hit.url,
                                     // Degenerate geometry (very short/narrow terminal) skips the
                                     // kitty path: PNG conversion doesn't depend on gw/gh, so
                                     // without this it would still return .kitty and place a
                                     // zero-row image — route through .lines([]) instead, which
                                     // already no-ops cleanly at gh<=0.
                                     width: gw, height: gh, kitty: kittyEnabled && gw > 0 && gh > 0) { [weak self] in
                guard let self else { return }
                self.inboxLock.lock(); self.artDirty = true; self.inboxLock.unlock()
            }
        }
        // Square-equivalent rect every branch below must agree on — see
        // ArtworkStore.renderArtHero's identical computation (this hero is a
        // separate copy of that ladder, not a call to the shared function).
        let (pc, pr) = kittySquareRect(maxCols: gw, maxRows: gh, cellW: cellW, cellH: cellH)
        switch artBlock {
        case .lines(let art):
            if let last = lastPlaced { out += kittyDeleteEscape(id: last.id); lastPlaced = nil }
            // Pad/cap to exactly `pr` rows (the square-equivalent height
            // kitty/the placeholder use), not the full reserved `gh` box —
            // see ArtworkStore.renderArtHero's `.lines` case for why this
            // crops real chafa content on non-kitty terminals rather than
            // just trimming blank padding, and why that trade is worth it.
            let blank = String(repeating: " ", count: gw)
            let rows = art.prefix(pr) + Array(repeating: blank, count: max(0, pr - art.count))
            for line in rows {
                out += ANSICode.moveTo(row: y, col: z.heroX) + line + ANSICode.reset
                y += 1
            }
        case .kitty(let id, let transmit):
            // Covers are square. Kitty placement STRETCHES to the rect (chafa
            // letterboxes), so clamp to square-equivalent IN PIXELS for the
            // measured cell size, or a narrow hero stretches art tall.
            let current = (id: id, row: y, col: z.heroX, cols: pc, rows: pr)
            if let last = lastPlaced, last == current {
                // Unchanged: the placement from a prior frame is still on
                // screen — emit nothing (spaces would flicker under the image).
            } else {
                if let last = lastPlaced { out += kittyDeleteEscape(id: last.id) }
                // Erase the full reserved box (gh) — safe even though only
                // `pr` rows are actually placed; erasing less than gh would
                // risk a stale row if a resize shrinks pr between frames.
                let blank = String(repeating: " ", count: gw)
                for i in 0..<gh {
                    out += ANSICode.moveTo(row: y + i, col: z.heroX) + blank
                }
                out += transmit ?? ""
                out += ANSICode.moveTo(row: y, col: z.heroX) + kittyPlaceEscape(id: id, cols: pc, rows: pr)
                lastPlaced = current
            }
            // Advance by what was actually drawn (pr), not the reserved box
            // (gh) — advancing by gh left a dead gap once gh (the hero's
            // now-unclamped height) grew past pr.
            y += pr
        case .none:
            if let last = lastPlaced { out += kittyDeleteEscape(id: last.id); lastPlaced = nil }
            // Same square rect a real kitty cover would occupy — see the
            // `.kitty` case above. y now advances by `pr`, same as `.kitty`
            // and `.lines`, so the track-count/hint lines below don't shift
            // depending on which art path rendered.
            let gradient = gradientBlock(name: a.name + a.artist, width: pc, height: pr)
            for (i, line) in gradient.enumerated() {
                out += ANSICode.moveTo(row: y + i, col: z.heroX) + line
            }
            y += pr
        }
        y += 1

        // Track count once the album's tracks are cached (line reserved either way
        // so the hint below doesn't jump when the count lands).
        out += ANSICode.moveTo(row: y, col: z.heroX)
        if let cached = trackCache[a.id] {
            out += "\(ANSICode.dim)\(cached.count) tracks\(ANSICode.reset)"
        }
        y += 2

        out += ANSICode.moveTo(row: y, col: z.heroX)
        out += "\(ANSICode.lime)[Enter]\(ANSICode.reset) Open   \(ANSICode.lime)[P]\(ANSICode.reset) Play   \(ANSICode.lime)[S]\(ANSICode.reset) Shuffle   \(ANSICode.lime)[/]\(ANSICode.reset) Filter"
    }

    private func renderRightPane(_ z: PlaylistZones, into out: inout String, contentTop: Int, bodyBottom: Int) {
        guard z.mode == .three, let rx = z.rightX, let a = focusedAlbum() else { return }
        var y = contentTop
        let cached = trackCache[a.id]
        out += ANSICode.moveTo(row: y, col: rx)
        out += "\(ANSICode.cyan)Tracks\(ANSICode.reset)" + (cached.map { " \(ANSICode.dim)\($0.count)\(ANSICode.reset)" } ?? "")
        y += 1
        out += ANSICode.moveTo(row: y, col: rx) + "\(ANSICode.dim)\(String(repeating: "\u{2500}", count: min(z.rightWidth, 18)))\(ANSICode.reset)"
        y += 1
        guard let lines = cached else {
            // C3 item 2: a Bridge failure shows its own sentence exactly where
            // "Loading…" would otherwise sit — `trackCache` is left unset on
            // a Bridge failure, so this is the one place that tells the two
            // apart.
            let text = bridgeTrackFailures[a.id] ?? "Loading\u{2026}"
            out += ANSICode.moveTo(row: y, col: rx) + "\(ANSICode.dim)\(text)\(ANSICode.reset)"
            return
        }
        if lines.isEmpty {
            out += ANSICode.moveTo(row: y, col: rx) + "\(ANSICode.dim)(empty)\(ANSICode.reset)"
            return
        }
        // Cursor highlight only at the tracks level; the album-level preview is a
        // plain dim list (no cursor), matching PlaylistsScene's preview pane.
        let atTracks = isTracksLevel
        let maxVis = max(1, bodyBottom - y + 1)
        let cur = atTracks ? min(max(0, nav.cursor), lines.count - 1) : -1
        if atTracks {
            if cur < trackScroll { trackScroll = cur }
            if cur >= trackScroll + maxVis { trackScroll = cur - maxVis + 1 }
        } else {
            trackScroll = 0
        }
        let end = min(lines.count, trackScroll + maxVis)
        if atTracks && end > trackScroll {
            let maxCol = lastRenderedFrame?.width ?? (rx + z.rightWidth - 1)
            let colEnd = min(maxCol, rx + z.rightWidth - 1)
            let rowEnd = min(bodyBottom, y + (end - trackScroll) - 1)
            if y <= rowEnd && rx <= colEnd {
                lastTracksHit = ListHitRegion(rowStart: y, rowEnd: rowEnd,
                                              colStart: rx, colEnd: colEnd,
                                              scrollOffset: trackScroll, itemCount: lines.count)
            }
        }
        for i in trackScroll..<end {
            out += ANSICode.moveTo(row: y, col: rx)
            let idx = String(format: "%02d", i + 1)
            let text = truncText(lines[i], to: max(2, z.rightWidth - 4))
            if i == cur {
                out += "\(ANSICode.inverse)\(idx)  \(text)\(ANSICode.reset)"
            } else {
                out += "\(ANSICode.dim)\(idx)\(ANSICode.reset)  \(text)"
            }
            y += 1
        }
    }
}
