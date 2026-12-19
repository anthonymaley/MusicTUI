// tools/music/Sources/TUI/Shell/PlaylistsScene.swift
import Foundation

/// C2 (Revision 3, D1). Anthony's decision, 22:32, final: the Playlists
/// header counts the rows a person can actually SEE. `shown` is the wire's
/// rows less MusicTUI's own temp containers (already filtered out of
/// `bridgePlaylistRows` at drain time — `isTempPlaylistName`), never Bridge's own
/// wire `total`, which still includes them (58 today against a wire 59).
/// `wireTotal` is accepted, not read: a call site states both numbers even
/// though only one drives the label, the same "deliberately not read"
/// discipline `SourceAppControl.libraryPage`'s `clamped` comment follows. A
/// test pins this directly.
func bridgePlaylistHeaderCount(shown: Int, wireTotal: Int?) -> Int {
    shown
}

/// C3, D11 (Revision 3). One pure function for every successful Bridge
/// playlist play's footer sentence, so no call site hand-assembles the
/// plurals or picks the wrong form. `queued` is the number of song ids sent;
/// `skippedVideos` is the whole playlist's video count; `startAt` is the
/// 1-based row the play started from.
///
/// `shuffle` never changes which form is picked — `p`, `s` and Enter on the
/// first row all pass `startAt == 1`, which is the actual discriminator — but
/// it stays a parameter because the caller has it in hand and the score's own
/// signature names it.
/// `queued` is the number of ids SENT (`bridgeQueueIDs`'s count); the
/// displayed "N tracks"/"N of N+V" figure is `queued - skippedUnavailable`
/// (Addendum U), because that many of what was sent never actually played.
/// `skippedNotInLibrary` (default 0) is the playlist's songs SpanDAC left out
/// because they are not in the library; it is not part of `queued`, which is
/// what was sent, and it leads the line (`bridgeNotInLibraryPrefix`).
/// `skippedByOutput` (default 0) is how many of the `queued` ids the OUTPUT left
/// out because its own library does not hold them: they were sent, so they stay
/// in the "of M" total, but they did not play. It is also counted inside
/// `skippedNotInLibrary` (which only feeds the leading sentence).
/// `skippedRepeated` (default 0) is how many of the `queued` ids the OUTPUT dropped
/// as repeats of an earlier id or an exactly equal title (`skip_repeated`,
/// 2026-11-12): sent, so in the "of M" total, but not played. It is counted as
/// entries ("2 repeats") in the one protected lead with the not-in-library count
/// (`bridgeSkipLead`), before the play line, so the footer's cut never takes it.
/// `skippedUnavailable` composes as U-R6's own trailing sentence — added
/// after whatever the video-skip form already produced, never replacing it.
func bridgePlaylistPlayMessage(name: String, queued: Int, skippedVideos: Int, skippedUnavailable: Int,
                               skippedNotInLibrary: Int = 0, skippedByOutput: Int = 0, skippedRepeated: Int = 0,
                               startAt: Int, shuffle: Bool) -> String {
    _ = shuffle
    // The numerator is what actually played; the "of M" denominator (only in
    // the whole-playlist video-skip form) is the ORIGINAL whole-playlist
    // member count — `queued` (songs) + `skippedVideos`, NEVER reduced by
    // `skippedUnavailable` too. Codex's review (f2ac2693) caught this: 40
    // songs + 2 videos + 1 unavailable must read "Playing 39 of 42 …", not
    // "39 of 41" — subtracting the unavailable count from BOTH numbers would
    // silently shrink the whole-playlist total it's supposed to be against.
    let n = queued - skippedUnavailable - skippedByOutput - skippedRepeated
    let v = skippedVideos
    let base: String
    if v == 0 {
        // Byte-identical to Part A's shipped album sentence: never singular.
        base = "Playing '\(name)' on \(companionShortName) \u{2014} \(n) tracks."
    } else if startAt <= 1 {
        base = "Playing \(n) of \(queued + v) from '\(name)' on \(companionShortName): \(v) video\(v == 1 ? "" : "s") skipped."
    } else {
        base = "Playing '\(name)' on \(companionShortName) from track \(startAt) \u{2014} \(n) track\(n == 1 ? "" : "s"); "
             + "\(v) video\(v == 1 ? "" : "s") in this playlist skipped."
    }
    // The songs SpanDAC left out because they are not in the library lead the
    // line, short (2026-11-07): the footer is cut at its width, and the playlist
    // name in the base is unbounded.
    // The repeat count joins that lead (`bridgeSkipLead`).
    var message = bridgeSkipLead(notInLibrary: skippedNotInLibrary, repeated: skippedRepeated) + base
    if skippedUnavailable > 0 { message += " " + bridgeUnavailableSongsNotice(skippedUnavailable) }
    return message
}

/// The footer for a playlist play whose queue SpanDAC accepted and whose status read
/// then failed (Codex, 2026-11-11): the play started and is unconfirmed. The warning
/// keeps its own first words (a narrow footer cuts the line at its width), then what
/// the queue reply said was left out, in the trailing form, then the videos and
/// unavailable songs. Known limit (ruling 2026-11-07 10:45): at narrow widths the
/// warning fills the footer and the counts are cut. Every other SpanDAC collection play
/// (an album, an artist, a song, a marked set, a DJ genre) words its unconfirmed play
/// with this too; `lastNotice` is the marked set's repeated-songs sentence.
func bridgePlaylistPlayUnconfirmedMessage(name: String, skippedVideos: Int, skippedUnavailable: Int,
                                          skippedNotInLibrary: Int, skippedRepeated: Int,
                                          lastNotice: String? = nil) -> String {
    let notices = [skippedVideos > 0 ? bridgeSkippedVideosNotice(skippedVideos) : nil,
                   skippedUnavailable > 0 ? bridgeUnavailableSongsNotice(skippedUnavailable) : nil,
                   lastNotice]
        .compactMap { $0 }
    return unconfirmedPlayLine(warning: spanDACPlayNotConfirmedWarning(name),
                               trailer: bridgeSkipTrailer(notInLibrary: skippedNotInLibrary, repeated: skippedRepeated),
                               notice: notices.isEmpty ? nil : notices.joined(separator: " "))
}

final class PlaylistsScene: Scene {
    let id: SceneID = .playlists
    let tabTitle = "Playlists"
    var capturesAllInput: Bool { filtering }
    var footerHint: String {
        if filtering { return "type to filter  Enter Apply  Esc Clear" }
        if focus == .tracks { return "\u{2191}\u{2193} Track  Enter Play  \u{2190} Back" }
        // `r` re-reads a healthy SpanDAC rail. It is a "Refresh" when SpanDAC
        // advertises `library.refresh` (read once per rail, after it loads, and
        // again on every `r`), and otherwise a "Reload": the list is read again
        // but SpanDAC is not asked to rebuild it. The Music.app rail has no such
        // key, and a failed one says "press r to retry" on the rail itself.
        let refresh = railSource == .bridge && bridgeFailure == nil
            ? (libraryRefreshAdvertisedForFooter ? "  r Refresh" : "  r Reload") : ""
        return "\u{2191}\u{2193} Move  Enter Open  m Mark  p Play  s Shuffle  / Filter" + refresh
    }

    /// The rail's last two rows, when there's room for them (D8). Dim, never
    /// selectable, and names no playlist — nothing honest can supply a count
    /// or a name list in Bridge mode (no AppleScript read, and
    /// `playlist-meta.json` is Music.app's own stale, name-keyed data).
    static let bridgeMissingNote = "Some of your playlists aren't in \(companionShortName)'s library."
    /// The MusicTUI rail's failed names read, on the rail itself.
    static let musicAppReadFailedText = "Couldn't read your playlists - press r to retry"

    // C3: D4's page size (the wire's own maximum) for a drill-in or a fresh
    // play read, and the preview's own much smaller read (decoration, not
    // what plays — D2). Named once so no call site copies the numbers
    // (rule 14).
    static let bridgeTracksPageLimit = 500
    static let bridgePreviewLimit = 50

    private let backend: AppleScriptBackend
    private let routing: RoutingCoordinator
    /// The Music.app rail's names. Empty in Bridge mode, and empty until the
    /// off-thread names read lands (the tab's first load, or a provenance
    /// switch's reload, D7 item 5/C2 item 2). A `var` since C2. A test may
    /// still construct with names, which seeds the rail synchronously.
    private var playlists: [String]
    /// Each Music.app rail row's playlist persistent ID, parallel to
    /// `playlists` (`parseRailPlaylistNames`): what `m` records. A row past
    /// its end, or nil, has no ID read and cannot be marked.
    private var playlistIDs: [String?]
    private var subscriptionNames: Set<String>
    private var sources: PlaylistDataSources
    private let appQueue: AppQueueStore
    private let status: StatusStore
    private let actions: ActionRunner
    private let metaCache: PlaylistMetaCache

    // C2: the provider seam and its two supporting factories, plus the two
    // injected side effects (rule 15/D10) so tests never depend on the real
    // clock or the real terminal.
    /// Non-nil while SpanDAC is MusicTUI's data source (the shell's
    /// `spanDACDataProvider`): the rail is SpanDAC on this Mac's library,
    /// whichever output is selected.
    private let makeProvider: () -> MusicDataProvider?
    /// How a SpanDAC playlist plays on the MusicTUI output (C-HANDOFF). The
    /// shell passes the refusing stub until owned songs play by persistent ID.
    private let handoff: MusicTUIHandoff
    /// `routing.dataEpoch` as of the last provenance check.
    private var provenanceDataEpoch: Int
    private let loadMusicAppPlaylists: () -> MusicAppPlaylistNamesRead
    private let makeSources: ([String]) -> PlaylistDataSources
    private let warmUpSleep: (TimeInterval) -> Void
    /// The clock the Bridge preview's rest debounce reads (a seam, so a test
    /// moves time by hand rather than sleeping).
    private let now: () -> Date
    private let screenWidth: () -> Int

    // D7: which library the rail actually came from, and the epoch every
    // background post (the Bridge walk, and the Music.app async reload) is
    // checked against. `nil` means "hasn't picked a branch yet this tick" —
    // the only state `applyProvenance()` never resets, because there is
    // nothing yet to be wrong about.
    private var railSource: ListSource? = nil
    private var railEpoch = 0
    var railSourceForTest: ListSource? { railSource }
    var playlistsFeedForTest: BridgeListFeed<MusicRow> { playlistsFeed }
    var playlistsRereadForTest: LibraryCoverFetcher.ListReread { playlistsReread }
    /// The current rail's names, in rail order — Bridge's (filtered) or
    /// Music.app's, whichever `railSource` says is live.
    var railNamesForTest: [String] {
        railSource == .bridge
            ? bridgeVisibleIndices().map { bridgePlaylistRows[$0].title }
            : visibleIndices().map { playlists[$0] }
    }

    private var focus: BrowserFocus = .playlists
    /// Every assignment goes through this observer, so no path that moves the
    /// rail cursor (movement, Home/End, a filter clamp, a reclamp, the playing
    /// snap, a reset) can leave a queued Bridge preview eligible for the row it
    /// left: the token is revoked on the spot, not at the next tick.
    private var plCursor = 0 {
        didSet { if plCursor != oldValue { invalidateBridgePreview() } }
    }
    private var plScroll = 0
    private var snapToPlayingPending = false

    /// Rail cursor, an index into the whole playlist list, for tests.
    var railCursorForTest: Int { plCursor }
    /// The playlist whose tracks pane is open (nil when none), for tests.
    var drilledPlaylistIDForTest: String? { bridgeTracksPlaylistID }
    /// The open tracks pane's titles, for tests.
    var drilledTrackTitlesForTest: [String] { bridgeTracksRows.map(\.title) }
    private var trCursor = 0
    private var trScroll = 0
    /// The tracks pane's cursor / scroll / read identity / total, for tests.
    var trackCursorForTest: Int { trCursor }
    var trackScrollForTest: Int { trScroll }
    var drilledListRevForTest: String? { bridgeTracksListRev }
    var drilledTotalForTest: Int? { bridgeTracksTotal }
    var drilledFeedForTest: BridgeListFeed<MusicRow>? { bridgeTracksFeed }
    /// The preview pane's cached song titles for a playlist, for tests.
    func previewTitlesForTest(_ pid: String) -> [String]? { bridgePreview[pid]?.map(\.title) }
    /// The track count the preview (or a drill-in, or a play) last recorded, for tests.
    func previewTotalForTest(_ pid: String) -> Int? { trackCounts[pid] }
    /// Fired when a preview re-ask worker returns, whichever way it ended, so a
    /// test waits for the end of the work rather than a duration. Set before the
    /// preview is kicked; nil in production.
    var previewReaskFinishedForTest: (() -> Void)?
    private var meta: [PlaylistMeta]
    private var loaded: Set<Int> = []
    private var fullCache: [Int: PlaylistPreview] = [:]
    private var previewLines: [Int: [String]] = [:]
    private var filterText = ""
    private var filtering = false

    // Off-thread metadata refresh: a background thread fetches via `onMeta` and posts
    // results to `inbox`; tick() drains them on the main thread, so `meta` stays
    // main-thread-only and the slow AppleScript never blocks a render frame.
    //
    // Rule 10: every post carries the epoch its refresh started under
    // (captured at kick time, before the thread detaches — never read live
    // from a background thread, which is how `LibraryScene`'s equivalent
    // guards avoid a data race on the mutable epoch itself). `tick`'s drain
    // is what compares it against the CURRENT `railEpoch`, on the main
    // thread, and drops a mismatch — an abandoned run's post landing on a
    // same-indexed but unrelated later list.
    private let inboxLock = NSLock()
    private var inbox: [Int: (epoch: Int, meta: (Int, Int, Bool, String))] = [:]
    /// The MusicTUI (AppleScript) names read's landing spot — `nil` until
    /// `loadMusicAppPlaylists()` returns on its detached thread. Guarded by
    /// `inboxLock` alongside `inbox`; carries the epoch its load started
    /// under (rule 10). This is the tab's FIRST load as well as a post-switch
    /// reload: the Shell no longer reads names before building the scene.
    private var musicAppNamesPending: (epoch: Int, read: MusicAppPlaylistNamesRead)? = nil
    /// Set once a read has landed successfully, so `render()` can tell "still
    /// loading" apart from "loaded, and genuinely empty" — the latter needs its
    /// own message rather than falling into `renderRail`'s `meta[plCursor]`
    /// (which would be a crash on an empty list).
    private var musicAppReloadDone = false
    /// The last current read failed. Never shown as an empty library; `r`
    /// clears it and reads again. Main-thread only.
    private var musicAppReadFailed = false
    /// One names read at a time (tick-thread only). Set when a read is kicked,
    /// cleared when its result is drained — kept or dropped. A rail that wants
    /// names while one is in flight waits for it instead of starting another;
    /// if that one lands under an old epoch it is dropped and the next tick
    /// starts a fresh one. NOT cleared by `resetRail`: the thread still posts.
    private var musicAppReadInFlight = false
    var musicAppNamesReadInFlightForTest: Bool { musicAppReadInFlight }

    // Preview fetches follow the same inbox pattern (an inline fetch in tick()
    // froze input for one osascript round-trip per uncached rail row). A serial
    // queue both keeps `onPreview`'s internal cache single-threaded and avoids
    // piling concurrent AppleScript load onto Music while scrolling.
    private let previewQueue = DispatchQueue(label: "music.playlists.preview")
    private let previewInboxLock = NSLock()
    // Rule 10: epoch-carrying, same reasoning as `inbox` above — captured at
    // kick time, compared on the main thread in `tick`.
    private var previewInbox: [Int: (epoch: Int, lines: [String])] = [:]
    private var previewInFlight: Set<Int> = []   // tick()-thread only

    // Full track lists land the same way (Enter kicks the fetch, tick drains).
    private var fullInbox: [Int: (epoch: Int, preview: PlaylistPreview)] = [:]   // guarded by previewInboxLock
    private var fullInFlight: Set<Int> = []               // tick()/handle()-thread only

