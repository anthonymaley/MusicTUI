// tools/music/Sources/TUI/Shell/PlaybackPoller.swift
import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Background thread that polls Apple Music on its own cadence and publishes
/// snapshots to a NowPlayingStore. Decouples poll latency (~50-500ms per
/// AppleScript call) from the main loop's input/redraw latency, so the live
/// now-playing bar advances while the user is idle and input never freezes
/// waiting on a poll.
///
/// Threading contract: `running` and `desiredArtSize` are the only fields
/// touched from two threads; both are guarded by `lock`. The poll cadence is
/// `intervalMs`. On `stop()` the loop exits after its current iteration and
/// signals `finished`; `stop()` waits briefly so the main loop can leave raw
/// mode after the poller is idle.
/// Whom a poll tick asks.
enum PollTarget: Equatable {
    /// MusicTUI's own player, the shipped path.
    case musicApp
    /// This SpanDAC output.
    case bridge(PlaybackMode)
    /// Nobody: the output is blocked, so neither answer would be honest.
    case stopped
}

/// The poller's target, from the two things it reads.
///
/// `playOut`, while set, wins over everything: the queue it names is still the
/// one making sound, so Now follows it even though the selection has already
/// fallen back to MusicTUI (or is blocked, for a network output). Otherwise
/// Now follows the OUTPUT only: SpanDAC data with the MusicTUI output reads
/// MusicTUI's own player, never SpanDAC; SpanDAC output with open data fails
/// closed, exactly as a blocked output does.
func pollTarget(selection: EffectiveSelection, playOut: PlaybackMode?) -> PollTarget {
    if let playOut, playOut.usesSource { return .bridge(playOut) }
    switch selection {
    case .consistent(.spandacMac, let output) where output.usesSource:
        return .bridge(output)
    case .outputBlocked:
        return .stopped
    case .consistent(.open, let output) where output.usesSource:
        return .stopped
    case .consistent:
        return .musicApp
    }
}

final class PlaybackPoller {
    private let store: NowPlayingStore
    private let backend: AppleScriptBackend
    private let appQueue: AppQueueStore
    private let queueStore: QueueStore
    private let intervalMs: UInt32
    private let lock = NSLock()
    private var running = false
    // Render-published desired art LINES size (cols, rows) — see
    // setDesiredArtSize(). Cross-thread like `running`: NowPlayingScene
    // writes it once per render (main thread), tick() reads it once per poll
    // (poller thread). Default matches the pre-B1 fixed extraction size.
    private var desiredArtSize: (cols: Int, rows: Int) = (44, 22)
    private let finished = DispatchSemaphore(value: 0)

    // Thread-confined working state (poller thread only).
    // Queue-resume SAVE: the last AppQueue actually written to queue.json (or
    // nil if nothing's been written this session). Compared each tick against
    // appQueue.read() to decide whether to write — see syncQueuePersistence().
    private var lastWrittenQueue: AppQueue? = nil
    private var lastTrack = ""
    private var lastArtist = ""
    private var lastPosition = 0
    private var lastDuration = 0
    /// The app queue's identity (`AppQueueStore` queueID) and generation at
    /// the last tick that saw Music playing: the queue `lastPosition`/
    /// `lastDuration` belong to. A queue set or cleared since (a new play), or
    /// stepped or jumped since (a Skip, an Up Next jump), is not the one whose
    /// song ended, so a natural end never advances it (review I5). Both are
    /// captured BEFORE the blocking player read and kept only if the queue did
    /// not move during it (review round 2, I1); the advance itself is
    /// conditional on them under the store's lock (`stepIfMatching`). Nil: no
    /// evidence to act on.
    private var timingQueueID: Int?
    private var timingQueueGeneration: Int?
    private var stoppedPolls = 0
    /// `MacRoutePlayer.startCount` as of the last active tick: a song this process
    /// started since is a new song, never the wrap of the one before it.
    private var lastStartCount = 0
    private var advanceGate = AdvanceRetryGate()
    /// Set when SpanDAC refused an auto-advance (`route_output_refused`): until the
    /// person acts or the output changes, no further advance is attempted, so a DAC
    /// that stays unavailable is not asked again, and made to write the output,
    /// on every tick. Thread-confined to the poller thread.
    private var refusalHold: AdvanceRefusalHold?
    private var history: [(track: String, artist: String)] = []
    private var surrounding: [TrackListEntry] = []
    private var surroundingQueueProvenance: SnapshotQueueProvenance = .native
    private var surroundingQueueGeneration: Int = -1
    private var lastPollRoutingStamp: (epoch: Int, dataEpoch: Int)? = nil
    private var contextName = ""
    private var contextPlaylistID: String? = nil
    /// Explicit for native context reads; nil for app/album fallbacks so their
    /// legacy name-based behavior remains unchanged.
    private var contextIsLibrary: Bool? = nil
    private var mainLibraryPlaylistID: String? = nil
    private var artLines: [String] = []
    // Raw temp-file path backing `artLines` (extractArtwork()'s fixed path),
    // kept alongside it for the Now tab's kitty-graphics path — set/cleared at
    // the same sites as artLines, nil whenever artLines is genuinely empty.
    private var artPath: String? = nil
    // The sizedArtKey `artLines` was last set for — the mid-track branch
    // compares against it so a resize BACK to an already-cached size adopts
    // that size's rendering instead of pinning the previous one (a bare
    // cache-miss check can't see that case: the cache hits, nothing resolves,
    // and stale lines survive to the next track).
    private var artLinesKey = ""
    private var lastContext: ContextQueue? = nil
    private var qEnded = false
    private var endedSource: ContinuationSource? = nil
    private var endedTrack = ""
    private var endedArtist = ""
    private var endedArtLines: [String] = []
    // Rendered art per album|artist. Consecutive tracks of the same album skip
    // the extract+chafa round-trip entirely; empty results are cached too so an
    // artless album isn't re-extracted on every track change.
    private var artCache: [String: [String]] = [:]
    // Raw-bytes temp path per album|artist, parallel to artCache — a lines
    // cache HIT must still resolve to the CORRECT album's raw file for the
    // kitty path, not whatever a single shared filename last happened to
    // hold (that was the wrong-album-pinned-forever bug: revisiting an
    // already-cached album skipped extraction entirely, so the kitty path
    // read stale bytes left over from a totally different album). Absent key
    // means "no artwork for this album" (extraction returned nil), same
    // meaning as an empty artCache entry.
    private var artPathCache: [String: String] = [:]
    // Per-album (nowAlbumKey) marker: this album has been extracted at least
    // once, whatever the outcome. Lets a sized-lines cache miss on an artless
    // album (no artPathCache entry) be recognized as "already tried, still no
    // artwork" WITHOUT re-running AppleScript extraction — a resize should
    // only ever re-render lines from bytes already on disk, never re-extract.
    private var artExtracted: Set<String> = []