    // Real hero covers. artMap lands once from a background REST walk (inbox
    // discipline: posted under inboxLock, drained in tick); ArtworkStore then
    // owns per-cover fetch/cache/render. No token → onArtworkMap is nil and
    // gradients stay. Bridge mode's `sources` is `.empty` (`onArtworkMap`
    // nil), so this never kicks off there either. Bridge's own covers come from
    // the shell's `libraryCovers` fetcher into the same cache directory.
    private let artwork: ArtworkStore
    private var artMap: [String: (id: String, url: String)] = [:]
    private var artMapInbox: (epoch: Int, map: [String: (id: String, url: String)])? = nil
    private var artMapStarted = false
    /// True once the REST playlist-artwork walk (`onArtworkMap`) has landed for
    /// the current epoch (or immediately when `onArtworkMap == nil` on a loaded
    /// Music.app rail). Local track-1 album-art fallback waits for this so real
    /// playlist covers render first without flashing track-1 album art.
    private var artMapLoaded = false
    /// Local Music.app embedded cover fallback state keyed by lowercased trimmed playlist name.
    /// Runs on its own dedicated serial queue (`localCoverQueue`), coalescing rapid navigation
    /// to only the latest selected playlist so decorative artwork never starves previews or tracks.
    private enum LocalCoverState {
        case found(id: String, url: String)
        case missing
        case retryAfter(Date, attempts: Int)
    }
    private static let localCoverMaxRetries = 2
    private static let localCoverRetryBackoff: TimeInterval = 5.0
    private let localCoverQueue = DispatchQueue(label: "music.playlists.localCover")
    private var localCoverState: [String: LocalCoverState] = [:]
    private var localCoverInFlight: Set<String> = []
    /// Pending latest-selection job carries its own epoch-bound `load` closure so a
    /// surviving worker after a provenance switch never invokes a previous epoch's
    /// closure or deleted temporary directory.
    private var localCoverPending: (epoch: Int, key: String, name: String, load: (String) -> PlaylistCoverResult)? = nil // guarded by inboxLock
    private var localCoverWorkerRunning = false                                     // guarded by inboxLock
    private var localCoverCurrentEpoch = 0                                          // guarded by inboxLock
    private var localCoverRESTKeys: Set<String> = []                                // guarded by inboxLock
    private var localCoverInbox: [(epoch: Int, key: String, result: PlaylistCoverResult)] = [] // guarded by inboxLock
    private var artDirty = false
    private let kittyEnabled: Bool
    // Placement-dedup (render-thread-only, per design doc Feature 2 §3): the
    // last kitty placement this scene emitted, so an unchanged frame emits
    // nothing (the placement persists on screen across text repaints) and a
    // changed one deletes the old placement before drawing the new one.
    private var lastPlaced: (id: UInt32, row: Int, col: Int, cols: Int, rows: Int)? = nil

    private let metaCol = 6

    // Last rendered mouse hit geometry (cleared on render start and resignedActive).
    private var lastRenderedFrame: ShellFrame? = nil
    private var lastRailHit: ListHitRegion? = nil
    private var lastTracksHit: ListHitRegion? = nil

    // C2: Bridge's own playlist list, one feed — the same walk-and-inbox
    // discipline Part A's Albums/Artists lists share (BridgeListFeed.swift)
    // rather than a hand-rolled copy. `lazy` so the closure is built once, on
    // first Bridge-mode use, and `reset()` (never a fresh instance) is how a
    // provenance switch clears it out.
    private lazy var playlistsFeed: BridgeListFeed<MusicRow> = {
        let sleep = warmUpSleep
        return BridgeListFeed<MusicRow>(
            fetch: { [weak self] cursor, limit in
                guard let self, let provider = self.makeProvider() else {
                    throw MusicProviderError.unavailable("\(companionName) is not the selected output")
                }
                return try provider.libraryPlaylists(cursor: cursor, limit: limit)
            },
            map: { $0 },
            sleep: sleep,
            reasksStale: true)
    }()
    /// Bridge's rows, already stripped of MusicTUI's own temp containers at
    /// drain time (D1) — this IS "the visible rows" the header counts and the
    /// rail shows. `__cfromB` is not a temp name and stays.
    private var bridgePlaylistRows: [MusicRow] = []
    private var bridgeDone = false
    private var bridgeTotal: Int? = nil
    private var bridgeFailure: String? = nil
    private var bridgeWarming = false

    // Whether SpanDAC lists `library.refresh`, as last read. Read off the main
    // thread (after the rail loads, and by every `r`), so it is lock-guarded and
    // carries the rail epoch it was read under; a reset forgets it.
    private let libraryRefreshLock = NSLock()
    private var libraryRefreshAdvertised: (epoch: Int, value: Bool)? = nil
    private var libraryRefreshProbeEpoch: Int? = nil
    private var libraryRefreshAdvertisedForFooter: Bool {
        libraryRefreshLock.lock(); defer { libraryRefreshLock.unlock() }
        guard let known = libraryRefreshAdvertised, known.epoch == railEpoch else { return false }
        return known.value
    }
    private func noteLibraryRefreshAdvertised(_ value: Bool, epoch: Int) {
        libraryRefreshLock.lock()
        libraryRefreshAdvertised = (epoch, value)
        libraryRefreshLock.unlock()
    }
    /// Reads the capability once per rail epoch, once the rail has loaded, so the
    /// footer can say what `r` will do before it is pressed.
    private func probeLibraryRefreshCapabilityIfNeeded() {
        guard railSource == .bridge, bridgeDone, libraryRefreshProbeEpoch != railEpoch else { return }
        libraryRefreshProbeEpoch = railEpoch
        let epoch = railEpoch
        let provider = makeProvider
        Thread.detachNewThread { [weak self] in
            guard let value = provider()?.supportsLibraryRefresh() else { return }
            self?.noteLibraryRefreshAdvertised(value, epoch: epoch)
        }
    }

    // C3: track counts and skipped-video counts, keyed by Bridge playlist id
    // — shared by the preview, the drill-in and a play, whichever populates
    // them first (D11). Never cleared except by a provenance reset: once
    // read, a count stays good until the library itself changes.
    private var trackCounts: [String: Int] = [:]
    private var skippedVideoCounts: [String: Int] = [:]

    // C3 item 1: the preview — one small read per focused playlist,
    // decoration only (D2), keyed by playlist id.
    private var bridgePreview: [String: [MusicRow]] = [:]
    private var bridgePreviewFailure: [String: String] = [:]
    private var bridgePreviewInFlight: Set<String> = []
    /// How long the cursor must rest on a playlist before its preview is read.
    /// SpanDAC serves library reads one at a time and a big playlist is
    /// seconds, so a read per row scrolled past builds a backlog a play then
    /// waits behind.
    static let bridgePreviewRest: TimeInterval = 0.25
    /// The row the cursor is on and when it arrived there (tick-thread only).
    private var bridgePreviewRest: (id: String, since: Date)? = nil
    /// What a queued preview read must still be true of when it reaches the
    /// front of `previewQueue`: the rail row, the scene's rail epoch, and a
    /// generation bumped by every action that leaves the preview context. It is
    /// published (nil when the pane is not live: rail focus lost, layout not
    /// three-zone, not a Bridge rail) from `tick`, and cleared synchronously by
    /// `invalidateBridgePreview()`. `currentBridgeRow()` is tick-thread state and
    /// must not be read from the queue.
    private struct BridgePreviewToken: Equatable {
        let id: String
        let epoch: Int
        let generation: Int
    }
    private var bridgePreviewToken: BridgePreviewToken? = nil
    private var bridgePreviewGeneration = 0
    private let bridgeWantedLock = NSLock()
    /// The actions that leave the preview context (drill-in, p/s/Enter plays,
    /// leaving the scene) call this on the spot, so a read already queued for
    /// the same row cannot be sent after them. The next `tick` publishes a fresh
    /// token if the pane is live again, so resting on the rail still previews.
    private func invalidateBridgePreview() {
        bridgeWantedLock.lock()
        bridgePreviewGeneration += 1
        bridgePreviewToken = nil
        bridgeWantedLock.unlock()
        // The re-ask is revoked on the spot too, not at the next tick: `tick`
        // drains the preview inbox BEFORE it syncs the re-ask, so a worker whose
        // probe was already in flight would otherwise still see its playlist as
        // current, send the re-walk and post it. Taken after `bridgeWantedLock`
        // is released (the two are never nested). The next tick publishes the
        // focus again if the pane is live, and a playlist that is stale and not
        // spent resumes; an obsolete worker still clears `previewReaskRunning`
        // when it returns.
        previewInboxLock.lock()
        previewReaskToken += 1
        previewReaskFocus = nil
        previewInboxLock.unlock()
    }
    /// `flagged`: SpanDAC said this page came from an old snapshot it is still
    /// refreshing. The rows are shown regardless; the flag is what makes the
    /// preview worth asking for again (`syncPreviewReask`). A walked play's
    /// landing is a complete, just-read list and carries none.
    private enum BridgePreviewOutcome {
        case success(rows: [MusicRow], total: Int, skippedVideos: Int, flagged: Bool = false)
        case failure(String)
    }
    /// Preview re-ask state, all under `previewInboxLock`. A stale-flagged
    /// preview is asked for again until SpanDAC answers unflagged, by ONE
    /// worker, for the playlist the person is resting on (the same condition as
    /// the preview token). `previewReaskToken` is bumped whenever that focus
    /// changes or a provenance switch lands, which ends a worker holding an
    /// older token at its next check; `previewReaskRunning` is the token of the
    /// live worker, and nothing else starts while it is non-nil, so a cursor
    /// scrolled across many stale playlists never leaves a poller behind each.
    /// `previewReaskSpent` holds playlists whose bound ran out or whose read
    /// failed while they stayed current: no restart for them until a provenance
    /// reset. A worker ended by a focus move, a tab leave or a switch is not
    /// spent, and resumes when the playlist is current again. `previewTickAt`
    /// is the heartbeat (`tick` runs only while this tab shows) and
    /// `previewReaskEpoch` mirrors `railEpoch` for the worker threads, which
    /// must not read the main-thread variable.
    private struct PreviewReaskFocus: Equatable { let id: String; let epoch: Int }
    private var previewReaskStale: Set<String> = []
    private var previewReaskSpent: Set<String> = []
    private var previewReaskToken = 0
    private var previewReaskRunning: Int? = nil
    private var previewReaskFocus: PreviewReaskFocus? = nil
    private var previewReaskEpoch = 0
    private var previewTickAt: Date = .distantPast
    private static let previewTabLiveWindow: TimeInterval = 3
    /// Rule 10: epoch-carrying, same discipline as every other inbox here.
    private var bridgePreviewInbox: [(id: String, epoch: Int, outcome: BridgePreviewOutcome)] = []
    /// How many walked-playlist results wait in the preview inbox, not yet drained by
    /// `tick`. For a test that must see whether a walk posted.
    var bridgePreviewPostsPending: Int {
        previewInboxLock.lock(); defer { previewInboxLock.unlock() }
        return bridgePreviewInbox.count
    }
    /// Previews dropped unsent because the cursor had left their row; drained
    /// in `tick` (under `previewInboxLock`) to clear their in-flight mark.
    private var bridgePreviewDropped: [(id: String, epoch: Int)] = []

    // C3 item 2: the drill-in's own tracks feed. REBUILT, not reset-and-reused,
    // on every drill-in — its `fetch` closure captures the drilled playlist's
    // id, and D2 requires every open to read live regardless of whether it is
    // the same playlist as last time.
    private var bridgeTracksFeed: BridgeListFeed<MusicRow>? = nil
    private var bridgeTracksRows: [MusicRow] = []
    /// The `list_rev` of the read `bridgeTracksRows` came from, when SpanDAC sent
    /// one (the walk's pages all agreed): a whole-playlist play sends it back.
    private var bridgeTracksListRev: String? = nil
    /// The songs SpanDAC left out of `bridgeTracksRows` because they are not in the
    /// library (2026-11-07), from the SAME read as the rows and `bridgeTracksListRev`
    /// and set and cleared with them. A preview or any other read of the same
    /// playlist never touches it, so a play of the displayed rows announces the
    /// count of the read that produced them.
    private var bridgeTracksSkippedNotInLibrary = 0
    private var bridgeTracksDone = false
    private var bridgeTracksTotal: Int? = nil
    private var bridgeTracksFailure: String? = nil
    private var bridgeTracksWarming = false
    private var bridgeTracksPlaylistID: String? = nil
    private var bridgeTracksPlaylistName: String? = nil

    /// SpanDAC's covers for the top-level Playlists hero (the shell's one fetcher).
    let libraryCovers: LibraryCoverFetcher?

    /// The rows marked with `m` to play together, shared with the Library
    /// tab (one store, built by the shell), so marks survive a tab switch.
    let marks: MarkedSetStore
    /// What a marked play reads (`MarkedSetReaders.live` over `backend`
    /// unless a test injects fakes).
    private let markedSetReaders: MarkedSetReaders
    /// The generation and library instance of the list page(s) whose rows are
    /// APPLIED to `bridgePlaylistRows`: they change only when those rows change,
    /// and either being nil means no cover may be asked for.
    private var bridgePlaylistsGeneration: Int? = nil
    private var bridgePlaylistsInstance: String? = nil
    /// What this list has already been read again for: a stale-generation refusal
    /// (once per list) or a SpanDAC restart (once per pair of instances).
    private var playlistsReread = LibraryCoverFetcher.ListReread()
    private var lastCoverLanded = 0

    init(backend: AppleScriptBackend,
         routing: RoutingCoordinator, playlists: [String], playlistIDs: [String?] = [],
         subscriptionNames: Set<String> = [],
         sources: PlaylistDataSources,
         appQueue: AppQueueStore, status: StatusStore, actions: ActionRunner,
         kittyEnabled: Bool = false, metaCache: PlaylistMetaCache = PlaylistMetaCache(),
         libraryCovers: LibraryCoverFetcher? = nil,
         artwork: ArtworkStore = ArtworkStore(),
         makeProvider: @escaping () -> MusicDataProvider? = { nil },
         loadMusicAppPlaylists: @escaping () -> MusicAppPlaylistNamesRead = { .success(names: [], subscription: []) },
         makeSources: @escaping ([String]) -> PlaylistDataSources = { _ in .empty },
         handoff: MusicTUIHandoff = RefusingHandoff(),
         warmUpSleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
         now: @escaping () -> Date = Date.init,
         screenWidth: @escaping () -> Int = { ScreenFrame.current().width },
         marks: MarkedSetStore = MarkedSetStore(),
         markedSetReaders: MarkedSetReaders? = nil) {
        self.marks = marks
        self.markedSetReaders = markedSetReaders ?? .live(backend: backend)
        self.routing = routing
        self.libraryCovers = libraryCovers
        self.artwork = artwork
        self.handoff = handoff
        self.provenanceDataEpoch = routing.dataEpoch
        self.backend = backend
        self.playlists = playlists
        self.playlistIDs = playlistIDs
        self.subscriptionNames = subscriptionNames
        self.sources = sources
        self.appQueue = appQueue
        self.status = status
        self.actions = actions
        self.kittyEnabled = kittyEnabled
        self.metaCache = metaCache
        self.makeProvider = makeProvider
        self.loadMusicAppPlaylists = loadMusicAppPlaylists
        self.makeSources = makeSources
        self.warmUpSleep = warmUpSleep
        self.now = now
        self.screenWidth = screenWidth
        self.meta = playlists.map { PlaylistMeta(name: $0) }
        if !playlists.isEmpty {
            // C2 item 0: the Shell's synchronous Music.app path (today's
            // construction-time behaviour, unchanged) — seed the rail from
            // the on-disk cache so it paints fully on first frame, then start
            // the background refresh that rewrites the cache.
            seedMetaFromCache()
            startBackgroundRefresh()
            railSource = .musicApp
        }
        // When `playlists` is empty (always, from the Shell — see
        // `openPlaylistsScene`), `railSource` stays nil: the first `tick()`
        // decides which library and starts its load off this thread.
    }

    func artPlacementsInvalidated() { lastPlaced = nil }

    private func seedMetaFromCache() {
        let cache = metaCache.load()
        for i in 0..<meta.count {
            guard let c = cache[meta[i].name] else { continue }
            meta[i].trackCount = c.count
            meta[i].durationSec = c.durationSec
            meta[i].isSmart = c.isSmart
            meta[i].specialKind = c.specialKind
            meta[i].loaded = true
            loaded.insert(i)
        }
    }

    /// Refresh every playlist's metadata off the main thread (so render never
    /// blocks on AppleScript), posting results to `inbox` and rewriting the cache.
    /// Batches can fail transiently when Music is under concurrent AppleScript load
    /// at startup (poller + preview fetches), so any index that doesn't come back is
    /// retried with backoff until all resolve or the attempt cap is hit.
    private func startBackgroundRefresh() {
        let names = playlists
        let sources = self.sources
        // Captured by VALUE, not `self`: the background thread must write
        // wherever this scene was told to (C0), and a weak `self` would race
        // teardown for no reason — the cache itself is what needs to survive.
        let metaCache = self.metaCache
        // Rule 10: captured here, on the main thread, BEFORE the thread
        // detaches — never read live from the background thread itself.
        let epoch = railEpoch
        Thread.detachNewThread { [weak self] in
            var merged = metaCache.load()
            var pending = Set(0..<names.count)
            var attempt = 0
            while !pending.isEmpty && attempt < 5 {
                attempt += 1
                let todo = pending.sorted()
                var i = 0
                while i < todo.count {
                    let batch = Array(todo[i..<min(i + 8, todo.count)])
                    let fetched = sources.onMeta(batch)
                    if !fetched.isEmpty { self?.postMeta(fetched, epoch: epoch) }
                    for (idx, v) in fetched where idx >= 0 && idx < names.count {
                        merged[names[idx]] = CachedPlaylistMeta(count: v.0, durationSec: v.1, isSmart: v.2, specialKind: v.3)
                        pending.remove(idx)
                    }
                    i += 8
                }
                if !pending.isEmpty { Thread.sleep(forTimeInterval: 0.6) } // let Music settle, then retry
            }
            metaCache.save(merged)
        }
    }

    private func postMeta(_ results: [Int: (Int, Int, Bool, String)], epoch: Int) {
        inboxLock.lock(); for (k, v) in results { inbox[k] = (epoch, v) }; inboxLock.unlock()
    }

    private func drainMeta() -> [Int: (epoch: Int, meta: (Int, Int, Bool, String))] {
        inboxLock.lock(); defer { inboxLock.unlock() }
        let r = inbox; inbox = [:]; return r
    }