    /// Deterministic per-album temp path so two different albums never share
    /// (and one can never silently overwrite the other's) raw art bytes.
    /// Hex-hashed rather than sanitized-verbatim to avoid collisions between
    /// album/artist pairs that differ only in punctuation. Internal (not
    /// `private`) so it's directly unit-testable — pure, no I/O.
    func tempArtPath(for artKey: String) -> String {
        "/tmp/music-now-art-\(String(format: "%08x", kittyImageID(forKey: artKey))).dat"
    }

    /// Lines-cache key: `nowAlbumKey` (album|artist) plus the requested size,
    /// so a cache hit only fires when both the album AND the exact requested
    /// size match — a resize re-keys instead of reusing a mismatched size's
    /// pre-rendered text. `artPathCache` stays keyed by `nowAlbumKey` alone
    /// (raw bytes don't vary with size). Pure.
    func sizedArtKey(album: String, artist: String, cols: Int, rows: Int) -> String {
        "\(nowAlbumKey(album: album, artist: artist))\u{0}\(cols)x\(rows)"
    }

    /// Delete every per-album art temp file this poller has written this
    /// session. Called on graceful TUI exit (see Shell.swift) so /tmp doesn't
    /// accumulate one file per distinct album played over a long session —
    /// and also whenever the 64-entry cache flushes below, so a very long
    /// session doesn't leak files for albums that have already been evicted
    /// from artPathCache. Safe to call from the main thread once the poller
    /// thread is confirmed stopped (stop() has returned).
    func cleanupArtFiles() {
        for path in artPathCache.values {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    /// The one place a sizedKey lands in `artCache` — flushes all three art
    /// structures (plus their backing temp files) once `artCache` passes 64
    /// entries, the same threshold and flush that used to guard a single
    /// insert site before sizing split it into three call sites (re-render,
    /// artless marker, full extraction).
    private func insertArtCache(sizedKey: String, lines: [String]) {
        if artCache.count > 64 {
            cleanupArtFiles()
            artCache.removeAll()
            artPathCache.removeAll()
            artExtracted.removeAll()
        }
        artCache[sizedKey] = lines
    }

    /// The sized-lines cache MISS resolution, shared by both callers in
    /// tick(): the track-change branch (called after the context fetch, once
    /// a miss on the new track's sizedKey is already known) and the
    /// mid-track resize check (called only when a resize freshly misses the
    /// cache for the CURRENT track's album). Same album, same size, same
    /// three-way decision either way, so a resize gets identical treatment
    /// whether it lands on a track boundary or mid-track. Updates
    /// `artLines`/`artPath` in place; does not touch `store` — the caller's
    /// existing `store.write` publishes the result.
    private func resolveArt(artKey: String, sizedKey: String, cols: Int, rows: Int) {
        if let rawPath = artPathCache[artKey] {
            // Raw bytes already on disk from a prior extraction (this album,
            // a different size) — re-render lines at the new size ONLY. No
            // AppleScript round-trip.
            let lines = artworkToAscii(path: rawPath, width: cols, height: rows)
            artLines = lines
            artPath = rawPath
            insertArtCache(sizedKey: sizedKey, lines: lines)
        } else if artExtracted.contains(artKey) {
            // Already extracted this album once and found no artwork — that
            // answer doesn't change with size, so don't re-run AppleScript
            // to learn it again.
            artLines = []
            artPath = nil
            insertArtCache(sizedKey: sizedKey, lines: [])
        } else {
            // First sight of this album: the full extract+render round-trip,
            // at the currently published size. Reachable mid-track only if
            // the track-change branch somehow never extracted (shouldn't
            // happen — harmless if it does).
            let extracted = currentTrackArtLines(width: cols, height: rows, path: tempArtPath(for: artKey))
            artLines = extracted.lines
            artPath = extracted.path
            artExtracted.insert(artKey)
            insertArtCache(sizedKey: sizedKey, lines: artLines)
            artPathCache[artKey] = extracted.path
        }
    }

    /// Which player to read. Nil means Music.app, which is what every existing
    /// caller and test means.
    private let routing: RoutingCoordinator?
    /// The Mac's SpanDAC client, when a caller supplies one. Nil asks the
    /// coordinator, whose client tells its licence cache what SpanDAC says; a
    /// bare `SourceAppClient()` here would read the same status past it.
    private let makeSourceClient: (() -> SourceAppClient)?

    init(store: NowPlayingStore, backend: AppleScriptBackend, appQueue: AppQueueStore,
         queueStore: QueueStore = QueueStore(), intervalMs: UInt32 = 1000,
         routing: RoutingCoordinator? = nil,
         makeSourceClient: (() -> SourceAppClient)? = nil) {
        self.routing = routing
        self.makeSourceClient = makeSourceClient
        self.store = store
        self.backend = backend
        self.appQueue = appQueue
        self.queueStore = queueStore
        self.intervalMs = intervalMs
    }

    /// The listening session (Option B §2.2). While its record holds, Now reads
    /// MusicTUI Companion's Mac listen engine and NOTHING of the Music.app
    /// path runs: no AppleScript read, no queue advance, no rate status, no
    /// report to the DAC route. Nil (every test that predates it) is today's
    /// behaviour exactly.
    var listen: ListenSessionController? = nil
    /// Called on the poller thread when a poll found the session needs
    /// `recover` (Companion answered for another session, or a recovering
    /// record can be settled). The shell hands it to the action queue.
    var onListenNeedsRecovery: (() -> Void)? = nil
    /// The last outcome the listen engine gave for our session, kept through a
    /// missed poll.
    private var lastListenOutcome: PollOutcome = .stopped
    private var lastListenIdentity: String?

    /// Now, read from the listen engine.
    private func tickFromListen(_ poll: ListenPoll) {
        // C-I4: what is kept through a missed poll belongs to ONE session and
        // queue; another identity starts from nothing.
        let identity = poll.record.map { "\($0.sessionID)\u{1F}\($0.queueToken)\u{1F}\($0.instanceID ?? "")" }
        if identity != lastListenIdentity { lastListenOutcome = .stopped; lastListenIdentity = identity }
        let outcome: PollOutcome
        if let status = poll.status, status.state != .starting {
            outcome = listenOutcome(status)
            lastListenOutcome = outcome
        } else {
            outcome = lastListenOutcome
        }
        onPoll?(poll.status == nil ? .unavailable : outcome)
        if poll.needsRecovery { onListenNeedsRecovery?() }
        store.write(NowPlayingSnapshot(outcome: outcome, history: [], surrounding: []))
    }

    private func listenOutcome(_ status: ListenStatus) -> PollOutcome {
        var np = NowPlayingState()
        np.track = status.now?.title ?? ""
        np.artist = status.now?.artist ?? ""
        np.album = ""
        switch status.state {
        case .playing: np.state = "playing"
        case .paused: np.state = "paused"
        case .stopped: return .stopped
        // A start in flight: the screen keeps what it showed.
        case .starting: return lastListenOutcome
        }
        let pos = Self.safeWholeSeconds(status.position)
        if let total = Self.safeWholeSeconds(status.duration), total >= 1 {
            np.duration = total
            np.position = min(total, pos ?? 0)
            np.positionKnown = pos != nil
        } else {
            np.position = pos ?? 0
            np.positionKnown = pos != nil
        }
        return .active(np)
    }

    /// Optional per-poll playback observer invoked on the poller thread for every
    /// real poll tick (Music.app, Companion/Bridge, or blocked/stopped), delivering
    /// the raw `PollOutcome` directly without depending on `NowPlayingStore`
    /// render-generation changes.
    var onPoll: ((PollOutcome) -> Void)? = nil

    /// Now, read from Bridge.
    ///
    /// Deliberately none of the Music.app machinery below: no artwork ladder, no
    /// AppleScript queue sync, no history capture. Those read a player that is
    /// not the one making sound, and running them here would put a paused
    /// Music.app's track on screen beside Bridge's.
    ///
    /// **What Bridge does not report, this does not invent.** `slice.status`
    /// carries no album; the album line is the album of the sent row the status's
    /// `row` names (title-checked, see `spanDACQueueWindow`), and empty when
    /// there is no such row, never filled from Music.app or guessed. Elapsed time, duration and an artwork URL are
    /// optional keys: when SpanDAC sends them they fill the same fields the
    /// Music.app path fills (the artwork URL via `snapshot.bridge`), and when
    /// it does not, a zero duration is the honest reading and the screen shows
    /// no progress. Queue phase and counts, position and readiness travel in
    /// `snapshot.bridge` for the Now tab to draw.
    private func tickFromBridge(_ mode: PlaybackMode, pollStamp: (epoch: Int, dataEpoch: Int)?) {
        // Scope the failure-grace cache to its originating Bridge output and
        // routing stamp so a failed first poll after switching between outputs
        // can never relabel the previous output's cached playback under the new
        // route.
        let routeChanged = (lastBridgeMode != nil && lastBridgeMode != mode)
            || (lastBridgeStamp != nil && pollStamp != nil && lastBridgeStamp! != pollStamp!)
        if routeChanged {
            bridgeLink = BridgeLinkTracker()
            lastBridgeOutcome = .stopped
            lastBridgeSurrounding = []
            lastBridgeQueueIsCatalogue = false
            lastBridgeQueueToken = nil
            lastBridgeStamp = nil
        }
        lastBridgeMode = mode
        // The Mac's own SpanDAC through the injected factory when there is one,
        // else the coordinator's (its licence cache hears every reply); a
        // SpanDAC on the network through the coordinator's.
        let client: SourceAppClient
        if mode == .source, let makeSourceClient {
            client = makeSourceClient()
        } else {
            client = routing?.client(for: mode) ?? .failing(.notPaired)
        }
        var result: Result<SourceStatus, Error>
        var album = ""
        do { result = .success(try client.control.status()) }
        catch { result = .failure(error) }
        // Up Next and the cover's fallback come from the rows the current play
        // sent, indexed by the status's `row` / `next_rows`. The playing row's
        // alias fills a missing persistent ID BEFORE the tracker keeps the
        // reply, so a missed poll keeps the cover as well as the list.
        if case .success(var status) = result {
            let played = routing?.spanDACPlay()
            let window = spanDACQueueWindow(sent: played?.rows, token: played?.token,
                                            sentOrderUnreliable: played?.sentOrderUnreliable ?? false,
                                            catalogue: played?.catalogue ?? false, status: status)
            if status.persistentID == nil, let alias = window.current?.alias, !alias.isEmpty {
                status.persistentID = alias
                status.persistentIDWasEnriched = true
            }
            result = .success(status)
            lastBridgeSurrounding = window.entries
            lastBridgeQueueToken = window.entries.isEmpty ? nil : played?.token
            lastBridgeQueueIsCatalogue = !window.entries.isEmpty && (played?.catalogue ?? false)
            // The album is the sent row's, vouched for by the same title check
            // that gates the list; absent that, it stays empty.
            album = window.current?.album ?? ""
        }
        if case .success = result {
            lastBridgeStamp = pollStamp
        }
        let bridge = bridgeLink.record(result)
        // A second consecutive miss reports a stop; the list goes with it.
        if case .failure = result, !bridgeLink.inGrace { lastBridgeSurrounding = []; lastBridgeQueueToken = nil; lastBridgeQueueIsCatalogue = false }

        let outcome: PollOutcome
        let pollObserverOutcome: PollOutcome
        switch result {
        case .success(let status):
            outcome = bridgeOutcome(status, album: album)
            pollObserverOutcome = outcome
        case .failure:
            // One miss is absorbed: the screen keeps what it showed, exactly as
            // the Music.app path keeps its snapshot on `.unavailable`. A second
            // consecutive miss is reported as the stop it probably is.
            outcome = bridgeLink.inGrace ? lastBridgeOutcome : .stopped
            pollObserverOutcome = bridgeLink.inGrace ? .unavailable : .stopped
        }
        lastBridgeOutcome = outcome
        onPoll?(pollObserverOutcome)

        // Built fresh rather than from `snapshot(outcome:)`: context, Up Next,
        // artwork and the queue-ended menu all describe Music.app, and carrying
        // them here would put the paused player's state beside Bridge's. Up
        // Next is SpanDAC's own, in the same rows the Music.app path draws.
        let effectiveStamp: (epoch: Int, dataEpoch: Int)?
        switch result {
        case .success:
            effectiveStamp = pollStamp
        case .failure:
            effectiveStamp = bridgeLink.inGrace ? (lastBridgeStamp ?? pollStamp) : pollStamp
        }
        var snap = NowPlayingSnapshot(outcome: outcome, history: [], surrounding: lastBridgeSurrounding)
        snap.bridge = bridge
        snap.spanDACQueueToken = lastBridgeQueueToken
        snap.spanDACQueueIsCatalogue = lastBridgeQueueIsCatalogue
        snap.routingStampEpoch = effectiveStamp?.epoch
        snap.routingStampDataEpoch = effectiveStamp?.dataEpoch
        store.write(snap)
    }

    /// Bridge's thread-confined working state (poller thread only).
    private var bridgeLink = BridgeLinkTracker()
    private var lastBridgeOutcome: PollOutcome = .stopped
    private var lastBridgeSurrounding: [TrackListEntry] = []
    private var lastBridgeQueueIsCatalogue = false
    private var lastBridgeQueueToken: String?
    private var lastBridgeMode: PlaybackMode? = nil
    private var lastBridgeStamp: (epoch: Int, dataEpoch: Int)? = nil

    /// Safe finite-seconds conversion (rejects negative, NaN/Inf, or > Int32.max).
    private static func safeWholeSeconds(_ value: Double?) -> Int? {
        guard let v = value, v.isFinite, v >= 0, v <= Double(Int32.max) else { return nil }
        return Int(v)
    }

    private func bridgeOutcome(_ status: SourceStatus, album: String) -> PollOutcome {
        let state: String
        switch status.playback {
        case "playing": state = "playing"
        case "paused":  state = "paused"
        // `loading` is the settle window after a command. It is neither playing
        // nor stopped, and the TUI has no third word for it; reporting stopped
        // for a moment is better than claiming playback that has not started.
        // The Now tab says "Loading…" from `snapshot.bridge` meanwhile.
        default:        return .stopped
        }
        var np = NowPlayingState()
        np.track = status.title ?? ""
        np.artist = status.artist ?? ""
        np.album = album
        np.state = state
        // Same whole-second fields the Music.app poll fills, so the Now tab's
        // existing progress bar draws them. No duration leaves both at zero:
        // a position with nothing to measure it against is not a progress bar.
        // Record position availability explicitly so a duration without
        // positionSeconds never claims live sync at 0:00, and bound conversions
        // so oversized values can never trap on Int(Double).
        let safePos = Self.safeWholeSeconds(status.positionSeconds)
        if let total = Self.safeWholeSeconds(status.durationSeconds), total >= 1 {
            np.duration = total
            if let pos = safePos {
                np.position = min(np.duration, pos)
                np.positionKnown = true
            } else {
                np.position = 0
                np.positionKnown = false
            }
        } else if let pos = safePos {
            np.position = pos
            np.positionKnown = true
        } else {
            np.positionKnown = false
        }
        return .active(np)
    }

    func start() {
        lock.lock(); running = true; lock.unlock()
        let thread = Thread { [weak self] in self?.loop() }
        thread.stackSize = 1 << 20
        thread.start()
    }

    /// Signal the loop to stop and wait (bounded) for it to finish its current
    /// tick. Safe to call from the main thread before exitRawMode().
    func stop() {
        lock.lock(); running = false; lock.unlock()
        _ = finished.wait(timeout: .now() + 2.0)
    }

    private func isRunning() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    /// Called from the render thread (NowPlayingScene) once per frame while
    /// art is shown. Clamped here too, not just at the call site — a size
    /// this poller was never designed to extract at should be impossible to
    /// reach regardless of what the caller passes. Floor matches
    /// NowPlayingScene's own clampedArtSize (20, 10). Idempotent sets are
    /// fine: this is two Ints under a lock at render cadence.
    func setDesiredArtSize(cols: Int, rows: Int) {
        let clamped = (cols: max(20, cols), rows: max(10, rows))
        lock.lock(); desiredArtSize = clamped; lock.unlock()
    }

    /// Poller-thread read of the render-published size. Holds `lock` only to
    /// copy the tuple — never across extraction.
    private func readDesiredArtSize() -> (cols: Int, rows: Int) {
        lock.lock(); defer { lock.unlock() }
        return desiredArtSize
    }

    private func loop() {
        while isRunning() {
            tick()
            // Sleep in small slices so stop() is responsive even with a long interval.
            var slept: UInt32 = 0
            while slept < intervalMs, isRunning() {
                usleep(50 * 1000)
                slept += 50
            }
        }
        finished.signal()
    }

    /// Cache only successful identity reads; a transient failure is retried on
    /// the next native-context poll rather than pinned for the session.
    private func mainLibraryID() -> String? {
        if let mainLibraryPlaylistID { return mainLibraryPlaylistID }
        guard let raw = try? backend.runMusicBlocking(mainLibraryPlaylistIDScript(), timeout: 5) else { return nil }
        let id = normalizedMainLibraryPersistentID(raw)
        mainLibraryPlaylistID = id
        return id
    }

    /// The current working state as a publishable snapshot.
    private func snapshot(outcome: PollOutcome) -> NowPlayingSnapshot {
        NowPlayingSnapshot(
            outcome: outcome, history: history, surrounding: surrounding,
            contextName: contextName, contextPlaylistID: contextPlaylistID,
            contextIsLibrary: contextIsLibrary,
            artLines: artLines, artPath: artPath,
            queueEnded: qEnded, endedSource: endedSource,
            endedTrack: endedTrack, endedArtist: endedArtist, endedArtLines: endedArtLines,
            appQueueProvenance: surroundingQueueProvenance,
            routingStampEpoch: lastPollRoutingStamp?.epoch,
            routingStampDataEpoch: lastPollRoutingStamp?.dataEpoch)
    }

    /// Refresh Music.app Up Next rows (`surrounding`) and their provenance from
    /// either the active `appQueue` or Music.app's native context.
    private func refreshMusicAppSurrounding(for np: NowPlayingState) {
        let (aq, aqID, aqGen) = appQueue.readWithProvenance()
        surroundingQueueGeneration = aqGen
        if let aq {
            let w = appQueueWindow(aq)
            surrounding = w.tracks
            surroundingQueueProvenance = .appQueue(aqID)
            contextName = w.name
            contextPlaylistID = nil
            contextIsLibrary = nil
            lastContext = nil
        } else {
            let mainID = mainLibraryID()
            let ctx = pollContextQueue(np: np, backend: backend,
                                       mainLibraryPlaylistID: mainID)
            if ctx.tracks.isEmpty {
                surrounding = pollAlbumTracks(for: np, backend: backend)
                surroundingQueueProvenance = .native
                contextName = np.album
                contextPlaylistID = nil
                contextIsLibrary = nil
                lastContext = nil
            } else {
                surrounding = ctx.tracks
                surroundingQueueProvenance = .native
                contextName = ctx.name
                contextPlaylistID = ctx.playlistID
                contextIsLibrary = isLibraryContext(name: ctx.name, playlistID: ctx.playlistID,
                                                    mainLibraryPlaylistID: mainID)
                lastContext = ctx
            }
        }
    }

    /// Queue-resume SAVE, the one choke point:
    /// every mutation to the app-owned queue — this poller's own auto-advance
    /// below AND next/prev/jump/select from the main loop, which the poller
    /// only ever observes via `appQueue.read()` on its next tick — flows
    /// through here. Called via `defer` at the top of `tick()`, so it runs
    /// after that tick's queue/advance logic on every exit path, including
    /// early returns.
    private func syncQueuePersistence() {
        let active = appQueue.read()
        if queueShouldSave(active: active, lastWritten: lastWrittenQueue) {
            guard let active, active.currentIndex >= 1, active.currentIndex <= active.tracks.count else {
                // Malformed queue (shouldn't happen) — remember it so this
                // isn't retried every tick, but never write garbage to disk.
                lastWrittenQueue = active
                return
            }
            // The one extra AppleScript read this feature costs, and only at
            // save time — never per poll tick. Failure-tolerant (nil anchor
            // on the macOS 26 -1728 bug); name+artist below always saves.
            let anchorID = currentTrackPersistentID(backend: backend)
            let current = active.tracks[active.currentIndex - 1]
            let persisted = PersistedQueue(queue: active, anchorPersistentID: anchorID,
                                            anchorName: current.name, anchorArtist: current.artist)
            try? queueStore.save(persisted)
            lastWrittenQueue = active
        } else if queueShouldClear(active: active, lastWritten: lastWrittenQueue) {
            // Queue went native/stopped — never let a stale queue linger.
            queueStore.clear()
            lastWrittenQueue = nil
        }
    }

    /// Runs first on every tick, whichever output is selected. Set before
    /// `start()` and never after, so it needs no lock.
    var onTick: (() -> Void)?

    /// A song that ended and started again by itself: the same track, its position
    /// jumping from near its end back to near its start. A seek back to the start
    /// looks the same, which is why the caller also asks Music's song repeat. Pure.
    static func isNaturalEndWrap(priorPosition: Int, priorDuration: Int, position: Int, duration: Int) -> Bool {
        guard priorDuration > 0, abs(duration - priorDuration) <= 1 else { return false }
        return priorPosition >= priorDuration - 8
            && position <= 10
            && priorPosition - position >= priorDuration / 2
    }

    /// Whether Music's song repeat reads "all": the only setting under which a wrap
    /// is a natural end (repeat "one" means the person wants the song looped, and
    /// "off" never wraps, so a jump back is a seek). One read of Music's playback
    /// modes, made only when a wrap looks to have happened. The setting is never
    /// changed; unreadable means no.
    private func songRepeatIsAll() -> Bool {
        (try? fetchPlaybackModes(backend))?.songRepeat == .all
    }

    /// The app queue's step past the song that just ended, for a stop at its end
    /// and for a repeat-all wrap alike. Steps and plays the next entry (true: the
    /// caller returns; the next tick observes the new track, or retries), or, at
    /// the queue's end, surfaces the continuation menu and clears the queue (false).
    ///
    /// Review round 2, I1: every step and the clear are conditional on the queue
    /// the ended song belonged to (`timingQueueID` at `timingQueueGeneration`),
    /// checked and applied atomically. A queue replaced, cleared, stepped or
    /// jumped since is left exactly as it is (false, nothing played).
    private func advanceAppQueue() -> Bool {
        // A refused advance is held, not retried: nothing is asked of SpanDAC, and
        // nothing is stepped, until the queue, the route or the output changes.
        if let hold = refusalHold {
            if hold.holds(generation: appQueue.generation, onRoute: appQueue.macRoute?.isOnRoute ?? false,
                          selection: routing?.selection) {
                return true
            }
            refusalHold = nil
        }
        guard let queueID = timingQueueID, let generation = timingQueueGeneration else { return false }
        /// The poller's own roll back of its own step, conditional the same way;
        /// the evidence follows it so the retry next tick still matches.
        func rollBack(from movedGeneration: Int) {
            if case .moved(_, _, let back) = appQueue.stepIfMatching(queueID: queueID, generation: movedGeneration,
                                                                      by: -1) {
                timingQueueGeneration = back
            }
        }
        let pl: String, pos: Int, movedGeneration: Int
        switch appQueue.stepIfMatching(queueID: queueID, generation: generation, by: 1) {
        case .stale:
            // Moved since the evidence was read (a new play, a Skip, a jump): not
            // ours to advance, and not ours to end.
            return false
        case .atEnd:
            // Reached the end of the app-owned queue — surface the continuation menu.
            if !qEnded {
                qEnded = true
                // Classify by source addressability: a library-sourced album/artist
                // queue is bounded to its own tracks and must never be shuffled by name.
                endedSource = appQueue.read().map(continuationSource(for:))
                    ?? .playlist(contextName)
                endedTrack = lastTrack
                endedArtist = lastArtist
                endedArtLines = artLines
            }
            appQueue.clearIfMatching(queueID: queueID, generation: generation)
            return false
        case .moved(let playlist, let position, let newGeneration):
            (pl, pos, movedGeneration) = (playlist, position, newGeneration)
            timingQueueGeneration = newGeneration
        }
        // step(1) commits the index BEFORE the play attempt. If the
        // play errors and the result is dropped, naturalEnd stays true
        // next tick and the loop walks the whole remaining queue
        // silently. Bounded recovery instead: roll the step back and
        // retry this track up to the gate's cap, then keep the step
        // (skip past it) so a permanent failure can't spin forever.
        //
        // Only Music's own play result reaches the gate. On the route a
        // rate failure is a played song; a play a newer command
        // superseded touches nothing (that command moved the queue, and
        // rolling it back would corrupt it); one that never started
        // (the output lock busy, a route switch) is rolled back and retried next
        // tick, with no gate; one SpanDAC refused (it would not make the DAC the
        // Mac's output) is rolled back and HELD, not retried.
        switch playQueueEntry(backend: backend, appQueue: appQueue, playlist: pl, position: pos,
                              command: .advance) {
        case .played:
            advanceGate.playSucceeded()
        case .failed:
            if advanceGate.playFailed() == .retry { rollBack(from: movedGeneration) }
        case .superseded:
            break
        case .notStarted:
            rollBack(from: movedGeneration)
        case .routeRefused:
            // SpanDAC would not make the DAC the Mac's output, so the song was not
            // played (the player already said why, in SpanDAC's words). Not a play
            // failure, so the gate is not touched and the song is not skipped past:
            // the step is rolled back, the queue keeps its position, and the advance
            // is held (`refusalHold`) until the person plays or skips, or the route
            // or the output changes. The retry is theirs to ask for, not a loop.
            rollBack(from: movedGeneration)
            refusalHold = AdvanceRefusalHold(generation: appQueue.generation,
                                             onRoute: appQueue.macRoute?.isOnRoute ?? false,
                                             selection: routing?.selection)
        }
        stoppedPolls = 0
        return true
    }

    func tick() {
        onTick?()
        // A listening session holds MusicTUI: Now follows Companion's engine,
        // and the paused Music.app is not read at all.
        if let listen, let poll = listen.poll() {
            tickFromListen(poll)
            return
        }
        // Bridge owns playback in Source Mode, so Now must read IT. Until this,
        // the screen said "Nothing playing" while Bridge played — the poller was
        // faithfully reporting Music.app, which was paused and correct to be.
        //
        // Now follows the OUTPUT only (score: data route and output, step 5):
        // SpanDAC data with the MusicTUI output reads MusicTUI's own player,
        // never SpanDAC. A blocked output (C-REPAIR) builds no SpanDAC client
        // and asks no player: the stored SpanDAC may still be what the person
        // hears, so neither answer would be honest, and Now says why instead.
        var capturedStamp: (epoch: Int, dataEpoch: Int)? = nil
        if let routing {
            // A queue still playing out after SpanDAC stopped serving is read
            // from SpanDAC whatever the selection now says (design section 7).
            // Selection, playOut, and routing stamp are captured atomically under
            // the coordinator's state lock so a switch between SpanDAC outputs
            // can never pair the outgoing client's reply with the incoming epoch.
            let state = routing.pollState()
            capturedStamp = state.stamp
            switch pollTarget(selection: state.selection, playOut: state.playOut) {
            case .bridge(let output):
                tickFromBridge(output, pollStamp: state.stamp)
                return
            case .stopped:
                // A blocked output (C-REPAIR), or open data over a SpanDAC
                // output, which is never committed and fails closed the same.
                onPoll?(.stopped)
                store.write(NowPlayingSnapshot(outcome: .stopped, history: [], surrounding: []))
                return
            case .musicApp:
                break
            }
        }
        defer { syncQueuePersistence() }
        lastPollRoutingStamp = capturedStamp
        // Review round 2, I1: the queue's identity BEFORE the blocking read. A
        // queue set, cleared, stepped or jumped while Music was being read may
        // or may not be the one the reading describes, so that reading's timing
        // is not kept as evidence for a natural-end advance.
        let queueBeforePoll = appQueue.snapshotProvenance()
        let polled = pollNowPlaying(backend: backend)
        onPoll?(polled)
        // On the Mac DAC route, a change of state or song is reported to SpanDAC's
        // Mac screen (S11). Off the route this is one nil check.
        appQueue.macRoute?.observePlayback(polled)
        switch polled {
        case .active(let np):
            stoppedPolls = 0
            let queueAfterPoll = appQueue.snapshotProvenance()
            let queueSteady = queueAfterPoll.queueID == queueBeforePoll.queueID
                && queueAfterPoll.generation == queueBeforePoll.generation
            // Mac DAC route: look for a late rate switch (M5), throttled and off this thread.
            appQueue.macRoute?.refreshRateStatus()
            let priorPos = lastPosition          // last-seen position of the PREVIOUS track
            let priorDur = lastDuration
            let positionKnown = np.effectivePositionSeconds != nil
            // Check freshStart BEFORE updating timing history so a fresh same-track
            // route start always begins a new timing history boundary (never retaining
            // stale near-end evidence across a missing-position poll into the next tick).
            let freshStart: Bool
            if let route = appQueue.macRoute {
                let starts = route.startCount
                freshStart = starts != lastStartCount
                lastStartCount = starts
            } else {
                freshStart = false
            }
            if freshStart || np.track != lastTrack || np.artist != lastArtist {
                lastPosition = positionKnown ? np.position : 0
                lastDuration = np.duration
            } else {
                // Only update lastPosition/lastDuration from genuine readings within the
                // same playback instance so a transient timing failure neither triggers a
                // false wrap nor erases prior near-end evidence if the track stops next.
                if positionKnown { lastPosition = np.position }
                if np.duration > 0 { lastDuration = np.duration }
            }
            // Mac DAC route: Music's song repeat "all" makes the one-track context
            // loop the song at its end instead of stopping, so the stop the queue
            // advances on never comes (live check 2026-11-16: 38 minutes of one
            // song). A natural-end wrap is the natural end — only when the current
            // position is genuinely known (never on a missing-position synthetic 0).
            //
            // The wrap's ended song belongs to the queue the PREVIOUS tick saw
            // (`timingQueueID`/`timingQueueGeneration`, not yet replaced by this
            // tick's), and the advance is conditional on it.
            if let route = appQueue.macRoute {
                if queueSteady, !freshStart, route.isOnRoute, appQueue.isActive, positionKnown,
                   np.track == lastTrack, np.artist == lastArtist, np.state.lowercased() == "playing",
                   Self.isNaturalEndWrap(priorPosition: priorPos, priorDuration: priorDur,
                                         position: np.position, duration: np.duration),
                   songRepeatIsAll(), route.mayAdvance(from: appQueue.read()) {
                    // The song that just ended is the one before the wrap, as at a stop.
                    lastPosition = priorPos
                    lastDuration = priorDur
                    if advanceAppQueue() { return }
                }
            }
            // This reading's timing is evidence for the queue as it stood
            // through the read, or for nothing (review round 2, I1).
            if queueSteady {
                timingQueueID = queueAfterPoll.queueID
                timingQueueGeneration = queueAfterPoll.generation
            } else {
                timingQueueID = nil
                timingQueueGeneration = nil
                lastPosition = 0
                lastDuration = 0
            }
            if np.track != lastTrack {
                // Capture everything about the track we're leaving, before overwrite.
                let prevArt = artLines           // ended track's art (not yet re-extracted)
                let prevCtx = lastContext
                let prevTrack = lastTrack
                let prevArtist = lastArtist
                let prevNatural = priorDur > 0 && priorPos >= priorDur - 8

                if !prevTrack.isEmpty {
                    if history.first.map({ $0.track != prevTrack || $0.artist != prevArtist }) ?? true {
                        history.insert((track: prevTrack, artist: prevArtist), at: 0)
                        if history.count > 20 { history.removeLast() }
                    }
                }
                lastTrack = np.track
                lastArtist = np.artist

                // Publish the new track's metadata immediately — with cached art
                // when the album+size is known, blank otherwise — so the UI
                // reflects the change within one poll cycle instead of waiting
                // on the context fetch + artwork resolution below (the slow
                // chain). Size is read once here and reused for the rest of
                // this tick's decision below — a mid-tick resize is not a
                // thing (the read is on the poller thread; the render thread
                // publishes size once per its own frame).
                let artKey = nowAlbumKey(album: np.album, artist: np.artist)
                let size = readDesiredArtSize()
                let sizedKey = sizedArtKey(album: np.album, artist: np.artist, cols: size.cols, rows: size.rows)
                let cachedLines = artCache[sizedKey]
                artLines = cachedLines ?? []
                // Look up THIS album's own temp path — never the leftover
                // value from whatever album was extracted most recently. A
                // sized-lines cache hit means resolution won't run below, so
                // artPathCache must already hold the right answer (set the
                // one time this album was actually extracted, at a path
                // unique to it); a genuine miss (first sight of this album at
                // this size) clears it so the kitty path doesn't show
                // anything while resolution below is still in flight.
                artPath = cachedLines != nil ? artPathCache[artKey] : nil
                store.write(snapshot(outcome: .active(np)))

                // When the app owns the queue (a playlist track was picked), the
                // Up Next window comes from OUR list — Music's `current playlist`
                // is unreliable after the 26.x regression. Otherwise prefer Music's
                // real context (current playlist), falling back to album tracks.
                refreshMusicAppSurrounding(for: np)
                if cachedLines == nil {
                    resolveArt(artKey: artKey, sizedKey: sizedKey, cols: size.cols, rows: size.rows)
                }
                artLinesKey = sizedKey

                // Queue-end detection: prev playlist's last track ended naturally
                // and we flipped to library autoplay.
                let fired = detectQueueEnd(
                    prevWasRealPlaylist: prevCtx.map { !$0.isLibrary && !$0.name.isEmpty } ?? false,
                    prevAtLastTrack: prevCtx.map { $0.total > 0 && $0.currentIndex >= $0.total } ?? false,
                    prevNaturalEnd: prevNatural,
                    nowIsLibraryAutoplay: contextIsLibrary ?? isLibraryContextName(contextName))
                if fired {
                    qEnded = true
                    endedSource = prevCtx.map { .playlist($0.name) }
                    endedTrack = prevTrack
                    endedArtist = prevArtist
                    endedArtLines = prevArt
                } else if !(contextIsLibrary ?? isLibraryContextName(contextName)) {
                    // Re-entered a real context — clear any prior end-of-queue offer.
                    qEnded = false
                }
            } else {
                // Mid-track: if the app-owned queue was replaced, cleared, or stepped
                // while playing a track with the same title, refresh `surrounding` and
                // its queue provenance immediately rather than waiting for a title change.
                let liveProv = appQueue.snapshotProvenance()
                let expectedProv: SnapshotQueueProvenance = liveProv.active ? .appQueue(liveProv.queueID) : .native
                if expectedProv != surroundingQueueProvenance || liveProv.generation != surroundingQueueGeneration {
                    refreshMusicAppSurrounding(for: np)
                }
                // Mid-track: a resize can change the published size even
                // though the album hasn't (track-change above only resolves
                // once, at whatever size was published then). `artLinesKey`
                // says which sized rendering `artLines` currently holds; on
                // any mismatch, adopt the cached rendering when one exists
                // (covers resizing BACK to an already-rendered size — a bare
                // cache-miss check left the previous size's lines pinned) or
                // resolve fresh when it doesn't. Bounds a resize's lag to one
                // poll interval — B2's acceptance criterion. A full extract
                // can only trigger here for a never-extracted album, which
                // shouldn't happen (track-change above already extracted it)
                // — harmless if it somehow does.
                let size = readDesiredArtSize()
                let artKey = nowAlbumKey(album: np.album, artist: np.artist)
                let sizedKey = sizedArtKey(album: np.album, artist: np.artist, cols: size.cols, rows: size.rows)
                if artLinesKey != sizedKey {
                    if let cached = artCache[sizedKey] {
                        artLines = cached
                        artPath = artPathCache[artKey]   // nil for artless albums — correct
                    } else {
                        resolveArt(artKey: artKey, sizedKey: sizedKey, cols: size.cols, rows: size.rows)
                    }
                    artLinesKey = sizedKey
                }
            }
            store.write(snapshot(outcome: .active(np)))

        case .stopped:
            stoppedPolls += 1
            // Auto-advance only when the previous track reached its natural end.
            let naturalEnd = lastDuration > 0 && lastPosition >= max(0, lastDuration - 4)
            // On the Mac DAC route this process advances only while it still holds
            // the play lease and the queue's current entry is the one it started
            // (mac-route-plan.md 3.1), and the title-based fallback never runs: an
            // owner that lost either leaves the queue alone, and a song Music
            // stopped is not walked past by name.
            let onRoute = appQueue.macRoute?.isOnRoute ?? false
            // App-owned queue: the single track stopped at its end (Autoplay off) —
            // play the next track ourselves. step() returns nil at the queue's end,
            // where we clear the queue and let playback stay stopped.
            if naturalEnd, appQueue.isActive {
                let live = appQueue.snapshotProvenance()
                if live.queueID != timingQueueID || live.generation != timingQueueGeneration {
                    // The song that ended belonged to a queue since replaced (a
                    // new play set this one and is starting its first song), or
                    // the queue moved since (a Skip or jump already chose the next
                    // song): advancing would skip a song. Leave the queue alone.
                    // `advanceAppQueue` checks the same again, atomically, as it
                    // steps.
                } else if onRoute, let route = appQueue.macRoute, !route.mayAdvance(from: appQueue.read()) {
                    // Not ours to advance (a newer owner holds the lease, or the
                    // queue moved without us): do nothing, end nothing.
                } else if advanceAppQueue() {
                    return // next tick will observe the new track (or retry)
                }
            } else if naturalEnd, !onRoute,
               let cur = surrounding.firstIndex(where: { $0.isCurrent }),
               cur + 1 < surrounding.count {
                let entry = surrounding[cur + 1]
                // The off-route advance is a sound mutation too (G-I4).
                _ = appQueue.offRoutePlay { playLibraryTrack(backend: backend, title: entry.name, artist: entry.artist) }
                stoppedPolls = 0
                return // next tick will observe the new track
            }
            // End-of-queue on STOP (the common case): the last track of a real
            // playlist finished and playback stopped (no autoplay). This is the
            // reliable queue-end signal — not a context flip to the library.
            if !qEnded,
               lastDuration > 0, lastPosition >= lastDuration - 12,
               let ctx = lastContext,
               !ctx.isLibrary, !ctx.name.isEmpty,
               ctx.total > 0, ctx.currentIndex >= ctx.total {
                qEnded = true
                endedSource = .playlist(ctx.name)
                endedTrack = lastTrack
                endedArtist = lastArtist
                endedArtLines = artLines
            }
            // Tolerate a few stopped polls before publishing a genuine stop, so a
            // brief gap between tracks doesn't flash the stopped state. But once a
            // queue-end is detected, publish immediately so the menu appears.
            if !qEnded && !lastTrack.isEmpty && stoppedPolls < 4 { return }
            store.write(snapshot(outcome: .stopped))

        case .unavailable:
            // Transient read failure: keep the last published snapshot. Never blank
            // on a single hiccup (the published snapshot is simply not overwritten).
            return

        case .notPermitted:
            // Not a hiccup: nothing can be read until the person changes the
            // setting, and "Nothing playing" would be untrue. What was last seen
            // is no evidence of a natural end once reading resumes: the person
            // may have stopped Music meanwhile, and nothing may start by itself.
            lastPosition = 0
            lastDuration = 0
            timingQueueID = nil
            timingQueueGeneration = nil
            store.write(snapshot(outcome: .notPermitted))
        }
    }
}

/// What a refused auto-advance waits for (`PlaybackPoller.refusalHold`): the
/// queue as it stood once the advance was rolled back, the route, and the output
/// selection. Any difference is a person's action or a device/output change, and
/// re-arms the advance; nothing else does, so an unavailable DAC costs one ask.
struct AdvanceRefusalHold: Equatable {
    let generation: Int
    let onRoute: Bool
    let selection: EffectiveSelection?

    func holds(generation: Int, onRoute: Bool, selection: EffectiveSelection?) -> Bool {
        self == AdvanceRefusalHold(generation: generation, onRoute: onRoute, selection: selection)
    }
}