    // MARK: filter helpers

    /// Move the rail cursor by `delta` positions within the (possibly filtered)
    /// visible list, clamped to its ends. Rule 7: over the CURRENT rail's own
    /// indices, never crossed between modes.
    private func moveRail(by delta: Int) {
        let vis = currentVisibleIndices()
        guard !vis.isEmpty else { return }
        let pos = vis.firstIndex(of: plCursor) ?? 0
        plCursor = vis[max(0, min(vis.count - 1, pos + delta))]
    }

    /// The indices `plCursor` moves over, in the CURRENT rail's own indexing:
    /// Music.app's (into `meta`/`playlists`) or Bridge's (into `bridgePlaylistRows`,
    /// MusicTUI's temp containers already excluded there). Rule 7: a Bridge
    /// cursor value is never read as an index into `playlists`, and the
    /// reverse — every key handler and render path goes through this rather
    /// than assuming which mode is live.
    private func currentVisibleIndices() -> [Int] {
        railSource == .bridge ? bridgeVisibleIndices() : visibleIndices()
    }

    private func visibleIndices() -> [Int] {
        guard !filterText.isEmpty else { return Array(0..<meta.count) }
        let q = filterText.lowercased()
        return (0..<meta.count).filter { meta[$0].name.lowercased().contains(q) }
    }

    private func bridgeVisibleIndices() -> [Int] {
        guard !filterText.isEmpty else { return Array(0..<bridgePlaylistRows.count) }
        let q = filterText.lowercased()
        return (0..<bridgePlaylistRows.count).filter { bridgePlaylistRows[$0].title.lowercased().contains(q) }
    }

    private func clampCursorToFilter() {
        let vis = currentVisibleIndices()
        if !vis.contains(plCursor) { plCursor = vis.first ?? 0 }
        plScroll = 0
    }

    /// After ANY change to `bridgePlaylistRows` — a fresh walk's first page
    /// replacing the list, or a later page appending to it, including after
    /// the C2-item-6 `r` retry restarts the walk from scratch — `plCursor`
    /// must still be a MEMBER of the active filter's visible set, not merely
    /// within its bounds. `plCursor` indexes the WHOLE (unfiltered) list
    /// directly (see `bridgeVisibleIndices()`'s doc comment), so a
    /// bounds-only check (`plCursor >= vis.count`) can leave it sitting at
    /// row 0 of the unfiltered list while the rail renders only the filtered
    /// rows: no cursor mark shows (its render position, found via
    /// `vis.firstIndex(of: plCursor)`, comes back nil), and the hero,
    /// preview, `p` and `s` all read `currentBridgeRow()` ->
    /// `bridgePlaylistRows[plCursor]` directly, so they silently show and
    /// would play the WRONG row. Reproduced live (2026-09-24, coordinator):
    /// a filter typed while Bridge was still warming, the 60s budget gave
    /// up, `r` retried, rows landed — the cursor stayed at 0 while the
    /// filtered rail showed its one match elsewhere in the list, and the
    /// hero showed the unfiltered row 0 instead.
    private func reclampBridgeCursorToFilter() {
        guard railSource == .bridge else { return }
        let vis = bridgeVisibleIndices()
        if !vis.contains(plCursor) { plCursor = vis.first ?? 0; plScroll = 0 }
    }
    /// Kick the full track-list fetch off-thread (inbox pattern); the tracks
    /// pane shows "Loading…" until it lands. The old synchronous version froze
    /// the whole shell for the duration of a 200-track fetch on Enter.
    private func loadFull() {
        trCursor = 0; trScroll = 0
        guard fullCache[plCursor] == nil, !fullInFlight.contains(plCursor) else { return }
        fullInFlight.insert(plCursor)
        let idx = plCursor
        let name = playlists[plCursor]
        let sources = self.sources
        let status = self.status
        let epoch = railEpoch   // rule 10: captured before the fetch, not read live from it
        previewQueue.async { [weak self] in
            let preview = sources.onTracks(idx)
            if preview == nil { status.post("Couldn't load tracks for '\(name)'.", error: true) }
            guard let self else { return }
            self.previewInboxLock.lock()
            self.fullInbox[idx] = (epoch, preview ?? PlaylistPreview(name: name, trackCount: 0, tracks: []))
            self.previewInboxLock.unlock()
        }
    }
    private func badgeText(_ m: PlaylistMeta) -> (String, String)? {
        switch playlistBadge(name: m.name, isSmart: m.isSmart ?? false, specialKind: m.specialKind ?? "none",
                             isSubscription: subscriptionNames.contains(m.name)) {
        case .smart: return ("SMART", ANSICode.amber)
        case .recent: return ("RECENT", ANSICode.amber)
        case .apple: return ("APPLE", ANSICode.amber)
        case .none: return nil
        }
    }

    /// "" when V is 0, else " · V video(s) skipped" (D11's exact plural rule:
    /// one video is "1 video skipped", several are "V videos skipped").
    private func skippedVideosSuffix(_ v: Int) -> String {
        guard v > 0 else { return "" }
        return " \u{00B7} \(v) video\(v == 1 ? "" : "s") skipped"
    }

    // MARK: - D7: provenance

    /// Once per tick, before anything else, compute which library the DATA
    /// selection implies and reset the rail if its recorded source no longer
    /// matches, or if the data source changed since it loaded (a moved
    /// `routing.dataEpoch`). An output switch alone resets nothing. Returns
    /// whether it reset, so the caller redraws.
    private func applyProvenance() -> Bool {
        let want: ListSource = makeProvider() != nil ? .bridge : .musicApp
        let dataEpoch = routing.dataEpoch
        let dataMoved = dataEpoch != provenanceDataEpoch
        provenanceDataEpoch = dataEpoch
        guard let source = railSource, source != want || dataMoved else { return false }
        resetRail(newWant: want)
        return true
    }

    /// C3 item 5: checked at the KEYPRESS for Enter, →, `p` and `s` —
    /// `tick`'s own provenance reset runs once per frame and may not have
    /// caught a flip that happened this same frame, before the next tick.
    /// Returns true (having posted the mismatch sentence, and sent nothing)
    /// when the rail's recorded source disagrees with what is selected RIGHT
    /// NOW; the caller does nothing else.
    private func refuseIfProvenanceMismatch() -> Bool {
        let bridgeSelected = makeProvider() != nil
        if railSource == .bridge, !bridgeSelected {
            status.post(LibraryProvenance.musicAppSelectedBridgeList, error: true, untilStateChange: true)
            return true
        }
        if railSource == .musicApp, bridgeSelected {
            status.post(LibraryProvenance.bridgeSelectedMusicAppList, error: true, untilStateChange: true)
            return true
        }
        return false
    }

    /// Clears every Music.app AND every Bridge structure, bumps the epoch so
    /// every in-flight background post (the Bridge walk, the Music.app async
    /// reload) is dropped on arrival, and leaves `railSource` nil so the very
    /// next step (`loadRail`) reloads from the right source this same tick.
    private func resetRail(newWant: ListSource) {
        invalidateBridgePreview()
        railEpoch += 1
        // Music.app list structures.
        playlists = []
        playlistIDs = []
        subscriptionNames = []
        sources = .empty
        meta = []
        loaded = []
        fullCache = [:]
        previewLines = [:]
        previewInFlight = []
        fullInFlight = []
        musicAppReloadDone = false
        musicAppReadFailed = false
        inboxLock.lock()
        inbox = [:]
        // `musicAppNamesPending` is left alone: a read in flight still posts
        // there, and the drain drops it on its old epoch while clearing
        // `musicAppReadInFlight` — nilling it here could strand that flag.
        inboxLock.unlock()
        previewInboxLock.lock()
        previewInbox = [:]
        fullInbox = [:]
        bridgePreviewInbox = []
        bridgePreviewDropped = []
        previewReaskStale = []
        previewReaskSpent = []
        previewReaskFocus = nil
        previewReaskToken += 1
        previewReaskEpoch = railEpoch
        previewInboxLock.unlock()
        // Bridge structures.
        bridgePlaylistRows = []
        bridgePlaylistsGeneration = nil
        bridgePlaylistsInstance = nil
        playlistsReread.reset()
        inboxLock.lock()
        localCoverCurrentEpoch = railEpoch
        localCoverPending = nil
        localCoverInbox.removeAll()
        localCoverRESTKeys.removeAll()
        artMapInbox = nil
        inboxLock.unlock()
        artMap = [:]
        artMapStarted = false
        artMapLoaded = false
        localCoverState.removeAll()
        localCoverInFlight.removeAll()
        libraryCovers?.cancelAll()
        bridgeDone = false
        bridgeTotal = nil
        bridgeFailure = nil
        bridgeWarming = false
        libraryRefreshLock.lock()
        libraryRefreshAdvertised = nil
        libraryRefreshLock.unlock()
        libraryRefreshProbeEpoch = nil
        playlistsFeed.reset()
        trackCounts = [:]
        skippedVideoCounts = [:]
        bridgePreview = [:]
        bridgePreviewFailure = [:]
        bridgePreviewInFlight = []
        bridgeTracksFeed?.reset()
        bridgeTracksFeed = nil
        bridgeTracksRows = []
        bridgeTracksListRev = nil
        bridgeTracksSkippedNotInLibrary = 0
        bridgeTracksDone = false
        bridgeTracksTotal = nil
        bridgeTracksFailure = nil
        bridgeTracksWarming = false
        bridgeTracksPlaylistID = nil
        bridgeTracksPlaylistName = nil
        // Cursor, focus, filter.
        focus = .playlists
        plCursor = 0; plScroll = 0
        trCursor = 0; trScroll = 0
        filterText = ""
        filtering = false
        railSource = nil
        status.post(newWant == .bridge ? LibraryProvenance.bridgePlaylistsShown : LibraryProvenance.musicAppPlaylistsShown)
    }

    /// Starts loading the rail from `want`, and records that as its source
    /// immediately (before anything has landed) so a second call this tick,
    /// or next tick, doesn't re-kick it.
    private func loadRail(_ want: ListSource) {
        switch want {
        case .bridge:
            railSource = .bridge
            playlistsFeed.start()
        case .musicApp:
            railSource = .musicApp
            kickMusicAppNamesRead()
        }
    }

    /// Starts the MusicTUI names read on a detached thread, unless one is
    /// already in flight (then this rail waits for it: never two AppleScript
    /// reads of the rail at once). The epoch is captured here, on the tick
    /// thread, and compared at the drain (rule 10).
    private func kickMusicAppNamesRead() {
        guard !musicAppReadInFlight else { return }
        musicAppReadInFlight = true
        let epoch = railEpoch
        let load = loadMusicAppPlaylists
        Thread.detachNewThread { [weak self] in
            let result = load()
            guard let self else { return }
            self.inboxLock.lock()
            self.musicAppNamesPending = (epoch, result)
            self.inboxLock.unlock()
        }
    }

    /// Applies a landed Music.app name load (construction's own seed already
    /// took the synchronous path in `init`; this is only ever the async,
    /// post-switch reload — D7 item 5).
    private func applyMusicAppNames(_ names: [String], _ subscription: Set<String>, _ ids: [String?]) {
        playlists = names
        playlistIDs = ids
        subscriptionNames = subscription
        sources = makeSources(names)
        artMap = [:]
        artMapStarted = false
        artMapLoaded = false
        inboxLock.lock()
        artMapInbox = nil
        localCoverRESTKeys.removeAll()
        inboxLock.unlock()
        meta = names.map { PlaylistMeta(name: $0) }
        loaded = []
        seedMetaFromCache()
        startBackgroundRefresh()
    }

    // MARK: - Refreshing a healthy SpanDAC rail

    /// What `r` says, in the order a refresh can speak. Short, because the status
    /// line is one row.
    enum RefreshText {
        /// SpanDAC was not asked to rebuild (no capability, or the ask failed):
        /// the list is only read again, which still helps after a SpanDAC restart.
        static let notAsked = "Reading your playlists from \(companionName) again\u{2026}"
        static let deferred = "\(companionName) can't refresh right now; showing the list it has. Try again in a minute."
        static let refreshing = "Refreshing your playlists\u{2026}"
        static let alreadyRefreshing = "Already refreshing your playlists\u{2026}"
        /// The second sentence because a newly made EMPTY playlist was absent from
        /// both MusicKit routes for at least 15 minutes (2026-10-16), and a drain
        /// listed it within 3 minutes of its first song; SpanDAC pushes nothing,
        /// so the person presses r again.
        static let installed = "Playlists refreshed. New playlists need a song; press r again."
        static let failed = "\(companionName) couldn't refresh your playlists; showing the list it has."
        static let restarted = "\(companionName) restarted; showing its fresh list."
        static let stillRefreshing = "\(companionName) is still refreshing; press r again shortly."
        static let readFailed = "Couldn't read your playlists."
    }

    /// `r` on a healthy SpanDAC rail. On the feed's worker: if SpanDAC lists
    /// `library.refresh`, ask it to rebuild (`slice.libraryRefresh`) and read what
    /// it did with the ask. Only a `started`/`joined` reply, with its ticket, is
    /// called a refresh, and only then is `slice.status`'s completion fact awaited
    /// (`LibraryRefreshWatch`, run by `BridgeListFeed.refresh` inside
    /// `LibraryReask`'s bound; a `joined` ask is followed up once there). Not advertised,
    /// or any failure of the status read or the op, is said plainly as a reload,
    /// then the list is read again all the same. `deferred` is said once, with no
    /// wait. The rows and selection stay on screen throughout. A plain stale
    /// re-ask already running is taken over (the feed ends it), and so is the
    /// scene's own automatic re-read (`rereadPlaylistsIfLeftBehind`), which may be
    /// waiting out a flagged list; only a refresh a person asked for and that is
    /// still running is told so (`alreadyRefreshing`).
    private func refreshBridgePlaylists() {
        let provider = makeProvider
        let status = self.status
        let epoch = railEpoch
        playlistsFeed.refresh(
            begin: { [weak self] () -> (() -> BridgeListFeed<MusicRow>.RefreshProgress)? in
                guard let p = provider() else { return nil }
                let advertised = p.supportsLibraryRefresh()
                self?.noteLibraryRefreshAdvertised(advertised, epoch: epoch)
                guard advertised else { status.post(RefreshText.notAsked); return nil }
                let outcome: SpanDACLibraryRefreshOutcome
                do { outcome = try p.libraryRefresh() } catch { status.post(RefreshText.notAsked); return nil }
                guard let watch = LibraryRefreshWatch(provider: p, outcome: outcome) else {
                    status.post(RefreshText.deferred)
                    return nil
                }
                status.post(RefreshText.refreshing)
                return { watch.progress() }
            },
            end: { ended in
                switch ended {
                case .listOnly: break   // `begin` already said what was asked
                case .settled(.installed): status.post(RefreshText.installed)
                case .settled(.failed): status.post(RefreshText.failed, error: true)
                case .settled(.restarted): status.post(RefreshText.restarted)
                case .settled(.deferred): status.post(RefreshText.deferred)
                case .settled(.pending), .boundSpent: status.post(RefreshText.stillRefreshing)
                case .readFailed: status.post(RefreshText.readFailed, error: true)
                }
            },
            // A refresh already running is not started twice; say so rather than
            // nothing, under the feed's lock so its finished line always lands after.
            alreadyRefreshing: { status.post(RefreshText.alreadyRefreshing) })
    }

    // MARK: Scene

    @discardableResult
    /// Put the rail on the playlist that is playing when the tab is opened —
    /// once, on arrival, never while the person is browsing (2026-09-22).
    func becameActive() { snapToPlayingPending = true }

    func resignedActive() {
        lastRenderedFrame = nil
        lastRailHit = nil
        lastTracksHit = nil
    }

    func tick(snapshot: NowPlayingSnapshot) -> Bool {
        var changed = false
        previewInboxLock.lock(); previewTickAt = now(); previewInboxLock.unlock()

        // D7: before anything else this tick, so a rail reset here also
        // reloads from the right source this same tick.
        if applyProvenance() { changed = true }
        if railSource == nil {
            loadRail(makeProvider() != nil ? .bridge : .musicApp)
            changed = true
        }

        // Music.app-only: the playing-playlist snap. `contextName` and
        // `playlists[$0]` are both Music.app concepts (an AppleScript
        // playlist-name context), so this never runs for a Bridge rail —
        // rule 7's "never crossed" applies here too.
        if railSource == .musicApp, snapToPlayingPending, !snapshot.contextName.isEmpty, !playlists.isEmpty {
            snapToPlayingPending = false
            // `plCursor` indexes the WHOLE list, not the filtered view (see
            // clampCursorToFilter), so the match is mapped back through `vis`.
            let vis = visibleIndices()
            if let row = indexOfPlayingPlaylist(vis.map { playlists[$0] },
                                                contextName: snapshot.contextName),
               vis[row] != plCursor {
                plCursor = vis[row]   // renderRail moves `plScroll` to follow it
                changed = true
            }
        }
        // The demand belongs to the view as it stands now (provenance, rail
        // source and the arrival snap all settled above), so it is validated
        // before the pump can re-issue a cover this view no longer shows.
        artwork.retainDemand(key: wantedHeroCoverKey())
        artwork.pump()   // cover retry / stale-slot deadlines, independent of painting
        if !artMapStarted, railSource == .musicApp, !playlists.isEmpty {
            if let load = sources.onArtworkMap {
                artMapStarted = true
                let epoch = railEpoch
                Thread.detachNewThread { [weak self] in
                    let map = load()
                    guard let self else { return }
                    self.inboxLock.lock()
                    if epoch == self.localCoverCurrentEpoch {
                        self.artMapInbox = (epoch, map)
                    }
                    self.inboxLock.unlock()
                }
            } else {
                artMapStarted = true
                artMapLoaded = true
            }
        }
        // Apply metadata the background refresh thread has fetched (off-main), so
        // the slow AppleScript never blocks a render frame.
        let fresh = drainMeta()
        inboxLock.lock()
        let landedMap = artMapInbox; artMapInbox = nil
        let landedLocalCovers = localCoverInbox; localCoverInbox = []
        let artLanded = artDirty; artDirty = false
        let landedNames = musicAppNamesPending; musicAppNamesPending = nil
        inboxLock.unlock()
        for item in landedLocalCovers where item.epoch == railEpoch {
            localCoverInFlight.remove(item.key)
            switch item.result {
            case .found(let id, let url):
                localCoverState[item.key] = .found(id: id, url: url)
                changed = true
            case .missing:
                localCoverState[item.key] = .missing
            case .transientFailure:
                let prevAttempts: Int
                if case .retryAfter(_, let n) = localCoverState[item.key] { prevAttempts = n } else { prevAttempts = 0 }
                let nextAttempts = prevAttempts + 1
                if nextAttempts <= Self.localCoverMaxRetries {
                    localCoverState[item.key] = .retryAfter(now().addingTimeInterval(Self.localCoverRetryBackoff),
                                                            attempts: nextAttempts)
                } else {
                    localCoverState[item.key] = .missing
                }
            }
        }
        for (idx, entry) in fresh where entry.epoch == railEpoch && idx >= 0 && idx < meta.count {
            let v = entry.meta
            meta[idx].trackCount = v.0
            meta[idx].durationSec = v.1
            meta[idx].isSmart = v.2
            meta[idx].specialKind = v.3
            meta[idx].loaded = true
            loaded.insert(idx)
            changed = true
        }
        if let landed = landedMap, landed.epoch == railEpoch {
            artMap = landed.map
            artMapLoaded = true
            inboxLock.lock()
            localCoverRESTKeys = Set(landed.map.keys)
            inboxLock.unlock()
            changed = true
        }
        if artLanded { changed = true }
        // Local embedded-artwork fallback for Music.app playlists whenever REST
        // artwork has finished loading (`artMapLoaded`) and has no entry for the
        // currently selected playlist (e.g. smart playlist, no custom playlist
        // art, token-less user, or 403/expired user token). Coalesces rapid
        // navigation to only the latest selection on a dedicated worker queue;
        // cancels obsolete pending work whenever selection moves to a cached,
        // REST-covered, negative-cached, or already-running playlist; rechecks
        // epoch and REST coverage before invoking Music.app. Never runs in Bridge mode.
        if railSource == .musicApp,
           artMapLoaded,
           plCursor >= 0, plCursor < meta.count,
           let loadCover = sources.onPlaylistCover {
            let plName = meta[plCursor].name
            let normKey = plName.lowercased().trimmingCharacters(in: .whitespaces)
            let shouldFetch: Bool
            if normKey.isEmpty || artMap[normKey] != nil || localCoverInFlight.contains(normKey) {
                shouldFetch = false
            } else {
                switch localCoverState[normKey] {
                case nil:
                    shouldFetch = true
                case .found, .missing:
                    shouldFetch = false
                case .retryAfter(let due, _):
                    shouldFetch = now() >= due
                }
            }
            if shouldFetch {
                localCoverInFlight.insert(normKey)
                let epoch = railEpoch
                var startWorker = false
                inboxLock.lock()
                if let replaced = localCoverPending, replaced.key != normKey {
                    // Replaced before it started — allow that skipped row to be fetched if revisited.
                    localCoverInFlight.remove(replaced.key)
                }
                localCoverPending = (epoch, normKey, plName, loadCover)
                if !localCoverWorkerRunning {
                    localCoverWorkerRunning = true
                    startWorker = true
                }
                inboxLock.unlock()
                if startWorker {
                    localCoverQueue.async { [weak self] in
                        self?.drainLocalCoverQueue()
                    }
                }
            } else {
                // Current selection does not need a queued extraction (already cached,
                // REST-covered, missing, in-flight, or in backoff): cancel any stale
                // pending job for a DIFFERENT playlist so it never runs obsolete work.
                inboxLock.lock()
                if let obsolete = localCoverPending, obsolete.key != normKey {
                    localCoverPending = nil
                    localCoverInFlight.remove(obsolete.key)
                }
                inboxLock.unlock()
            }
        } else {
            inboxLock.lock()
            if let obsolete = localCoverPending {
                localCoverPending = nil
                localCoverInFlight.remove(obsolete.key)
            }
            inboxLock.unlock()
        }
        // C2 item 2/4: the Music.app async reload's landing — only the
        // POST-SWITCH path posts here (construction's own seed is
        // synchronous), and only if the epoch and the rail's source still
        // agree with what it was kicked under.
        if let landed = landedNames {
            musicAppReadInFlight = false
            if landed.epoch == railEpoch, railSource == .musicApp {
                switch landed.read {
                case .success(let names, let subscription, let ids):
                    applyMusicAppNames(names, subscription, ids)
                    musicAppReloadDone = true
                case .failure:
                    musicAppReadFailed = true
                }
                changed = true
            }
        }
        // A rail still waiting for names with none in flight: its read was
        // dropped (it started under an older epoch), so start the current one.
        // A failed rail waits for `r`, not for another automatic read.
        if railSource == .musicApp, playlists.isEmpty, !musicAppReloadDone,
           !musicAppReadFailed, !musicAppReadInFlight {
            kickMusicAppNamesRead()
        }
        // Landed preview and full-track fetches.
        previewInboxLock.lock()
        let freshPreviews = previewInbox; previewInbox = [:]
        let freshFull = fullInbox; fullInbox = [:]
        let freshBridgePreviews = bridgePreviewInbox; bridgePreviewInbox = []
        let droppedPreviews = bridgePreviewDropped; bridgePreviewDropped = []
        previewInboxLock.unlock()
        for (idx, entry) in freshPreviews {
            previewInFlight.remove(idx)
            guard entry.epoch == railEpoch else { continue }   // rule 10: outlived a provenance switch
            previewLines[idx] = entry.lines
            changed = true
        }
        for (idx, entry) in freshFull {
            fullInFlight.remove(idx)
            guard entry.epoch == railEpoch else { continue }   // rule 10: outlived a provenance switch
            fullCache[idx] = entry.preview
            changed = true
        }
        for (pid, epoch) in droppedPreviews where epoch == railEpoch {
            bridgePreviewInFlight.remove(pid)
        }
        // C3 item 1: the Bridge preview's own landings.
        for (pid, epoch, outcome) in freshBridgePreviews {
            bridgePreviewInFlight.remove(pid)
            guard epoch == railEpoch else { continue }   // rule 10: outlived a provenance switch
            switch outcome {
            case .success(let rows, let total, let skippedVideos, let flagged):
                bridgePreview[pid] = rows
                trackCounts[pid] = total
                skippedVideoCounts[pid] = skippedVideos
                previewInboxLock.lock()
                if flagged { previewReaskStale.insert(pid) } else { previewReaskStale.remove(pid) }
                previewInboxLock.unlock()
            case .failure(let sentence):
                bridgePreviewFailure[pid] = sentence
            }
            changed = true
        }

        // C2 item 3/rule 9: the Bridge list drain. `replace` and `append` are
        // NOT mutually exclusive within one drain — a fast local-socket walk
        // routinely finishes several pages before the scene's first tick, so
        // both must be applied, every tick, in this order (Part A's live-gate
        // finding).
        let bridgeDrain = playlistsFeed.drain()
        if let replace = bridgeDrain.replace {
            // A re-ask replacement is the SAME list read again, so the row the
            // person is on (or has drilled into) is followed by id to wherever
            // it now sits; an index would land on whichever playlist moved
            // into its place while the tracks pane still belonged to the old one.
            let anchor: String? = bridgeDrain.reasked
                ? (focus == .tracks ? bridgeTracksPlaylistID : currentBridgeRow()?.id)
                : nil
            bridgePlaylistRows = replace.filter { !isTempPlaylistName($0.title) }
            bridgePlaylistsGeneration = bridgeDrain.generation
            bridgePlaylistsInstance = bridgeDrain.libraryInstance
            if let anchor {
                if let idx = bridgePlaylistRows.firstIndex(where: { $0.id == anchor }) {
                    plCursor = idx
                    // Still in the list but filtered out of the rail: the cursor
                    // is about to move to a visible row, so a pane left bound to
                    // this id would split from it. Close it, as for a vanished row.
                    if focus == .tracks, !bridgeVisibleIndices().contains(idx) { closeBridgeDrillIn() }
                } else if focus == .tracks {
                    closeBridgeDrillIn()   // the playlist is gone: no pane for a row that isn't there
                }
            }
            reclampBridgeCursorToFilter()
            changed = true
        }
        if !bridgeDrain.append.isEmpty {
            bridgePlaylistRows.append(contentsOf: bridgeDrain.append.filter { !isTempPlaylistName($0.title) })
            bridgePlaylistsGeneration = bridgeDrain.generation
            bridgePlaylistsInstance = bridgeDrain.libraryInstance
            // A page appended after an empty-vis replace can be the one that
            // introduces the filter's first match — see
            // `reclampBridgeCursorToFilter`'s doc comment.
            reclampBridgeCursorToFilter()
            changed = true
        }
        if bridgeTotal != bridgeDrain.total { bridgeTotal = bridgeDrain.total; changed = true }
        if bridgeFailure != bridgeDrain.failure { bridgeFailure = bridgeDrain.failure; changed = true }
        if bridgeWarming != bridgeDrain.warming { bridgeWarming = bridgeDrain.warming; changed = true }
        if bridgeDrain.done && !bridgeDone { bridgeDone = true; changed = true }
        probeLibraryRefreshCapabilityIfNeeded()

        // C3 item 2: the drill-in's own tracks feed, same replace-then-append
        // discipline (rule 9) as the list above.
        if let feed = bridgeTracksFeed {
            let drain = feed.drain()
            if let replace = drain.replace {
                // A re-ask replacement is the SAME playlist read again, so the
                // selected track is followed to wherever it now sits. Identity
                // is (row id, which occurrence of that id): a playlist may
                // repeat a song, and the id alone would jump to the first copy.
                // When that exact occurrence is gone the cursor stays at its index; either way it
                // and the scroll are clamped into the new count (an empty list
                // included), or render's `trScroll..<end` traps on a shrunk list.
                let keep: (id: String, occurrence: Int)? = drain.reasked && trCursor < bridgeTracksRows.count
                    ? (bridgeTracksRows[trCursor].id,
                       bridgeTracksRows[..<trCursor].filter { $0.id == bridgeTracksRows[trCursor].id }.count)
                    : nil
                bridgeTracksRows = replace
                if let keep {
                    let matches = replace.indices.filter { replace[$0].id == keep.id }
                    // Exactly this occurrence, or nothing: another copy of the song is a different row.
                    if matches.count > keep.occurrence { trCursor = matches[keep.occurrence] }
                }
                clampBridgeTracksCursor()
                changed = true
            }
            if !drain.append.isEmpty {
                bridgeTracksRows.append(contentsOf: drain.append)
                changed = true
            }
            if bridgeTracksListRev != drain.listRev { bridgeTracksListRev = drain.listRev }
            bridgeTracksSkippedNotInLibrary = drain.skippedNotInLibrary ?? 0
            if bridgeTracksTotal != drain.total { bridgeTracksTotal = drain.total; changed = true }
            if bridgeTracksFailure != drain.failure {
                bridgeTracksFailure = drain.failure
                // D4: a failure clears the rows and keeps the sentence — a
                // walk that failed never shows a partial list.
                if drain.failure != nil {
                    bridgeTracksRows = []; bridgeTracksListRev = nil; bridgeTracksSkippedNotInLibrary = 0
                    clampBridgeTracksCursor()
                }
                changed = true
            }
            if bridgeTracksWarming != drain.warming { bridgeTracksWarming = drain.warming; changed = true }
            if drain.done && !bridgeTracksDone { bridgeTracksDone = true; changed = true }
            if let pid = bridgeTracksPlaylistID {
                if let total = drain.total { trackCounts[pid] = total }
                if let skippedVideos = drain.skippedVideos { skippedVideoCounts[pid] = skippedVideos }
            }
        }

        let z = playlistZones(width: screenWidth())
        // Kick off a preview fetch (off-thread) when the pane is shown and empty.
        // Music.app-only: Bridge's own preview kick is the block just below.
        if railSource == .musicApp, focus == .playlists, z.mode == .three,
           previewLines[plCursor] == nil, !previewInFlight.contains(plCursor) {
            previewInFlight.insert(plCursor)
            let idx = plCursor
            let sources = self.sources
            let epoch = railEpoch   // rule 10: captured before the fetch, not read live from it
            previewQueue.async { [weak self] in
                let lines = sources.onPreview(idx) ?? []
                guard let self else { return }
                self.previewInboxLock.lock()
                self.previewInbox[idx] = (epoch, lines)
                self.previewInboxLock.unlock()
            }
        }
        // C3 item 1: Bridge's own preview kick — a small read of the
        // FOCUSED playlist, only at the rail (not while drilled in, where the
        // tracks feed above is the live read) and only in three-zone layout,
        // where the pane is actually shown.
        let wantedRow: MusicRow? = railSource == .bridge ? currentBridgeRow() : nil
        var previewToken: BridgePreviewToken? = nil
        bridgeWantedLock.lock()
        if let row = wantedRow, focus == .playlists, z.mode == .three {
            previewToken = BridgePreviewToken(id: row.id, epoch: railEpoch, generation: bridgePreviewGeneration)
        }
        bridgePreviewToken = previewToken
        bridgeWantedLock.unlock()
        if railSource == .bridge, focus == .playlists, z.mode == .three, let row = wantedRow, let token = previewToken {
            let pid = row.id
            if bridgePreview[pid] == nil, bridgePreviewFailure[pid] == nil, !bridgePreviewInFlight.contains(pid),
               let provider = makeProvider() {
                // Only a row the cursor has rested on is read: one still being
                // scrolled past costs SpanDAC a full read for nothing.
                let t = now()
                if bridgePreviewRest?.id != pid { bridgePreviewRest = (pid, t) }
                if let rest = bridgePreviewRest, t.timeIntervalSince(rest.since) >= Self.bridgePreviewRest {
                    bridgePreviewInFlight.insert(pid)
                    let epoch = railEpoch
                    let sleep = warmUpSleep
                    previewQueue.async { [weak self] in
                        // A read for a row the cursor has since left is dropped
                        // unsent, and its in-flight mark cleared so the row can
                        // be previewed if the cursor comes back.
                        guard let self else { return }
                        self.bridgeWantedLock.lock()
                        let stillWanted = self.bridgePreviewToken == token
                        self.bridgeWantedLock.unlock()
                        guard stillWanted else {
                            self.previewInboxLock.lock()
                            self.bridgePreviewDropped.append((pid, epoch))
                            self.previewInboxLock.unlock()
                            return
                        }
                        do {
                            let page = try retryingWhileWarming(budget: WarmUpBudget(), sleep: sleep) {
                                try provider.playlistTracks(playlistID: pid, cursor: nil, limit: PlaylistsScene.bridgePreviewLimit)
                            }
                            self.previewInboxLock.lock()
                            self.bridgePreviewInbox.append(
                                (pid, epoch, .success(rows: page.rows, total: page.total ?? page.rows.count,
                                                      skippedVideos: page.skippedVideos,
                                                      flagged: LibraryReask.flagged(page))))
                            self.previewInboxLock.unlock()
                        } catch {
                            let sentence = (error as? MusicProviderError)?.errorDescription
                                ?? "Couldn't read that playlist from your library."
                            self.previewInboxLock.lock()
                            self.bridgePreviewInbox.append((pid, epoch, .failure(sentence)))
                            self.previewInboxLock.unlock()
                        }
                    }
                }
            }
        } else {
            bridgePreviewRest = nil
        }
        syncPreviewReask(token: previewToken)
        if let covers = libraryCovers {
            covers.focus(bridgeCoverTarget())
            rereadPlaylistsIfLeftBehind(covers)
            let landed = covers.landed
            if landed != lastCoverLanded { lastCoverLanded = landed; changed = true }
        }
        return changed
    }

    /// SpanDAC can leave this list behind two ways. A restart gives it a new
    /// library instance: the fetcher (rightly) asks for no cover under the old one,
    /// no refusal ever arrives, and the readiness it reads for the focused row,
    /// whatever its list's instance, is the only sign. A library refresh moves the
    /// snapshot's generation: every cover asked under the list on screen is refused
    /// as `stale_generation`, and the fetcher names that list. Either way the hero
    /// would stay a gradient until the person pressed `r`, so read the list again in
    /// place, once per list (stale generation) or per pair of instances (restart).
    /// It is `playlistsFeed.refresh()` with nothing to ask SpanDAC to rebuild, which
    /// is what `r` does minus its `begin` and `end`: no `slice.libraryRefresh`, and
    /// no status line at any point. It posts ONE `reasked` replacement, which the
    /// drain applies by row id (the cursor and an open tracks pane follow their
    /// playlist). A failed or superseded read leaves the list and the gradient as
    /// they were; a read that FAILS is asked again after a delay, a bounded few
    /// times (`ListReread`), never on a tick.
    private func rereadPlaylistsIfLeftBehind(_ covers: LibraryCoverFetcher) {
        guard railSource == .bridge, bridgeFailure == nil,
              let generation = bridgePlaylistsGeneration, let instance = bridgePlaylistsInstance
        else { return }
        let applied = LibraryCoverFetcher.StaleList(generation: generation, libraryInstance: instance)
        let ready = covers.readinessInstance()
        let at = now()
        let due = playlistsReread.due(applied: applied, staleRefusal: covers.staleList(for: .playlists),
                                      readyInstance: ready, now: at)
        guard due.any else { return }
        let ticket = playlistsReread.began(due, now: at)
        let reread = playlistsReread
        switch playlistsFeed.refresh(end: { reread.finished(ticket, succeeded: $0 != .readFailed) },
                                 // A person's `r` takes this read over and its `end` never comes.
                                 displaced: { reread.release(ticket) }, joinReask: true) {
        case .started, .tookOver: break
        // The list's own walk, or a refresh the person asked for, is running and
        // lands its own rows; look again on a later tick.
        case .busy, .alreadyRefreshing, .joined: reread.release(ticket)
        }
    }

    /// The focused top-level Bridge row's cover request, or nil: only while the
    /// rail is Bridge's and is the top-level list (not drilled into a playlist),
    /// and only for rows whose applied list pages stated a generation and a library
    /// instance. Temp `__album__` containers are never rows (filtered at drain).
    private func bridgeCoverTarget() -> LibraryCoverFetcher.Target? {
        guard railSource == .bridge, focus == .playlists, let row = currentBridgeRow(),
              let generation = bridgePlaylistsGeneration, let instance = bridgePlaylistsInstance
        else { return nil }
        return LibraryCoverFetcher.Target(owner: .playlists, kind: .playlist, id: row.id,
                                          generation: generation, libraryInstance: instance,
                                          dataEpoch: routing.dataEpoch)
    }

    /// Already-installed cover lookup for the Bridge hero — includes `.tracks`
    /// so drilling into a playlist keeps its already-fetched cover on screen
    /// instead of dropping back to a gradient (without starting new fetches).
    private func bridgeHeroCoverTarget() -> LibraryCoverFetcher.Target? {
        guard railSource == .bridge, (focus == .playlists || focus == .tracks),
              let row = currentBridgeRow(),
              let generation = bridgePlaylistsGeneration, let instance = bridgePlaylistsInstance
        else { return nil }
        return LibraryCoverFetcher.Target(owner: .playlists, kind: .playlist, id: row.id,
                                          generation: generation, libraryInstance: instance,
                                          dataEpoch: routing.dataEpoch)
    }

    /// Current = the same focus (token), the same provenance, and this tab
    /// still ticking. Under `previewInboxLock`.
    private func previewReaskIsCurrentLocked(token: Int, epoch: Int) -> Bool {
        previewReaskToken == token && previewReaskEpoch == epoch
            && now().timeIntervalSince(previewTickAt) <= Self.previewTabLiveWindow
    }

    private func previewReaskIsCurrent(token: Int, epoch: Int) -> Bool {
        previewInboxLock.lock(); defer { previewInboxLock.unlock() }
        return previewReaskIsCurrentLocked(token: token, epoch: epoch)
    }

    /// Runs on the tick thread each tick. The focused Bridge rail playlist
    /// (`previewToken`, non-nil only while the pane is live) decides which
    /// playlist a re-ask worker may serve: when it changes the token moves and an
    /// older worker stops at its next check. If that playlist's shown preview is
    /// flagged, not spent, and no worker is running, one starts.
    ///
    /// The worker runs `LibraryReask.run` with the injected sleep: a one-page
    /// probe (the same 50-row read the preview makes) every 5 s until it comes
    /// back unflagged, then a re-read that is posted to `bridgePreviewInbox` (with
    /// its flag) only while the playlist is still current. It holds the scene
    /// weakly, so a closed scene is not kept alive for up to 600 s.
    private func syncPreviewReask(token previewToken: BridgePreviewToken?) {
        let wantedID = previewToken?.id
        let focus = previewToken.map { PreviewReaskFocus(id: $0.id, epoch: $0.epoch) }
        previewInboxLock.lock()
        if focus != previewReaskFocus { previewReaskFocus = focus; previewReaskToken += 1 }
        let token = previewReaskToken
        let epoch = previewReaskEpoch
        let start = wantedID.map {
            previewReaskStale.contains($0) && !previewReaskSpent.contains($0) && previewReaskRunning == nil
        } ?? false
        if start { previewReaskRunning = token }
        previewInboxLock.unlock()
        guard start, let pid = wantedID else { return }
        guard let provider = makeProvider() else {
            previewInboxLock.lock(); if previewReaskRunning == token { previewReaskRunning = nil }; previewInboxLock.unlock()
            return
        }
        let sleep = warmUpSleep
        Thread.detachNewThread { [weak self] in
            var fresh = false
            LibraryReask.run(
                sleep: sleep,
                isCurrent: { [weak self] in self?.previewReaskIsCurrent(token: token, epoch: epoch) ?? false },
                probe: {
                    try provider.playlistTracks(playlistID: pid, cursor: nil, limit: PlaylistsScene.bridgePreviewLimit)
                },
                rewalk: { [weak self] in
                    // Re-check BEFORE the read (no request for a playlist the
                    // person has left), and again under the lock before posting.
                    guard let scene = self,
                          scene.previewReaskIsCurrent(token: token, epoch: epoch),
                          let page = try? provider.playlistTracks(
                              playlistID: pid, cursor: nil, limit: PlaylistsScene.bridgePreviewLimit)
                    else { return false }
                    let flagged = LibraryReask.flagged(page)
                    scene.previewInboxLock.lock()
                    let post = scene.previewReaskIsCurrentLocked(token: token, epoch: epoch)
                    if post {
                        scene.bridgePreviewInbox.append(
                            (pid, epoch, .success(rows: page.rows, total: page.total ?? page.rows.count,
                                                  skippedVideos: page.skippedVideos, flagged: flagged)))
                        // Not stale any more from this moment, so a tick that
                        // runs before the landing drains cannot start another worker.
                        if !flagged { scene.previewReaskStale.remove(pid) }
                    }
                    scene.previewInboxLock.unlock()
                    if post && !flagged { fresh = true }
                    return post && flagged
                })
            guard let scene = self else { return }
            scene.previewInboxLock.lock()
            if scene.previewReaskRunning == token { scene.previewReaskRunning = nil }
            // Still current yet not fresh: the bound ran out or a read failed.
            // (A worker ended by a focus move, tab leave or switch is not
            // spent: it restarts when the playlist is current again.)
            if scene.previewReaskIsCurrentLocked(token: token, epoch: epoch) && !fresh {
                scene.previewReaskSpent.insert(pid)
            }
            scene.previewInboxLock.unlock()
            scene.previewReaskFinishedForTest?()
        }
    }

    func render(frame: ShellFrame, snapshot: NowPlayingSnapshot) -> String {
        lastRenderedFrame = frame
        lastRailHit = nil
        lastTracksHit = nil
        var out = ""
        // Clear the body region first.
        for r in frame.bodyY..<(frame.bodyY + frame.bodyHeight) {
            out += ANSICode.moveTo(row: r, col: 1) + ANSICode.clearLine
        }
        let z = playlistZones(width: frame.width)
        let bodyTop = frame.bodyY
        let bodyBottom = frame.bodyY + frame.bodyHeight - 1

        if railSource == .bridge {
            renderBridge(z, into: &out, bodyTop: bodyTop, bodyBottom: bodyBottom, cellW: frame.cellW, cellH: frame.cellH)
            if filtering || !filterText.isEmpty {
                out += ANSICode.moveTo(row: bodyTop, col: z.railX)
                out += "\(ANSICode.cyan)/\(ANSICode.reset) \(ANSICode.brightWhite)\(filterText)\(ANSICode.reset)\(filtering ? "\u{2588}" : "")"
            }
            return out
        }
        // C2 item 2: a post-switch Music.app reload that landed with zero
        // playlists — `meta` would be empty, and `renderHero`'s `meta[plCursor]`
        // must never be reached with nothing in it.
        if railSource == .musicApp, playlists.isEmpty, musicAppReloadDone {
            out += ANSICode.moveTo(row: bodyTop, col: z.railX) + "\(ANSICode.dim)No playlists found.\(ANSICode.reset)"
            return out
        }
        // A failed read is never an empty library: say so, and how to retry
        // (the SpanDAC rail's own "... - press r to retry" shape).
        if railSource == .musicApp, playlists.isEmpty, musicAppReadFailed {
            out += ANSICode.moveTo(row: bodyTop, col: z.railX)
                + "\(ANSICode.dim)\(Self.musicAppReadFailedText)\(ANSICode.reset)"
            return out
        }
        // Nothing decided yet (the very first frame after a Bridge-intended
        // construction, before its first `tick()`), or an async reload still
        // in flight: `meta` is empty and the byte-for-byte Music.app path
        // below must not run over it.
        if meta.isEmpty {
            out += ANSICode.moveTo(row: bodyTop, col: z.railX) + "\(ANSICode.dim)Loading playlists\u{2026}\(ANSICode.reset)"
            return out
        }

        // Music.app rendering, byte-for-byte unchanged from before C2.
        renderRail(z, into: &out, bodyTop: bodyTop, bodyBottom: bodyBottom)
        renderHero(z, into: &out, bodyTop: bodyTop, bodyBottom: bodyBottom, cellW: frame.cellW, cellH: frame.cellH)
        if focus == .tracks {
            renderTrackList(z, into: &out, bodyTop: bodyTop, bodyBottom: bodyBottom)
        } else {
            renderPreview(z, into: &out, bodyTop: bodyTop, bodyBottom: bodyBottom)
        }
        if filtering || !filterText.isEmpty {
            out += ANSICode.moveTo(row: bodyTop, col: z.railX)
            out += "\(ANSICode.cyan)/\(ANSICode.reset) \(ANSICode.brightWhite)\(filterText)\(ANSICode.reset)\(filtering ? "\u{2588}" : "")"
        }
        return out
    }

    func handle(_ key: KeyPress) -> SceneAction {
        // Mode-aware (C3): Music.app's track count is keyed by `plCursor`
        // into `fullCache`; Bridge's is the drilled-in feed's own row count.
        // Reading the wrong one clamped `trCursor` to 0 forever on a Bridge
        // rail, since `fullCache` is never populated there.
        let trackCount = railSource == .bridge ? bridgeTracksRows.count : (fullCache[plCursor]?.tracks.count ?? 0)

        if filtering {
            switch key {
            case .enter: filtering = false
            case .escape: filtering = false; filterText = ""; clampCursorToFilter()
            // Arrows navigate the filtered list WHILE typing (fzf-style) —
            // having to Enter out of filter mode first was pure friction.
            case .up: moveRail(by: -1)
            case .down: moveRail(by: 1)
            case .char(let c) where c == "\u{7F}" || c == "\u{8}":
                if !filterText.isEmpty { filterText.removeLast() }
                clampCursorToFilter()
            case .char(let c): filterText.append(c); clampCursorToFilter()
            case .space: filterText.append(" "); clampCursorToFilter()
            default: break
            }
            return .redraw
        }

        // Vim aliases: j/k/h/l/g/G/ctrl-d/ctrl-u. Applied here, after the raw
        // filter-text capture above returns, so typing a playlist name
        // containing those letters into the filter box isn't intercepted.
        let key = vimAlias(key, listScene: true)

        switch key {
        case .up:
            if focus == .playlists { moveRail(by: -1) }
            else { trCursor = max(0, trCursor - 1) }
            return .redraw
        case .down:
            if focus == .playlists { moveRail(by: 1) }
            else { trCursor = min(max(0, trackCount - 1), trCursor + 1) }
            return .redraw
        case .pageUp:
            if focus == .playlists { moveRail(by: -10) }
            else { trCursor = max(0, trCursor - 10) }
            return .redraw
        case .pageDown:
            if focus == .playlists { moveRail(by: 10) }
            else { trCursor = min(max(0, trackCount - 1), trCursor + 10) }
            return .redraw
        case .home:
            if focus == .playlists, let first = currentVisibleIndices().first { plCursor = first }
            else { trCursor = 0 }
            return .redraw
        case .end:
            if focus == .playlists, let last = currentVisibleIndices().last { plCursor = last }
            else { trCursor = max(0, trackCount - 1) }
            return .redraw
        case .char("/"):
            filtering = true
            return .redraw
        case .enter:
            if focus == .playlists {
                if refuseIfProvenanceMismatch() { return .redraw }
                if railSource == .bridge { drillBridgePlaylist(); return .redraw }
                guard playlists.indices.contains(plCursor) else { return .none }   // still loading, failed or empty
                loadFull(); focus = .tracks; trCursor = 0; trScroll = 0
                return .redraw
            } else {
                if refuseIfProvenanceMismatch() { return .redraw }
                if railSource == .bridge {
                    // C3 item 3: matches today's "still loading" guard.
                    guard bridgeTracksDone, bridgeTracksFailure == nil, !bridgeTracksRows.isEmpty,
                          let pid = bridgeTracksPlaylistID, let name = bridgeTracksPlaylistName else { return .none }
                    playBridgePlaylist(playlistID: pid, name: name, shuffle: false, startAt: trCursor + 1,
                                       startRequired: true, rows: bridgeTracksRows,
                                       skippedVideos: skippedVideoCounts[pid] ?? 0,
                                       skippedNotInLibrary: bridgeTracksSkippedNotInLibrary,
                                       listRev: bridgeTracksListRev)
                    return .push(.nowPlaying)
                }
                guard fullCache[plCursor] != nil else { return .none }   // still loading
                playTrack(trCursor)
                return .push(.nowPlaying)
            }
        case .right:
            // → drills in like Enter on the rail (vim `l` arrives here as
            // .right), symmetric with ← back. At tracks focus Enter means
            // play, so → is a no-op — there's nothing deeper to drill into.
            guard focus == .playlists else { return .none }
            if refuseIfProvenanceMismatch() { return .redraw }
            if railSource == .bridge { drillBridgePlaylist(); return .redraw }
            guard playlists.indices.contains(plCursor) else { return .none }
            loadFull(); focus = .tracks; trCursor = 0; trScroll = 0
            return .redraw
        case .left:
            if focus == .tracks {
                // C3 item 2: back to the rail stops the tracks walk.
                if railSource == .bridge { bridgeTracksFeed?.reset(); bridgeTracksFeed = nil }
                focus = .playlists
                return .redraw
            }
            invalidateBridgePreview()
            return .pop
        case .escape:
            // Combined play: Esc clears the marks first, at either focus; its
            // back and leave-the-tab meanings apply only once nothing is
            // marked. (The filter's own Esc, above, still only closes it.)
            if !marks.isEmpty {
                marks.clear()
                status.post(marksClearedLine)
                return .redraw
            }
            if focus == .tracks {
                if railSource == .bridge { bridgeTracksFeed?.reset(); bridgeTracksFeed = nil }
                focus = .playlists
                return .redraw
            }
            invalidateBridgePreview()
            return .pop
        // C2 item 6: Bridge's own retry, only while a failure is showing —
        // resets and restarts only the Bridge feed, never the Music.app
        // background refresh (which has no such key at all). Otherwise `r`
        // does nothing, as today (falls to `default`).
        case .char("r") where railSource == .bridge && focus == .playlists && bridgeFailure != nil:
            // The feed's reset drops an outstanding automatic re-read's ending, so its claim
            // goes with it (as the provenance reset pairs them), or a re-read the fresh load
            // leaves due would wait out the lost-outcome bound.
            playlistsFeed.reset()
            playlistsReread.reset()
            bridgeFailure = nil
            bridgeDone = false
            playlistsFeed.start()
            status.post("Asking \(companionName) for your playlists again\u{2026}")
            return .none
        // The MusicTUI rail's failed names read: `r` reads again (one read,
        // joining any still in flight).
        case .char("r") where railSource == .musicApp && focus == .playlists && musicAppReadFailed:
            musicAppReadFailed = false
            kickMusicAppNamesRead()
            status.post("Reading your playlists again\u{2026}")
            return .redraw
        // A healthy SpanDAC rail: `r` refreshes it. See `refreshBridgePlaylists`.
        case .char("r") where railSource == .bridge && focus == .playlists && bridgeFailure == nil:
            refreshBridgePlaylists()
            return .none
        // C3 item 2: the tracks-level retry — starts a new walk, exactly as
        // a drill-in does.
        case .char("r") where railSource == .bridge && focus == .tracks && bridgeTracksFailure != nil:
            drillBridgePlaylist()
            return .none
        // Combined play: with marks, `p` / `s` on the rail play the marked
        // set (whose own source decides, not this rail's); with none they
        // mean what they always did.
        case .char("p") where focus == .playlists && !marks.isEmpty:
            playMarks(shuffle: false)
            return .push(.nowPlaying)
        case .char("s") where focus == .playlists && !marks.isEmpty:
            playMarks(shuffle: true)
            return .push(.nowPlaying)
        case .char("p"):
            if refuseIfProvenanceMismatch() { return .redraw }
            if railSource == .bridge {
                guard let row = currentBridgeRow() else { return .none }
                appQueue.clear()
                let cached = focus == .tracks && bridgeTracksPlaylistID == row.id
                    && bridgeTracksDone && bridgeTracksFailure == nil
                playBridgePlaylist(playlistID: row.id, name: row.title, shuffle: false, startAt: 1,
                                   startRequired: false, rows: cached ? bridgeTracksRows : nil,
                                   skippedVideos: cached ? skippedVideoCounts[row.id] : nil,
                                   skippedNotInLibrary: cached ? bridgeTracksSkippedNotInLibrary : 0,
                                   listRev: cached ? bridgeTracksListRev : nil)
                return .push(.nowPlaying)
            }
            guard playlists.indices.contains(plCursor) else { return .none }
            playPlaylist(shuffle: false); return .push(.nowPlaying)
        case .char("s"):
            if refuseIfProvenanceMismatch() { return .redraw }
            if railSource == .bridge {
                guard let row = currentBridgeRow() else { return .none }
                appQueue.clear()
                let cached = focus == .tracks && bridgeTracksPlaylistID == row.id
                    && bridgeTracksDone && bridgeTracksFailure == nil
                playBridgePlaylist(playlistID: row.id, name: row.title, shuffle: true, startAt: 1,
                                   startRequired: false, rows: cached ? bridgeTracksRows : nil,
                                   skippedVideos: cached ? skippedVideoCounts[row.id] : nil,
                                   skippedNotInLibrary: cached ? bridgeTracksSkippedNotInLibrary : 0,
                                   listRev: cached ? bridgeTracksListRev : nil)
                return .push(.nowPlaying)
            }
            guard playlists.indices.contains(plCursor) else { return .none }
            playPlaylist(shuffle: true); return .push(.nowPlaying)
        case .char("b"):
            return .push(.nowPlaying)
        case .char("m"):
            return toggleMarkUnderCursor()
        default:
            return .none
        }
    }

    func handleMouse(_ event: MouseEvent, frame: ShellFrame) -> SceneAction {
        guard !capturesAllInput, lastRenderedFrame == frame else { return .none }
        let trackCount = railSource == .bridge ? bridgeTracksRows.count : (fullCache[plCursor]?.tracks.count ?? 0)
        switch event.kind {
        case .scrollUp, .scrollDown:
            if focus == .tracks {
                guard let hit = lastTracksHit, hit.contains(col: event.col, row: event.row),
                      trackCount > 0 else { return .none }
                if event.kind == .scrollUp {
                    guard trCursor > 0 else { return .none }
                    trCursor -= 1
                    return .redraw
                } else {
                    guard trCursor < trackCount - 1 else { return .none }
                    trCursor += 1
                    return .redraw
                }
            } else {
                guard let hit = lastRailHit, hit.contains(col: event.col, row: event.row) else { return .none }
                let vis = currentVisibleIndices()
                guard let pos = vis.firstIndex(of: plCursor) else { return .none }
                if event.kind == .scrollUp {
                    guard pos > 0 else { return .none }
                    plCursor = vis[pos - 1]
                    return .redraw
                } else {
                    guard pos < vis.count - 1 else { return .none }
                    plCursor = vis[pos + 1]
                    return .redraw
                }
            }
        case .leftClick:
            if focus == .tracks,
               let hit = lastTracksHit,
               let index = hit.hitIndex(col: event.col, row: event.row),
               index < trackCount {
                if trCursor == index {
                    return handle(.enter)
                }
                trCursor = index
                return .redraw
            }
            if let hit = lastRailHit,
               let pos = hit.hitIndex(col: event.col, row: event.row) {
                let vis = currentVisibleIndices()
                guard pos < vis.count else { return .none }
                let realIndex = vis[pos]
                if focus == .tracks {
                    if railSource == .bridge { bridgeTracksFeed?.reset(); bridgeTracksFeed = nil }
                    focus = .playlists
                    plCursor = realIndex
                    return .redraw
                }
                if plCursor == realIndex {
                    return handle(.enter)
                }
                plCursor = realIndex
                return .redraw
            }
            return .none
        }
    }

    /// `m` on the rail: marks or unmarks the highlighted playlist by the ID
    /// the rail read for it (its persistent ID on MusicTUI's data, SpanDAC's
    /// id on SpanDAC data), recorded with the source of the rail it is on. A
    /// row with no ID says so and marks nothing. In the tracks pane, or on a
    /// rail with nothing highlighted, `m` does nothing.
    private func toggleMarkUnderCursor() -> SceneAction {
        guard focus == .playlists, let source = railSource else { return .none }
        let name: String
        let id: String?
        if source == .bridge {
            guard let row = currentBridgeRow() else { return .none }
            name = row.title
            id = row.id.isEmpty ? nil : row.id
        } else {
            guard playlists.indices.contains(plCursor), visibleIndices().contains(plCursor) else { return .none }
            name = playlists[plCursor]
            id = musicAppPlaylistID(at: plCursor)
        }
        guard let id else {
            status.post(playlistUnmarkableLine(name), error: true)
            return .redraw
        }
        marks.toggle(.playlist(id: id, name: name), source: source)
        status.post(markedCountLine(marks.count))
        return .redraw
    }

    /// The marked set as one queue (`playMarkedSet`).
    private func playMarks(shuffle: Bool) {
        let makeProvider = self.makeProvider
        playMarkedSet(marks.snapshot, shuffle: shuffle, backend: backend, appQueue: appQueue, routing: routing,
                      actions: actions, status: status, spanDACData: { makeProvider() != nil },
                      readers: markedSetReaders,
                      spanDAC: MarkedSetSpanDAC(makeProvider: makeProvider, handoff: handoff, sleep: warmUpSleep))
    }

    /// The Music.app rail row `index`'s playlist persistent ID, or nil when
    /// none was read for it.
    private func musicAppPlaylistID(at index: Int) -> String? {
        playlistIDs.indices.contains(index) ? playlistIDs[index] : nil
    }

    /// Whether the rail row with playlist ID `id` shows the mark: marked, on a
    /// rail from the source the marks were made on. A row with no ID never does.
    private func showsMark(_ id: String?, _ marked: (items: [MarkedItem], source: ListSource?)) -> Bool {
        guard let id, marked.source != nil, marked.source == railSource else { return false }
        return marked.items.contains(.playlist(id: id, name: ""))
    }

    // MARK: playback (user-initiated; brief inline stall acceptable)

    /// Keeps the tracks pane's cursor and scroll inside the current rows.
    private func clampBridgeTracksCursor() {
        trCursor = min(max(0, trCursor), max(0, bridgeTracksRows.count - 1))
        trScroll = min(max(0, trScroll), trCursor)
    }

    /// Closes the tracks pane and forgets its playlist, back to the rail. The
    /// same teardown `←` does, plus the pane's rows, because the playlist they
    /// belonged to is no longer in the list.
    private func closeBridgeDrillIn() {
        bridgeTracksFeed?.reset()
        bridgeTracksFeed = nil
        bridgeTracksRows = []
        bridgeTracksListRev = nil
        bridgeTracksSkippedNotInLibrary = 0
        bridgeTracksDone = false
        bridgeTracksTotal = nil
        bridgeTracksFailure = nil
        bridgeTracksWarming = false
        bridgeTracksPlaylistID = nil
        bridgeTracksPlaylistName = nil
        trCursor = 0; trScroll = 0
        focus = .playlists
    }

    /// C3 item 2: drills into the playlist under the rail cursor. Resets the
    /// old tracks feed (its own epoch drops anything already in flight from
    /// it) and builds a brand-new one bound to THIS playlist's id — every
    /// open re-reads live (D2), even a second drill-in of the same playlist.
    private func drillBridgePlaylist() {
        guard let row = currentBridgeRow() else { return }
        invalidateBridgePreview()
        let pid = row.id
        focus = .tracks
        trCursor = 0; trScroll = 0
        bridgeTracksFeed?.reset()
        bridgeTracksRows = []
        bridgeTracksListRev = nil
        bridgeTracksSkippedNotInLibrary = 0
        bridgeTracksDone = false
        bridgeTracksTotal = nil
        bridgeTracksFailure = nil
        bridgeTracksWarming = false
        bridgeTracksPlaylistID = pid
        bridgeTracksPlaylistName = row.title
        let sleep = warmUpSleep
        let feed = BridgeListFeed<MusicRow>(
            fetch: { [weak self] cursor, limit in
                guard let self, let provider = self.makeProvider() else {
                    throw MusicProviderError.unavailable("\(companionName) is not the selected output")
                }
                return try provider.playlistTracks(playlistID: pid, cursor: cursor, limit: limit)
            },
            map: { $0 },
            sleep: sleep,
            limit: Self.bridgeTracksPageLimit,
            reasksStale: true)
        bridgeTracksFeed = feed
        feed.start()
    }

    /// C3 item 6. Plays a Bridge playlist by exact ids, with no join.
    /// `rows`/`skippedVideos` are the rows already on screen (both non-nil
    /// together, or both nil for a fresh read — D2/item 4).
    ///
    /// `startRequired` (Addendum U): true only for Enter on a specific track
    /// row (`startAt` came from `trCursor`, a row the person was looking at);
    /// false for `p`/`s`, which always start the whole playlist at row 1
    /// regardless of where the cursor happens to be.
    private func playBridgePlaylist(playlistID: String, name: String, shuffle: Bool, startAt: Int,
                                    startRequired: Bool, rows: [MusicRow]?, skippedVideos: Int?,
                                    skippedNotInLibrary: Int = 0, listRev: String? = nil) {
        invalidateBridgePreview()
        let makeProvider = self.makeProvider
        let routing = self.routing
        let status = self.status
        let warmUpSleep = self.warmUpSleep
        let handoff = self.handoff
        let epoch = railEpoch   // rule 10: this action's own epoch, captured now
        // C-EPOCH: stamped at the keypress; a switch that commits while the
        // playlist is read plays nothing.
        let stamp = routing.stamp
        actions.run("Play") { [self] in
            do {
                guard let provider = makeProvider() else {
                    throw ActionError(message: LibraryProvenance.musicAppSelectedBridgeList)
                }
                let budget = WarmUpBudget()
                let onWarming: (TimeInterval) -> Void = { _ in
                    status.post("Preparing your library \u{2014} '\(name)' will play when it's ready\u{2026}")
                }

                // A SpanDAC that plays containers whole is sent the playlist's id (and
                // the start row, when one was picked) with the playlist's `list_rev`:
                // the rev that came with the rows on screen, else `slice.listRev`
                // (no row read at all, not even a one-row page). See `planLibraryPlay`.
                var finalSkipped = skippedVideos ?? 0
                // Songs SpanDAC left out of a FRESH walk because they are not in the
                // library (2026-11-07). A play of rows already on screen reports
                // it from SpanDAC's own reply instead (`slice.playLibrary`).
                // The rows already on screen carry the count they were read with.
                var finalNotInLibrary = skippedVideos == nil ? 0 : skippedNotInLibrary
                let planned = try planLibraryPlay(
                    routing: routing, stamp: stamp, provider: provider,
                    rows: skippedVideos == nil ? nil : rows, listRev: listRev,
                    startAt: startAt, startRequired: startRequired, shuffle: shuffle,
                    emptyMessage: "'\(name)' has no songs \(companionName) can play.",
                    readRevision: {
                        try retryingWhileWarming(budget: budget, onWarming: onWarming, sleep: warmUpSleep) {
                            try provider.listRev(kind: .playlist, id: playlistID)
                        }
                    },
                    readRows: {
                        // F4/C4: the FRESH whole-playlist play walk only — the one
                        // path that reads for a `p`/`s` with no cached rows —
                        // hints Bridge with `for_queue` so an over-bound playlist
                        // is refused on page 1 rather than after a full walk.
                        let read = try self.walkPlaylistForQueue(
                            provider: provider, playlistID: playlistID, epoch: epoch,
                            budget: budget, onWarming: onWarming, sleep: warmUpSleep)
                        finalSkipped = read.skippedVideos
                        finalNotInLibrary = read.skippedNotInLibrary
                        return (read.rows, read.listRev)
                    })
                let plan = planned.plan
                let finalRows = planned.rows
                let sent = finalRows.map { bridgeQueueRows($0, shuffle: shuffle, startAt: startAt) }
                let ids = sent?.map(\.id)

                // Addendum U: set only on the attempt that actually succeeds.
                var skippedUnavailable = 0
                // Songs the OUTPUT SpanDAC left out of the id list because ITS library
                // does not hold them (a phone's lacks playlist-only songs the Mac's
                // has): `skipped_not_in_library` on the queue reply (2026-11-11).
                var outputNotInLibrary = 0
                // Entries the OUTPUT dropped as repeats of an earlier id or an equal
                // title (`skipped_repeated`, 2026-11-12): only the device knows which
                // copy it can play, so every row is sent and the device keeps the first
                // that survives.
                var outputRepeated = 0
                // Set when the output accepted the queue and the status read after it
                // failed: the play started, unconfirmed (never an error, never replayed).
                var unconfirmedPlay = false
                var handedOff: HandoffPlayReport?
                var wholeResult: SpanDACPlayResult?
                var wholeSerial: Int?
                _ = try retryingWhileWarming(budget: budget, onWarming: onWarming, sleep: warmUpSleep) {
                    // A SpanDAC output plays the ids on THAT output's client;
                    // the MusicTUI output hands the rows to the hand-off.
                    try routing.perform(.playlistPlay, expecting: stamp, origin: .spandacLibrary, musicApp: { path in
                        guard path == .handoff else { throw ActionError(message: pickASpanDACOutput) }
                        guard let finalRows else { throw ActionError(message: sourceChangedNothingPlayed) }
                        // The count rides in the report BEFORE the hand-off starts, so
                        // the line it posts, its unconfirmed warning and a late
                        // confirmation's restored line all lead with it.
                        handedOff = try playThroughHandoff(handoff, rows: finalRows, startAt: startAt,
                                                           startRequired: startRequired,
                                                           shuffle: shuffle, title: name,
                                                           skippedNotInLibrary: finalNotInLibrary)
                    }, source: { client in
                        if case .whole(let start, let rev) = plan {
                            let result = try spanDACOutputPlayer(client).playLibrary(
                                kind: .playlist, id: playlistID, start: start, listRev: rev, shuffle: shuffle)
                            wholeResult = result
                            wholeSerial = routing.recordSpanDACPlay(finalRows ?? [], token: result.queueToken,
                                                                    listRev: rev, sentOrderUnreliable: shuffle)
                            return
                        }
                        guard let ids, let sent else { throw ActionError(message: sourceChangedNothingPlayed) }
                        // This playlist play, and only this one, asks the output to leave
                        // out songs its library does not hold, and to play a repeated song
                        // once, instead of refusing the whole queue. Every id is still sent
                        // and recorded for Up Next: SpanDAC numbers its `row` / `next_rows`
                        // by the request.
                        let played = try spanDACOutputPlayer(client).playRetainingToken(
                            ids: ids, startRequired: startRequired, skipNotInLibrary: true, skipRepeated: true)
                        skippedUnavailable = played.skippedUnavailable
                        outputNotInLibrary = played.skippedNotInLibrary
                        outputRepeated = played.skippedRepeated
                        unconfirmedPlay = played.statusUnconfirmed != nil
                        // Every sent row is kept (SpanDAC's indices are the request's), but
                        // when the output left songs out, the sent order is not the player's:
                        // recorded as an order the sent rows cannot stand in for, so a status
                        // without `next_rows` (and a play whose status read failed has only
                        // such later ones) lists no skipped song as queued, only what a
                        // status names.
                        let outputSkipped = played.skippedUnavailable + played.skippedNotInLibrary
                            + played.skippedRepeated > 0
                        routing.recordSpanDACPlay(sent, token: played.queueToken, sentOrderUnreliable: outputSkipped)
                    }, unaffected: {})
                }
                if let handedOff {
                    status.post(LibraryProvenance.playingOnMusicTUI(name, report: handedOff),
                                untilStateChange: handedOff.saysAnything)
                    return
                }
                if let wholeResult {
                    // Nothing was cached, so no rows were recorded: read them after the
                    // play, off this action, so Up Next has a list to index. The
                    // playlist is cached SpanDAC-side for a minute, so this is cheap.
                    if finalRows == nil, let wholeSerial {
                        fillUpNextRowsInBackground(routing: routing, serial: wholeSerial, token: wholeResult.queueToken) { stillNeeded in
                            let read = try self.walkPlaylistForQueue(
                                provider: provider, playlistID: playlistID, epoch: epoch,
                                budget: WarmUpBudget(), onWarming: { _ in }, sleep: warmUpSleep,
                                proceed: stillNeeded)
                            return (read.rows, read.listRev)
                        }
                    }
                    status.post(bridgeWholePlayMessage(name: name, result: wholeResult),
                                untilStateChange: bridgeWholePlayNeedsAttention(wholeResult))
                    return
                }
                // Songs skipped as unavailable, or videos skipped, will not
                // play: the sentence saying so stays until the next change.
                // The read's own count and the output's are different songs (the
                // read's were never sent), and what the output dropped was sent but did not
                // play, so it leaves the played count and never the total.
                let notInLibrary = finalNotInLibrary + outputNotInLibrary
                if unconfirmedPlay {
                    status.post(bridgePlaylistPlayUnconfirmedMessage(
                                    name: name, skippedVideos: finalSkipped, skippedUnavailable: skippedUnavailable,
                                    skippedNotInLibrary: notInLibrary, skippedRepeated: outputRepeated),
                                untilStateChange: true)
                    return
                }
                // The repeats the output dropped were sent too: out of the played count,
                // never the total, and said in the line's protected lead.
                status.post(bridgePlaylistPlayMessage(name: name, queued: ids?.count ?? 0,
                                                       skippedVideos: finalSkipped,
                                                       skippedUnavailable: skippedUnavailable,
                                                       skippedNotInLibrary: notInLibrary,
                                                       skippedByOutput: outputNotInLibrary,
                                                       skippedRepeated: outputRepeated,
                                                       startAt: startAt, shuffle: shuffle),
                            untilStateChange: skippedUnavailable > 0 || finalSkipped > 0 || notInLibrary > 0
                                || outputRepeated > 0)
            } catch let e as MusicProviderError {
                // Bridge's own words reach the footer — the over-100 bound,
                // the repeated-title refusal, and every other refusal alike.
                throw ActionError(message: e.errorDescription ?? "\(companionShortName) couldn't play that.")
            }
        }
    }

    /// Walks a playlist's pages for a play (`for_queue`), and posts what was read to
    /// the preview inbox (D2): the pane shows what was queued. The pages of one read
    /// carry one `list_rev`; two that differ are two lists, so none is claimed.
    /// `proceed`, for a background fill, is asked before each request and once more
    /// after the last page; when it says no the walk fails (nothing is posted) and
    /// the fill is dropped.
    private func walkPlaylistForQueue(provider: MusicDataProvider, playlistID: String, epoch: Int,
                                      budget: WarmUpBudget, onWarming: @escaping (TimeInterval) -> Void,
                                      sleep: @escaping (TimeInterval) -> Void,
                                      proceed: (() -> Bool)? = nil) throws
        -> (rows: [MusicRow], skippedVideos: Int, skippedNotInLibrary: Int, listRev: String?) {
        var collected: [MusicRow] = []
        var lastSkipped = 0
        var lastNotInLibrary = 0
        var walkedRev: String?
        var firstPage = true
        let walkError = walkLibraryPages(
            fetch: { c, l in
                // A background fill asks before EVERY request (each page, each warming
                // retry): a play that was replaced stops costing the wire anything.
                if let proceed, !proceed() { throw UpNextFillStopped() }
                return try provider.playlistTracksForQueue(playlistID: playlistID, cursor: c, limit: l) },
            limit: Self.bridgeTracksPageLimit,
            onPage: { page in
                collected.append(contentsOf: page.rows)
                lastSkipped = page.skippedVideos
                lastNotInLibrary = page.skippedNotInLibrary
                if firstPage { walkedRev = page.listRev; firstPage = false }
                else if page.listRev != walkedRev { walkedRev = nil }
                return true
            },
            onRestart: { collected = []; lastSkipped = 0; lastNotInLibrary = 0; walkedRev = nil; firstPage = true },
            onWarming: onWarming, sleep: sleep, budget: budget)
        if let walkError {
            throw ActionError(message: walkError.errorDescription ?? "Couldn't read that playlist from your library.")
        }
        // The last page has no next fetch to stop at: ask once more, so a fill whose
        // play was replaced while that page was in flight posts nothing.
        if let proceed, !proceed() { throw UpNextFillStopped() }
        previewInboxLock.lock()
        bridgePreviewInbox.append(
            (playlistID, epoch, .success(rows: collected, total: collected.count, skippedVideos: lastSkipped)))
        previewInboxLock.unlock()
        return (collected, lastSkipped, lastNotInLibrary, walkedRev)
    }

    /// The playlist under the rail cursor, in Bridge's own indexing. `nil`
    /// when the list is empty, AND when `plCursor` is not currently a
    /// VISIBLE (filtered) row.
    ///
    /// A bounds check alone isn't enough: `reclampBridgeCursorToFilter()`
    /// falls back to `vis.first ?? 0` when the active filter matches
    /// NOTHING (or hasn't matched anything YET, mid-walk, before a later
    /// page appends the first match) — that `0` is bounds-valid but HIDDEN
    /// by the filter. Every caller here already guards the optional
    /// (`p`/`s`/drill-in no-op on nil, the hero/preview render nothing), so
    /// making this the single membership check, rather than trusting
    /// `plCursor` to already be correct, is what stops a zero-match filter
    /// from silently showing, previewing, drilling into or playing a row
    /// the rail isn't even rendering (Codex's review, 971b9659).
    private func currentBridgeRow() -> MusicRow? {
        guard plCursor >= 0, plCursor < bridgePlaylistRows.count else { return nil }
        guard bridgeVisibleIndices().contains(plCursor) else { return nil }
        return bridgePlaylistRows[plCursor]
    }

    private func playTrack(_ trackIndex: Int) {
        // App-owned queue (see AppQueue.swift). macOS 26.x broke `play track N of
        // playlist X`, so instead of leaning on Music's queue we hold the playlist
        // ourselves: fetch its tracks, register the queue at position N, and play
        // that one track. The poller advances when it stops at end (Music Autoplay
        // must be off), and next/prev/Enter navigate our list — full up/down. On the
        // action queue so the bulk track fetch never freezes the UI and failures
        // surface as a toast instead of a silent dead Enter.
        let name = playlists[plCursor]
        let pos = trackIndex + 1
        let store = self.appQueue
        let backend = self.backend
        let makeProvider = self.makeProvider
        let stamp = routing.stamp
        actions.run("Play") { [routing] in
            // C3 item 7 / Codex before-push (reorder, ruled): checked FIRST,
            // before any AppleScript read — a residual race (the data source
            // switched between the keypress's own provenance check and this
            // action finally running on the action queue) must refuse without
            // running `fetchPlaylistTracks`'s AppleScript, not just before
            // resolving by name; so must a blocked stored output (C-REPAIR).
            // Still read live, at execution time.
            try refuseOpenDataPlayBeforeReading(.playlistPlay, routing: routing, spanDACData: makeProvider() != nil)
            let tracks = fetchPlaylistTracks(backend: backend, playlist: name)
            try require(!tracks.isEmpty, "Couldn't load tracks for '\(name)'.")
            try require(pos >= 1 && pos <= tracks.count, "Track \(pos) is out of range.")
            // The coordinator decides again, inside its lock and against the
            // keypress's stamp: a row from MusicTUI's own data plays only
            // while MusicTUI's own data is still the source.
            try routing.perform(.playlistPlay, expecting: stamp, origin: .openData(resultNumber: nil),
                musicApp: { path in
                    guard path == .shipped else { throw ActionError(message: pickASpanDACOutput) }
                    store.set(AppQueue(playlistName: name, tracks: tracks, currentIndex: pos))
                    try require(playRequestedQueueTrack(backend: backend, appQueue: store, playlist: name,
                                                        position: pos, title: tracks[pos - 1].name),
                                "Couldn't play '\(name)'.")
                },
                source: { _ in throw ActionError(message: LibraryProvenance.bridgeSelectedMusicAppList) },
                unaffected: {})
        }
    }
    private func playPlaylist(shuffle: Bool) {
        let esc = escapeAppleScriptString(playlists[plCursor])
        let name = playlists[plCursor]
        let makeProvider = self.makeProvider
        let store = self.appQueue
        let stamp = routing.stamp
        actions.run("Play") { [routing] in
            // C3 item 7: same residual-race refusal as playTrack above.
            try refuseOpenDataPlayBeforeReading(.playlistPlay, routing: routing, spanDACData: makeProvider() != nil)
            try routing.perform(.playlistPlay, expecting: stamp, origin: .openData(resultNumber: nil),
                musicApp: { path in
                    guard path == .shipped else { throw ActionError(message: pickASpanDACOutput) }
                    // Whole-playlist play uses Music's native (gapless) queue —
                    // relinquish the app-owned queue so the poller reads
                    // Music's context again. Inside the branch, so a refused
                    // play leaves the queue as it was.
                    store.clear()
                    try require((try? self.backend.runMusicBlocking("set shuffle enabled to \(shuffle)")) != nil,
                                "Couldn't set shuffle for '\(name)'.")
                    try require((try? self.backend.runMusicBlocking("play playlist \"\(esc)\"")) != nil,
                                "Couldn't play '\(name)'.")
                },
                source: { _ in throw ActionError(message: LibraryProvenance.bridgeSelectedMusicAppList) },
                unaffected: {})
        }
    }

    // MARK: render helpers (relocated from runPlaylistBrowser, region-relative)

    private func renderRail(_ z: PlaylistZones, into out: inout String, bodyTop: Int, bodyBottom: Int) {
        let listY = bodyTop + 2
        let maxVisible = max(1, bodyBottom - listY)
        let vis = visibleIndices()
        if vis.isEmpty {
            out += ANSICode.moveTo(row: listY, col: z.railX) + "\(ANSICode.dim)(no matches)\(ANSICode.reset)"
            return
        }
        let pos = vis.firstIndex(of: plCursor) ?? 0
        if pos < plScroll { plScroll = pos }
        if pos >= plScroll + maxVisible { plScroll = pos - maxVisible + 1 }
        let end = min(vis.count, plScroll + maxVisible)
        if end > plScroll {
            let maxCol = lastRenderedFrame?.width ?? (z.railX + z.railWidth - 1)
            let colEnd = min(maxCol, z.railX + z.railWidth - 1)
            let rowEnd = min(bodyBottom, listY + (end - plScroll) - 1)
            if listY <= rowEnd && z.railX <= colEnd {
                lastRailHit = ListHitRegion(rowStart: listY, rowEnd: rowEnd,
                                            colStart: z.railX, colEnd: colEnd,
                                            scrollOffset: plScroll, itemCount: vis.count)
            }
        }
        let nameWidth = z.railWidth - 2 - metaCol - 1
        let marked = marks.snapshot
        for p in plScroll..<end {
            let i = vis[p]
            let row = listY + (p - plScroll)
            out += ANSICode.moveTo(row: row, col: z.railX)
            let m = meta[i]
            let display = markedRowLabel(m.name, marked: showsMark(musicAppPlaylistID(at: i), marked))
            let nm = railName(display, nameWidth: max(1, nameWidth))
            let metaCell: String
            if !m.loaded {
                metaCell = "\(ANSICode.dim)\(String(repeating: " ", count: metaCol - 1))\u{00B7}\(ANSICode.reset)"
            } else if let (text, color) = badgeText(m) {
                let padded = String(repeating: " ", count: max(0, metaCol - text.count)) + text
                metaCell = "\(color)\(padded)\(ANSICode.reset)"
            } else {
                let c = "\(m.trackCount ?? 0)"
                let padded = String(repeating: " ", count: max(0, metaCol - c.count)) + c
                metaCell = "\(ANSICode.dim)\(padded)\(ANSICode.reset)"
            }
            let padName = nm + String(repeating: " ", count: max(0, nameWidth - nm.count))
            if i == plCursor {
                // One selection language across the shell: inverse-video when
                // this zone has focus (matches Up Next), dim bar otherwise.
                if focus == .playlists {
                    out += "\u{258C} \(ANSICode.inverse)\(padName)\(ANSICode.reset) \(metaCell)"
                } else {
                    out += "\(ANSICode.dim)\u{258C}\(ANSICode.reset) \(ANSICode.brightWhite)\(padName)\(ANSICode.reset) \(metaCell)"
                }
            } else {
                out += "  \(ANSICode.white)\(padName)\(ANSICode.reset) \(metaCell)"
            }
        }
    }

    /// The store cover key the CURRENT view's hero draws, or nil, mirroring
    /// `render`'s branches: the Bridge hero's installed SpanDAC cover, else the
    /// Music.app hero's artMap entry, never while an empty, failed or loading
    /// rail is shown instead.
    private func wantedHeroCoverKey() -> String? {
        switch railSource {
        case .bridge?:
            return bridgeHeroCoverTarget().flatMap { libraryCovers?.cover(for: $0) }?.key
        case .musicApp?:
            guard !playlists.isEmpty, plCursor >= 0, plCursor < meta.count else { return nil }
            return musicAppArtEntry(title: meta[plCursor].name)?.id
        case nil:
            return nil
        }
    }

    private func drainLocalCoverQueue() {
        while true {
            inboxLock.lock()
            guard let job = localCoverPending else {
                localCoverWorkerRunning = false
                inboxLock.unlock()
                return
            }
            localCoverPending = nil
            let epochMatch = (job.epoch == localCoverCurrentEpoch)
            let restCovered = localCoverRESTKeys.contains(job.key)
            inboxLock.unlock()
            guard epochMatch, !restCovered else {
                // Epoch changed or REST artwork landed before this extraction started:
                // skip Music.app completely (and clear in-flight if same epoch).
                if epochMatch {
                    inboxLock.lock()
                    localCoverInbox.append((job.epoch, job.key, .missing))
                    inboxLock.unlock()
                }
                continue
            }
            let result = job.load(job.name)
            inboxLock.lock()
            if job.epoch == localCoverCurrentEpoch {
                localCoverInbox.append((job.epoch, job.key, result))
            }
            inboxLock.unlock()
        }
    }

    private func musicAppArtEntry(title: String) -> (id: String, url: String)? {
        let key = title.lowercased().trimmingCharacters(in: .whitespaces)
        if let rest = artMap[key] { return rest }
        if case .found(let id, let url) = localCoverState[key] { return (id, url) }
        return nil
    }

    private func renderHero(_ z: PlaylistZones, into out: inout String, bodyTop: Int, bodyBottom: Int,
                            cellW: Double, cellH: Double) {
        var y = bodyTop
        let m = meta[plCursor]
        let title = m.name
        out += ANSICode.moveTo(row: y, col: z.heroX)
        out += "\(ANSICode.bold)\(ANSICode.brightWhite)\(truncText(title, to: z.heroWidth))\(ANSICode.reset)"
        y += 1
        out += ANSICode.moveTo(row: y, col: z.heroX)
        if m.loaded, let c = m.trackCount {
            let dur = m.durationSec.map { " \u{00B7} " + formatPlaylistDuration($0) } ?? ""
            out += "\(ANSICode.dim)\(c) tracks\(dur)\(ANSICode.reset)"
        }
        y += 2
        // Fill the hero pane, square: the full hero width and every row left
        // after the art (4 reserved below — blank, then badge+blank or a
        // single spacer, then hint). kittySquareRect derives the actual
        // square placement from whichever of gw/gh binds tighter, so this is
        // no longer capped to the Now tab's old 44x22.
        let gw = z.heroWidth
        let gh = max(0, bodyBottom - y - 4)
        artwork.dropDemand()   // the ask below, if this view has a store cover, re-sets it
        var artBlock: ArtBlock? = nil
        if let entry = musicAppArtEntry(title: title) {
            artBlock = artwork.block(key: entry.id,
                                     url: ArtworkStore.resolveURL(entry.url, width: 300, height: 300),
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
            // Square-equivalent rect, in pixels for the measured cell size:
            // see LibraryScene — kitty stretches, chafa fits.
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
            // and `.lines`, so the badge/hint lines below don't shift
            // depending on which art path rendered.
            let gradient = gradientBlock(name: m.name, width: pc, height: pr)
            for (i, line) in gradient.enumerated() {
                out += ANSICode.moveTo(row: y + i, col: z.heroX) + line
            }
            y += pr
        }
        y += 1
        if let (text, c) = badgeText(m) {
            out += ANSICode.moveTo(row: y, col: z.heroX) + "\(c)\(text)\(ANSICode.reset)"
            y += 2
        } else { y += 1 }
        out += ANSICode.moveTo(row: y, col: z.heroX)
        out += "\(ANSICode.lime)[Enter]\(ANSICode.reset) Browse   \(ANSICode.lime)[P]\(ANSICode.reset) Play   \(ANSICode.lime)[S]\(ANSICode.reset) Shuffle   \(ANSICode.lime)[/]\(ANSICode.reset) Filter"
    }

    private func renderPreview(_ z: PlaylistZones, into out: inout String, bodyTop: Int, bodyBottom: Int) {
        guard z.mode == .three, let rx = z.rightX else { return }
        var y = bodyTop
        out += ANSICode.moveTo(row: y, col: rx) + "\(ANSICode.cyan)Preview\(ANSICode.reset)"; y += 1
        out += ANSICode.moveTo(row: y, col: rx) + "\(ANSICode.dim)\(String(repeating: "\u{2500}", count: min(z.rightWidth, 18)))\(ANSICode.reset)"; y += 1
        if let lines = previewLines[plCursor] {
            if lines.isEmpty {
                out += ANSICode.moveTo(row: y, col: rx) + "\(ANSICode.dim)(empty)\(ANSICode.reset)"
            } else {
                let maxLines = max(1, bodyBottom - y + 1)
                for (i, line) in lines.prefix(maxLines).enumerated() {
                    out += ANSICode.moveTo(row: y, col: rx)
                    let idx = String(format: "%02d", i + 1)
                    out += "\(ANSICode.dim)\(idx)\(ANSICode.reset)  \(truncText(line, to: max(2, z.rightWidth - 4)))"
                    y += 1
                }
            }
        } else {
            out += ANSICode.moveTo(row: y, col: rx) + "\(ANSICode.dim)Loading preview\u{2026}\(ANSICode.reset)"
        }
    }

    private func renderTrackList(_ z: PlaylistZones, into out: inout String, bodyTop: Int, bodyBottom: Int) {
        guard z.mode == .three, let rx = z.rightX else { return }
        var y = bodyTop
        let tracks = fullCache[plCursor]?.tracks ?? []
        out += ANSICode.moveTo(row: y, col: rx) + "\(ANSICode.cyan)Tracks\(ANSICode.reset) \(ANSICode.dim)\(tracks.count)\(ANSICode.reset)"; y += 1
        out += ANSICode.moveTo(row: y, col: rx) + "\(ANSICode.dim)\(String(repeating: "\u{2500}", count: min(z.rightWidth, 18)))\(ANSICode.reset)"; y += 1
        if fullCache[plCursor] == nil {
            out += ANSICode.moveTo(row: y, col: rx) + "\(ANSICode.dim)Loading\u{2026}\(ANSICode.reset)"
            return
        }
        let maxVis = max(1, bodyBottom - y)
        if trCursor < trScroll { trScroll = trCursor }
        if trCursor >= trScroll + maxVis { trScroll = trCursor - maxVis + 1 }
        let end = min(tracks.count, trScroll + maxVis)
        if end > trScroll {
            let maxCol = lastRenderedFrame?.width ?? (rx + z.rightWidth - 1)
            let colEnd = min(maxCol, rx + z.rightWidth - 1)
            let rowEnd = min(bodyBottom, y + (end - trScroll) - 1)
            if y <= rowEnd && rx <= colEnd {
                lastTracksHit = ListHitRegion(rowStart: y, rowEnd: rowEnd,
                                              colStart: rx, colEnd: colEnd,
                                              scrollOffset: trScroll, itemCount: tracks.count)
            }
        }
        for i in trScroll..<end {
            out += ANSICode.moveTo(row: y, col: rx)
            let idx = String(format: "%02d", i + 1)
            let text = truncText(tracks[i], to: max(2, z.rightWidth - 4))
            if i == trCursor {
                out += "\(ANSICode.inverse)\(idx)  \(text)\(ANSICode.reset)"
            } else {
                out += "\(ANSICode.dim)\(idx)\(ANSICode.reset)  \(text)"
            }
            y += 1
        }
    }

    // MARK: - C2/C3: Bridge rendering

    /// The playlist under the cursor, in Bridge's own indexing. `nil` when
    /// the list is empty — `renderBridgeHero` skips the hero entirely rather
    /// than indexing an empty array, unlike Music.app's `meta[plCursor]`
    /// (which is never reached empty — see `render()`'s guard).
    private func renderBridge(_ z: PlaylistZones, into out: inout String, bodyTop: Int, bodyBottom: Int,
                              cellW: Double, cellH: Double) {
        renderBridgeRail(z, into: &out, bodyTop: bodyTop, bodyBottom: bodyBottom)
        renderBridgeHero(z, into: &out, bodyTop: bodyTop, bodyBottom: bodyBottom, cellW: cellW, cellH: cellH)
        if focus == .tracks {
            renderBridgeTrackList(z, into: &out, bodyTop: bodyTop, bodyBottom: bodyBottom)
        } else {
            renderBridgeRightPane(z, into: &out, bodyTop: bodyTop, bodyBottom: bodyBottom)
        }
    }

    private func renderBridgeRail(_ z: PlaylistZones, into out: inout String, bodyTop: Int, bodyBottom: Int) {
        // The header, dim, at bodyTop + 1 — bodyTop itself stays reserved for
        // the filter-box overlay, exactly as Music.app's rail leaves it blank
        // today (`listY = bodyTop + 2` there too).
        out += ANSICode.moveTo(row: bodyTop + 1, col: z.railX)
        let header = bridgeDone
            ? "Playlists \u{2014} \(companionShortName) library (\(groupedCount(bridgePlaylistHeaderCount(shown: bridgePlaylistRows.count, wireTotal: bridgeTotal))))"
            : "Playlists \u{2014} \(companionShortName) library"
        out += "\(ANSICode.dim)\(truncText(header, to: z.railWidth))\(ANSICode.reset)"

        let listY = bodyTop + 2
        let bodyHeight = bodyBottom - bodyTop + 1
        let showNote = bodyHeight >= 8
        let listBottom = showNote ? bodyBottom - 2 : bodyBottom
        let maxVisible = max(1, listBottom - listY + 1)
        let vis = bridgeVisibleIndices()

        if vis.isEmpty {
            // D9's empty-state order: a failure, then warming, then loading,
            // then genuinely empty.
            let msg: String
            if let failure = bridgeFailure {
                msg = "\(failure) - press r to retry"
            } else if bridgeWarming {
                msg = "Preparing your library\u{2026}"
            } else if !bridgeDone {
                msg = "Loading playlists\u{2026}"
            } else {
                msg = "(no playlists)"
            }
            out += ANSICode.moveTo(row: listY, col: z.railX) + "\(ANSICode.dim)\(msg)\(ANSICode.reset)"
        } else {
            let pos = vis.firstIndex(of: plCursor) ?? 0
            if pos < plScroll { plScroll = pos }
            if pos >= plScroll + maxVisible { plScroll = pos - maxVisible + 1 }
            let end = min(vis.count, plScroll + maxVisible)
            if end > plScroll {
                let maxCol = lastRenderedFrame?.width ?? (z.railX + z.railWidth - 1)
                let colEnd = min(maxCol, z.railX + z.railWidth - 1)
                let rowEnd = min(listBottom, listY + (end - plScroll) - 1)
                if listY <= rowEnd && z.railX <= colEnd {
                    lastRailHit = ListHitRegion(rowStart: listY, rowEnd: rowEnd,
                                                colStart: z.railX, colEnd: colEnd,
                                                scrollOffset: plScroll, itemCount: vis.count)
                }
            }
            let nameWidth = z.railWidth - 2 - metaCol - 1
            let marked = marks.snapshot
            for p in plScroll..<end {
                let i = vis[p]
                let row = listY + (p - plScroll)
                out += ANSICode.moveTo(row: row, col: z.railX)
                let r = bridgePlaylistRows[i]
                let nm = railName(markedRowLabel(r.title, marked: showsMark(r.id.isEmpty ? nil : r.id, marked)),
                                  nameWidth: max(1, nameWidth))
                // No "·" loading dot and no badge (D1: MusicKit gives no
                // smart flag). C3: the count, once a preview/drill-in/play
                // has read this playlist — "The rail count: N (songs)" (D11).
                let metaCell: String
                if let count = trackCounts[r.id] {
                    let c = "\(count)"
                    let padded = String(repeating: " ", count: max(0, metaCol - c.count)) + c
                    metaCell = "\(ANSICode.dim)\(padded)\(ANSICode.reset)"
                } else {
                    metaCell = "\(ANSICode.dim)\(String(repeating: " ", count: metaCol))\(ANSICode.reset)"
                }
                let padName = nm + String(repeating: " ", count: max(0, nameWidth - nm.count))
                if i == plCursor {
                    if focus == .playlists {
                        out += "\u{258C} \(ANSICode.inverse)\(padName)\(ANSICode.reset) \(metaCell)"
                    } else {
                        out += "\(ANSICode.dim)\u{258C}\(ANSICode.reset) \(ANSICode.brightWhite)\(padName)\(ANSICode.reset) \(metaCell)"
                    }
                } else {
                    out += "  \(ANSICode.white)\(padName)\(ANSICode.reset) \(metaCell)"
                }
            }
        }

        if showNote {
            renderBridgeMissingNote(z, into: &out, bodyBottom: bodyBottom)
        }
    }

    /// Word-wraps `Self.bridgeMissingNote` into at most two lines at the
    /// rail's width, truncating the last with an ellipsis if it still
    /// doesn't fit (D8).
    private func renderBridgeMissingNote(_ z: PlaylistZones, into out: inout String, bodyBottom: Int) {
        let lines = wordWrap(Self.bridgeMissingNote, width: z.railWidth, maxLines: 2)
        let startRow = bodyBottom - lines.count + 1
        for (i, line) in lines.enumerated() {
            out += ANSICode.moveTo(row: startRow + i, col: z.railX) + "\(ANSICode.dim)\(line)\(ANSICode.reset)"
        }
    }

    private func renderBridgeHero(_ z: PlaylistZones, into out: inout String, bodyTop: Int, bodyBottom: Int,
                                  cellW: Double, cellH: Double) {
        guard let row = currentBridgeRow() else { return }
        var y = bodyTop
        out += ANSICode.moveTo(row: y, col: z.heroX)
        out += "\(ANSICode.bold)\(ANSICode.brightWhite)\(truncText(row.title, to: z.heroWidth))\(ANSICode.reset)"
        y += 1
        out += ANSICode.moveTo(row: y, col: z.heroX)
        // "N tracks[ · V videos skipped]" (D11) — blank until a preview, a
        // drill-in or a play has read this playlist (C3).
        if let total = trackCounts[row.id] {
            let skipped = skippedVideoCounts[row.id] ?? 0
            out += "\(ANSICode.dim)\(total) tracks\(skippedVideosSuffix(skipped))\(ANSICode.reset)"
        }
        y += 2
        let gw = z.heroWidth
        let gh = max(0, bodyBottom - y - 4)
        // SpanDAC's installed cover when the fetcher has one for this row, else
        // the gradient (the shared ladder draws either at the same square rect
        // Music.app's hero uses). No artMap lookup: that is Music.app's.
        artwork.dropDemand()   // the ask below, if this view has a store cover, re-sets it
        var artBlock: ArtBlock? = nil
        if let target = bridgeHeroCoverTarget(), let cover = libraryCovers?.cover(for: target) {
            artBlock = artwork.block(key: cover.key, url: cover.url, width: gw, height: gh,
                                     kitty: kittyEnabled && gw > 0 && gh > 0) { [weak self] in
                guard let self else { return }
                self.inboxLock.lock(); self.artDirty = true; self.inboxLock.unlock()
            }
        }
        let placed = renderArtHero(artBlock: artBlock, gradientSeedText: row.title,
                                   gw: gw, gh: gh, x: z.heroX, y: y, cellW: cellW, cellH: cellH,
                                   lastPlaced: lastPlaced, into: &out)
        y = placed.y
        lastPlaced = placed.lastPlaced
        // D1: no badge, ever — Bridge exposes no smart/recent/apple flag.
        // Matches Music.app's own `else { y += 1 }` branch, plus the same
        // +1 art-trailer spacer every branch there takes first.
        y += 2
        out += ANSICode.moveTo(row: y, col: z.heroX)
        out += "\(ANSICode.lime)[Enter]\(ANSICode.reset) Browse   \(ANSICode.lime)[P]\(ANSICode.reset) Play   \(ANSICode.lime)[S]\(ANSICode.reset) Shuffle   \(ANSICode.lime)[/]\(ANSICode.reset) Filter"
    }

    /// C3 item 1: the preview pane, "title — artist" lines, numbered as
    /// Music.app's own preview is.
    private func renderBridgeRightPane(_ z: PlaylistZones, into out: inout String, bodyTop: Int, bodyBottom: Int) {
        guard z.mode == .three, let rx = z.rightX else { return }
        guard let row = currentBridgeRow() else { return }
        var y = bodyTop
        out += ANSICode.moveTo(row: y, col: rx) + "\(ANSICode.cyan)Preview\(ANSICode.reset)"; y += 1
        out += ANSICode.moveTo(row: y, col: rx) + "\(ANSICode.dim)\(String(repeating: "\u{2500}", count: min(z.rightWidth, 18)))\(ANSICode.reset)"; y += 1
        if let failure = bridgePreviewFailure[row.id] {
            // Not truncated — same reasoning as the tracks pane's failure.
            out += ANSICode.moveTo(row: y, col: rx) + "\(ANSICode.dim)\(failure)\(ANSICode.reset)"
        } else if let rows = bridgePreview[row.id] {
            if rows.isEmpty {
                out += ANSICode.moveTo(row: y, col: rx) + "\(ANSICode.dim)(empty)\(ANSICode.reset)"
            } else {
                let maxLines = max(1, bodyBottom - y + 1)
                for (i, r) in rows.prefix(maxLines).enumerated() {
                    out += ANSICode.moveTo(row: y, col: rx)
                    let idx = String(format: "%02d", i + 1)
                    let line = "\(r.title) \u{2014} \(r.artist)"
                    out += "\(ANSICode.dim)\(idx)\(ANSICode.reset)  \(truncText(line, to: max(2, z.rightWidth - 4)))"
                    y += 1
                }
            }
        } else {
            out += ANSICode.moveTo(row: y, col: rx) + "\(ANSICode.dim)Loading preview\u{2026}\(ANSICode.reset)"
        }
    }

    /// C3 item 2: the tracks pane. Header, then failure/warming/loading, else
    /// "title — artist" rows — the skipped videos are never rows themselves,
    /// the cursor moves over songs only (D11).
    private func renderBridgeTrackList(_ z: PlaylistZones, into out: inout String, bodyTop: Int, bodyBottom: Int) {
        guard z.mode == .three, let rx = z.rightX else { return }
        var y = bodyTop
        let total = bridgeTracksTotal ?? bridgeTracksRows.count
        let skipped = bridgeTracksPlaylistID.flatMap { skippedVideoCounts[$0] } ?? 0
        out += ANSICode.moveTo(row: y, col: rx) + "\(ANSICode.cyan)Tracks \(total)\(skippedVideosSuffix(skipped))\(ANSICode.reset)"; y += 1
        out += ANSICode.moveTo(row: y, col: rx) + "\(ANSICode.dim)\(String(repeating: "\u{2500}", count: min(z.rightWidth, 18)))\(ANSICode.reset)"; y += 1
        if let failure = bridgeTracksFailure {
            // Not truncated, matching the rail's own empty-state message
            // (renderBridgeRail) — a long sentence overflows the pane's
            // column rather than losing words a person needs to read.
            out += ANSICode.moveTo(row: y, col: rx) + "\(ANSICode.dim)\(failure) - press r to retry\(ANSICode.reset)"
            return
        }
        if bridgeTracksWarming {
            out += ANSICode.moveTo(row: y, col: rx) + "\(ANSICode.dim)Preparing your library\u{2026}\(ANSICode.reset)"
            return
        }
        if !bridgeTracksDone && bridgeTracksRows.isEmpty {
            out += ANSICode.moveTo(row: y, col: rx) + "\(ANSICode.dim)Loading\u{2026}\(ANSICode.reset)"
            return
        }
        let maxVis = max(1, bodyBottom - y)
        if trCursor < trScroll { trScroll = trCursor }
        if trCursor >= trScroll + maxVis { trScroll = trCursor - maxVis + 1 }
        let end = min(bridgeTracksRows.count, trScroll + maxVis)
        if end > trScroll {
            let maxCol = lastRenderedFrame?.width ?? (rx + z.rightWidth - 1)
            let colEnd = min(maxCol, rx + z.rightWidth - 1)
            let rowEnd = min(bodyBottom, y + (end - trScroll) - 1)
            if y <= rowEnd && rx <= colEnd {
                lastTracksHit = ListHitRegion(rowStart: y, rowEnd: rowEnd,
                                              colStart: rx, colEnd: colEnd,
                                              scrollOffset: trScroll, itemCount: bridgeTracksRows.count)
            }
        }
        for i in trScroll..<end {
            out += ANSICode.moveTo(row: y, col: rx)
            let idx = String(format: "%02d", i + 1)
            let r = bridgeTracksRows[i]
            let text = truncText("\(r.title) \u{2014} \(r.artist)", to: max(2, z.rightWidth - 4))
            if i == trCursor {
                out += "\(ANSICode.inverse)\(idx)  \(text)\(ANSICode.reset)"
            } else {
                out += "\(ANSICode.dim)\(idx)\(ANSICode.reset)  \(text)"
            }
            y += 1
        }
    }

    /// Word-wraps `text` into at most `maxLines` lines of `width` columns,
    /// breaking on spaces; a single word longer than `width`, or leftover
    /// text past `maxLines`, is ellipsis-truncated (`truncText`).
    private func wordWrap(_ text: String, width: Int, maxLines: Int) -> [String] {
        guard width > 0, maxLines > 0 else { return [] }
        var lines: [String] = []
        var current = ""
        var remaining = text.split(separator: " ").map(String.init)[...]
        while let word = remaining.first {
            let candidate = current.isEmpty ? word : current + " " + word
            if candidate.count <= width {
                current = candidate
                remaining = remaining.dropFirst()
            } else if current.isEmpty {
                current = truncText(word, to: width)
                remaining = remaining.dropFirst()
            } else {
                lines.append(current)
                current = ""
                if lines.count == maxLines { break }
            }
        }
        if lines.count < maxLines, !current.isEmpty {
            lines.append(current)
            current = ""
        }
        if (!remaining.isEmpty || !current.isEmpty), let last = lines.last {
            lines[lines.count - 1] = truncText(last, to: width)
        }
        return lines
    }
}
