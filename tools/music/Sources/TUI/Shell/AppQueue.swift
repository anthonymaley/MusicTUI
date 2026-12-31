// tools/music/Sources/TUI/Shell/AppQueue.swift
import Foundation

/// An app-owned playback queue. macOS 26.x broke `play track N of playlist X`
/// (it drops the playlist context and lets Music's Autoplay bleed into the
/// library at track end), so we no longer rely on Music's native queue for
/// playlists. Instead the app holds the ordered track list and drives playback
/// itself: play one track, let it STOP at its end (requires Music's Autoplay
/// turned off), and the poller advances to the next. This restores the full
/// up/down navigation Apple's regression took away — and is immune to it, since
/// Music is never asked to remember a queue.
struct AppQueue: Codable, Equatable {
    let playlistName: String          // source playlist or internal main-library marker
    let tracks: [TrackListEntry]      // PLAY ORDER; each `.index` = source playlist position
    var currentIndex: Int             // 1-based position in the play order (the `tracks` array)
    /// User-facing Up Next label when the source playlist name isn't presentable —
    /// an album/artist queue plays FROM the main library but should read "Moon Safari".
    /// Defaults to playlistName (a playlist's own name is already user-facing).
    var displayName: String? = nil

    /// Source-playlist position of the currently-playing track (what `play track N
    /// of playlist X` needs). Differs from `currentIndex` once the queue is shuffled.
    var currentSourcePosition: Int { tracks[currentIndex - 1].index }
    /// The name Now Playing shows for the queue (displayName if set, else source).
    var contextLabel: String { displayName ?? playlistName }
}

/// What auto-advance does after a play attempt errors. `step(1)` has already
/// committed the index by the time the play runs, so an unhandled failure used
/// to walk the whole remaining queue (naturalEnd stayed true every tick). The
/// gate bounds that: retry the same track (caller rolls the step back) up to
/// maxRetries, then skip past it so a permanently erroring play can't spin
/// forever. Pure → unit-tested.
enum AdvanceAction: Equatable {
    case retry
    case skip
}

struct AdvanceRetryGate {
    private(set) var failures = 0
    let maxRetries: Int
    init(maxRetries: Int = 3) { self.maxRetries = maxRetries }

    mutating func playSucceeded() { failures = 0 }

    mutating func playFailed() -> AdvanceAction {
        failures += 1
        if failures >= maxRetries { failures = 0; return .skip }
        return .retry
    }
}

/// Thread-safe holder shared between the main loop (selection, next/prev) and the
/// poller thread (auto-advance). Nil when no app-owned queue is active — playback
/// is then album/library/native and the poller falls back to Music's context.
final class AppQueueStore {
    private let lock = NSLock()
    private var queue: AppQueue?
    private var _confirmer: PlayConfirmer?
    private var _macRoute: MacRoutePlayer?
    private var _offRouteSoundGate: ((() throws -> Void) throws -> Void)?
    private var _generation = 0
    /// Monotonic identity bumped ONLY when a queue is set or cleared (not on
    /// `step`/`jump`), so conditional jumps can distinguish the same queue from
    /// a newly replaced queue that happens to share track metadata.
    private var _queueID = 0

    /// C-B3 / G-I4: the final off-route sound mutation (an AppQueue or
    /// hand-off play, the poller's auto-advance) runs through this: under the
    /// shared output lock with the listening session checked fresh
    /// (`RoutingCoordinator.underOutputLockWithNoListenSession`). It throws
    /// (and nothing plays) while a session holds. Nil (every test that
    /// predates it) runs the play as before. The Mac DAC route never uses it:
    /// its transition takes the lock itself and checks the record there.
    var offRouteSoundGate: ((() throws -> Void) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _offRouteSoundGate }
        set { lock.lock(); _offRouteSoundGate = newValue; lock.unlock() }
    }

    /// Runs `play` through the gate (or straight, without one); a refusal is
    /// `.notStarted` with its reason.
    func offRoutePlay(_ play: () -> Bool) -> QueuePlayOutcome {
        guard let gate = offRouteSoundGate else { return play() ? .played : .failed }
        var played = false
        do { try gate { played = play() } } catch {
            return .notStarted((error as? ActionError)?.message ?? error.localizedDescription)
        }
        return played ? .played : .failed
    }

    /// The Mac route's player (`MacRoutePlayer.swift`), when the shell composed
    /// one: queue-entry plays ask it whether they are on the Mac DAC route and,
    /// if so, go through the rate-aware transition. Nil (tests, the CLI): every
    /// play is exactly what it was. Set once at startup.
    var macRoute: MacRoutePlayer? {
        get { lock.lock(); defer { lock.unlock() }; return _macRoute }
        set { lock.lock(); _macRoute = newValue; lock.unlock() }
    }

    /// Moves on every change of the queue (set, clear, step, jump). A rate-aware
    /// play captures it when it starts and its revalidation (under the output
    /// lock) fails if it moved: the queue the play was for is gone, so it plays
    /// nothing.
    var generation: Int { lock.lock(); defer { lock.unlock() }; return _generation }

    /// The shell's play confirmer (`PlayConfirmation.swift`): person-started
    /// plays of this queue are confirmed through it, for the footer warning
    /// only; nothing about how the queue advances depends on it. Nil (tests,
    /// the CLI): plays are not confirmed, exactly as before. Set once at
    /// startup.
    var confirmer: PlayConfirmer? {
        get { lock.lock(); defer { lock.unlock() }; return _confirmer }
        set { lock.lock(); _confirmer = newValue; lock.unlock() }
    }

    func set(_ value: AppQueue?) { lock.lock(); queue = value; _generation += 1; _queueID += 1; lock.unlock() }
    func clear() { set(nil) }
    func read() -> AppQueue? { lock.lock(); defer { lock.unlock() }; return queue }
    var isActive: Bool { read() != nil }

    /// Atomic read of the active queue alongside its unique `_queueID` and
    /// mutation `_generation`, so the poller never pairs old queue contents
    /// with a newer generation from a concurrent `step`/`jump`/`set`.
    func readWithProvenance() -> (queue: AppQueue?, queueID: Int, generation: Int) {
        lock.lock(); defer { lock.unlock() }
        return (queue, _queueID, _generation)
    }

    /// Atomic snapshot of whether an app-owned queue is active, its unique
    /// queue identity (changes on every `set` or `clear`), and its mutation
    /// generation (changes on every `set`, `clear`, `step`, or `jump`).
    func snapshotProvenance() -> (active: Bool, queueID: Int, generation: Int) {
        lock.lock(); defer { lock.unlock() }
        return (queue != nil, _queueID, _generation)
    }

    /// Move the play-order position by `delta`, clamped to the queue. Returns the
    /// (playlist, sourcePosition) to play, or nil if there's no queue or the step
    /// falls off either end.
    func step(_ delta: Int) -> (playlist: String, position: Int)? {
        lock.lock(); defer { lock.unlock() }
        guard var q = queue else { return nil }
        let next = q.currentIndex + delta
        guard next >= 1, next <= q.tracks.count else { return nil }
        q.currentIndex = next
        queue = q
        _generation += 1
        return (q.playlistName, q.currentSourcePosition)
    }

    /// Jump to an absolute 1-based play-order position. Returns (playlist,
    /// sourcePosition) to play, or nil if out of range / no queue.
    func jump(to playOrderPosition: Int) -> (playlist: String, position: Int)? {
        lock.lock(); defer { lock.unlock() }
        guard var q = queue else { return nil }
        guard playOrderPosition >= 1, playOrderPosition <= q.tracks.count else { return nil }
        q.currentIndex = playOrderPosition
        queue = q
        _generation += 1
        return (q.playlistName, q.currentSourcePosition)
    }

    /// What `stepIfMatching` did.
    enum ConditionalStep: Equatable {
        /// Stepped: play `position` of `playlist`; the queue's generation is now
        /// `generation`.
        case moved(playlist: String, position: Int, generation: Int)
        /// The queue is the expected one, and the step falls off its end.
        /// Nothing changed.
        case atEnd
        /// The queue is not the expected one (replaced, cleared, stepped or
        /// jumped since): nothing changed.
        case stale
    }

    /// `step(delta)`, but only if the queue is still `queueID` at
    /// `generation`, checked and applied under one lock acquisition (review
    /// round 2, I1): the poller's natural-end advance can never step a queue
    /// that a new play set, or a Skip or jump moved, after the evidence it
    /// acts on was read.
    func stepIfMatching(queueID: Int, generation: Int, by delta: Int) -> ConditionalStep {
        lock.lock(); defer { lock.unlock() }
        guard _queueID == queueID, _generation == generation, var q = queue else { return .stale }
        let next = q.currentIndex + delta
        guard next >= 1, next <= q.tracks.count else { return .atEnd }
        q.currentIndex = next
        queue = q
        _generation += 1
        return .moved(playlist: q.playlistName, position: q.currentSourcePosition, generation: _generation)
    }

    /// `clear()`, but only if the queue is still `queueID` at `generation`
    /// (one lock acquisition). True when it cleared.
    @discardableResult
    func clearIfMatching(queueID: Int, generation: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard _queueID == queueID, _generation == generation else { return false }
        queue = nil
        _generation += 1
        _queueID += 1
        return true
    }

    /// Atomically validate queue identity and slot track identity before jumping
    /// under a single lock acquisition. Returns nil without mutating the queue if
    /// the queue was cleared, replaced (even with identical track metadata), or
    /// the slot no longer holds `expectedTrackKey`.
    func jumpIfMatching(queueID: Int, to playOrderPosition: Int,
                        expectedTrackKey: String) -> (playlist: String, position: Int)? {
        lock.lock(); defer { lock.unlock() }
        guard _queueID == queueID, var q = queue else { return nil }
        guard playOrderPosition >= 1, playOrderPosition <= q.tracks.count else { return nil }
        let slot = q.tracks[playOrderPosition - 1]
        guard trackKey(title: slot.name, artist: slot.artist) == expectedTrackKey else { return nil }
        q.currentIndex = playOrderPosition
        queue = q
        _generation += 1
        return (q.playlistName, q.currentSourcePosition)
    }
}

/// Play a single track by its 1-based position in a playlist. With Music's
/// Autoplay off this plays the one track and stops at its end, letting the poller
/// drive the next. `current playlist` collapsing to the library (the 26.x bug) is
/// irrelevant here — the app owns the queue, not Music.
///
/// A queue whose source is `persistentIDQueueSource` is addressed by persistent
/// ID instead: `position` is then the entry's identity, and the track is found
/// by it, never by a position or a name (score: data route and output, C-HANDOFF).
@discardableResult
func playQueueTrack(backend: AppleScriptBackend, playlist: String, position: Int) -> Bool {
    (try? backend.runMusicBlocking(queueTrackPlayScript(playlist: playlist, position: position))) != nil
}

/// A queue entry's play, rate-aware on the Mac DAC route (mac-route-plan.md,
/// step P4): on the route it is one `RateAwareTransition` (fence, prepare,
/// revalidate, play, confirm, correct), anywhere else it is `playQueueTrack`
/// unchanged. The queue generation is captured here, after the caller's own
/// `step`/`set`, so a later change of the queue (a newer command in this
/// process) fails the revalidation and plays nothing.
func playQueueEntry(backend: AppleScriptBackend, appQueue: AppQueueStore, playlist: String, position: Int,
                    command: RateCommand = .play) -> QueuePlayOutcome {
    if let route = appQueue.macRoute, route.isOnRoute {
        let generation = appQueue.generation
        return route.play(playlist: playlist, position: position, command: command,
                          subject: RouteSubject(current: appQueue.read()),
                          isCurrent: { appQueue.generation == generation })
    }
    return appQueue.offRoutePlay { playQueueTrack(backend: backend, playlist: playlist, position: position) }
}

/// `playQueueTrack` for a play the PERSON started (honest "Playing",
/// 2026-11-01): the same play, main's script byte for byte, so its success is
/// the play command alone (Codex r4). On a clean exit the requested track is
/// handed to `appQueue.confirmer`, which reads Music, and the requested
/// track's identity for a position play, off this thread, and replaces the
/// footer line with `playNotStartedWarning(title)` if Music does not confirm
/// it. Nothing beyond the play runs here. True means the script exited cleanly, exactly as before;
/// an unconfirmed play is still true, so no caller rolls back or clears a
/// queue Music accepted. False is a script error: nothing is confirmed.
/// `notice` follows the warning, so what the play already said (tracks left
/// out) survives it; `restore` takes the warning's place if Music confirms
/// late while the warning still shows.
///
/// With or without a confirmer, the play is `playQueueTrack`.
@discardableResult
func playRequestedQueueTrack(backend: AppleScriptBackend, appQueue: AppQueueStore, playlist: String,
                             position: Int, title: String, notice: String? = nil,
                             restore: String? = nil, trailer: String? = nil,
                             command: RateCommand = .play) -> Bool {
    guard let confirmer = appQueue.confirmer else {
        return playQueueEntry(backend: backend, appQueue: appQueue, playlist: playlist, position: position,
                              command: command).accepted
    }
    let ticket = confirmer.request()
    let outcome = playQueueEntry(backend: backend, appQueue: appQueue, playlist: playlist, position: position,
                                 command: command)
    guard outcome.accepted else {
        confirmer.abandon(ticket)
        return false
    }
    // A play a newer command superseded played nothing: there is nothing for
    // the confirmer to check, and the newer command confirms its own.
    if outcome == .superseded {
        confirmer.abandon(ticket)
        return true
    }
    let requested: RequestedTrack = playlist == persistentIDQueueSource
        ? .persistentID(persistentIDOfQueueEntry(position))
        : .position(playlist: playlist, index: position)
    confirmer.confirm(ticket, requested: requested, title: title, notice: notice, restore: restore, trailer: trailer)
    return true
}

/// The SpanDAC library hand-off's first play (`AppQueueHandoffPlayer`): the
/// queue's current entry, confirmed under the queue's own title, the one its
/// "Playing '...' on MusicTUI." line names. When the hand-off skipped songs,
/// the warning carries that notice and a late confirmation restores the full
/// line the scene posts (`LibraryProvenance.playingOnMusicTUI(_:report:)`).
func requestedHandoffPlayFirst(backend: AppleScriptBackend,
                               appQueue: AppQueueStore) -> (AppQueue, HandoffPlayReport) -> Bool {
    { queue, report in
        let title = queue.contextLabel
        return playRequestedQueueTrack(backend: backend, appQueue: appQueue, playlist: queue.playlistName,
                                       position: queue.currentSourcePosition, title: title, notice: report.notice,
                                       restore: report.saysAnything
                                           ? LibraryProvenance.playingOnMusicTUI(title, report: report) : nil,
                                       trailer: report.skipTrailer)
    }
}

// MARK: - Entries addressed by persistent ID (C-HANDOFF)
//
// A SpanDAC library play on the MusicTUI output is queued here with each entry
// addressed by its track's persistent ID, so the poller's auto-advance,
// next/previous, Now's jump, shuffle and the end-of-queue continuation all go
// on playing exactly the verified tracks, through the same `(playlist,
// position)` pair every one of them already hands to `playQueueTrack`.
//
// The encoding, stated plainly because it is compact rather than obvious:
// - The queue's `playlistName` is `persistentIDQueueSource`, which no caller
//   ever addresses as a playlist: `playQueueTrack` recognises it exactly.
// - Each entry's `index` (the "source position" slot) holds the persistent ID's
//   64 bits, reinterpreted as `Int`. `persistentIDOfQueueEntry` reads them back.
//   `TrackListEntry` is not this file's to extend, and every consumer already
//   carries `index` through shuffles, jumps and the saved queue untouched.
//
// Why it fails closed (it refuses to play rather than guess):
// - `Int` is 64 bits on every Mac this package builds for (macOS 14 and
//   later), so the reinterpretation round-trips every persistent ID bit for
//   bit; text that is not sixteen hex digits never becomes an entry at all.
// - An entry of this queue is only ever played by `persistentIDPlayScript`,
//   which errors when more than one library track, or no track anywhere, has
//   that identity. There is no position or name fallback.
// - The one possible collision is a user playlist named exactly "Library"
//   plus a NO-BREAK SPACE: its small positions would be read as 64-bit
//   identities, which in practice match no track, so nothing plays.

/// The source name of a queue addressed by persistent ID.
///
/// "Library" plus one trailing NO-BREAK SPACE: `isLibraryContextName` trims
/// whitespace, so the end-of-queue continuation treats it as the library it
/// plays from (`ContinuationSource.bounded`: the queue's own tracks, under its
/// own title) and never looks up a playlist by this name, while it can never
/// equal the explicit `mainLibraryQueueSource` marker used by position-addressed
/// queues (older saved queues may still carry the plain name "Library"). A user
/// playlist named exactly this, played from the Playlists tab, would be
/// misread as identities: every such play would find no track and fail, never
/// play a different one. `MusicTUIHandoffTests` pins both halves.
let persistentIDQueueSource = "Library\u{00A0}"

/// A queue entry addressed by `persistentID` (sixteen hex digits), or nil when
/// it is not one.
func persistentIDQueueEntry(persistentID: String, name: String, artist: String, album: String?) -> TrackListEntry? {
    guard persistentID.count == 16, persistentID.allSatisfy(\.isHexDigit),
          let bits = UInt64(persistentID, radix: 16) else { return nil }
    return TrackListEntry(index: Int(Int64(bitPattern: bits)), name: name, artist: artist, isCurrent: false,
                          album: album)
}

/// The persistent ID a `persistentIDQueueEntry` carries, as sixteen uppercase
/// hex digits (Apple's Music app's own notation).
func persistentIDOfQueueEntry(_ index: Int) -> String {
    String(format: "%016llX", UInt64(bitPattern: Int64(index)))
}

/// Play the one track whose persistent ID is `persistentID`: in the library
/// playlist, or, only when it is not there, the first user playlist holding it
/// (one identity in several playlists is one track). More than one library
/// track, or none anywhere, is an error: nothing plays.
func persistentIDPlayScript(_ persistentID: String) -> String {
    let pid = escapeAppleScriptString(persistentID)
    return """
    set hits to (every track of library playlist 1 whose persistent ID is "\(pid)")
    if (count of hits) > 1 then error "More than one track has this identity." number -2700
    if (count of hits) is 0 then
        repeat with p in (every user playlist)
            try
                set hits to (every track of p whose persistent ID is "\(pid)")
            end try
            if (count of hits) > 0 then exit repeat
        end repeat
    end if
    if (count of hits) is 0 then error "No track has this identity." number -1728
    play item 1 of hits
    """
}

/// Bulk-fetch a playlist's full ordered track list (name + artist per row). Two
/// bulk reads (`tracks 1 thru n`), never per-element, per the perf convention.
func fetchPlaylistTracks(backend: AppleScriptBackend, playlist: String) -> [TrackListEntry] {
    // This reader is for name-addressable user playlists only. Refuse internal
    // markers locally as well as at call sites: shuffling one must fail closed,
    // never turn into a bulk read of the whole main library.
    guard playlist != mainLibraryQueueSource, playlist != persistentIDQueueSource else { return [] }
    let esc = escapeAppleScriptString(playlist)
    guard let raw = try? backend.runMusicBlocking("""
            set fs to (ASCII character 31)
            set total to count of tracks of playlist "\(esc)"
            set output to ""
            if total > 0 then
                set ns to name of tracks 1 thru total of playlist "\(esc)"
                set ars to artist of tracks 1 thru total of playlist "\(esc)"
                set als to album of tracks 1 thru total of playlist "\(esc)"
                repeat with i from 1 to total
                    set output to output & i & fs & (item i of ns) & fs & (item i of ars) & fs & (item i of als)
                    if i < total then set output to output & linefeed
                end repeat
            end if
            return output
        """) else { return [] }
    var out: [TrackListEntry] = []
    for line in raw.components(separatedBy: "\n") where !line.isEmpty {
        let f = line.split(separator: asFieldSep, maxSplits: 3).map(String.init)
        guard f.count >= 3, let idx = Int(f[0]) else { continue }
        out.append(TrackListEntry(index: idx, name: f[1], artist: f[2], isCurrent: false,
                                  album: f.count >= 4 ? f[3] : nil))
    }
    return out
}

/// The error `playlistTrackIDsScript` raises when the playlist's track IDs,
/// read again at the end, differ from the first read.
let playlistIDsChangedError = "playlist ids: tracks changed during the read"

/// `playlistTrackIDsScript`'s whole reply when no playlist has the ID any more.
let playlistMissingReply = "missing"

/// What one read of a playlist by its persistent ID found: its tracks (an
/// empty playlist is an empty list), or no playlist with that ID at all.
enum PlaylistTrackIDsRead: Equatable {
    case tracks([TrackListEntry])
    case missing
}

/// Read the tracks of the playlist whose persistent ID is `playlistID`, in
/// playlist order, as persistent ID + name + artist + album, for a queue
/// addressed by identity (`persistentIDQueueEntry`). The playlist is addressed
/// by its own persistent ID, the one its mark captured from the rail's read
/// (`MarkedItem.playlist`), never by name, so a playlist renamed, or another
/// taking its name, is never read in its place; it is resolved once, and every
/// get goes through that reference. When no playlist has the ID, the reply is
/// `playlistMissingReply` alone: only Music's "no such object" error (-1728)
/// on that one resolve means gone, and any other error still fails the read.
/// One script, four bulk gets (`<prop> of every track of pl`, never
/// `tracks 1 thru n`: of a ONE-track playlist that answers a bare value, not a
/// list, probed live 2026-11-03, and the columns then fail the length check),
/// never a per-track read: the only loop indexes lists already in memory, which
/// sends no Apple Events (the `fetchPlaylistTracks` perf convention). Every
/// column is coerced to a list, so one track compares and indexes as a list.
///
/// The reply opens with the track count, then one line per track:
/// "count<LF>" and "persistentID<FS>name<FS>artist<FS>album<LF>" rows.
/// The count lets the parser tell a torn reply from a short playlist, and the
/// column-length check makes a library that changed between the gets an error.
/// The four gets are four Apple Events, so the IDs are read once more at the
/// end and must equal the first read exactly (`playlistIDsChangedError`). That
/// catches a change to the playlist's tracks that persists across the read,
/// even one that keeps the count. It does not catch every change: tracks
/// changed and changed back between the gets (A to B to A), or a metadata-only
/// edit (a track renamed, its IDs unchanged), can still leave a name, artist or
/// album column from a moment other than the IDs'. That mixes only DISPLAY
/// metadata: the play itself always addresses each track by its ID.
func playlistTrackIDsScript(playlistID: String) -> String {
    let pid = escapeAppleScriptString(playlistID)
    return """
        set fs to (ASCII character 31)
        try
            set pl to (first playlist whose persistent ID is "\(pid)")
        on error number -1728
            return "\(playlistMissingReply)"
        end try
        set total to count of tracks of pl
        set output to (total as text) & linefeed
        if total > 0 then
            set pids to persistent ID of every track of pl
            set ns to name of every track of pl
            set ars to artist of every track of pl
            set als to album of every track of pl
            set pids to pids as list
            set ns to ns as list
            set ars to ars as list
            set als to als as list
            if (count of pids) is not total or (count of ns) is not total or (count of ars) is not total or (count of als) is not total then error "playlist ids: column lengths differ" number 1001
            repeat with i from 1 to total
                set output to output & (item i of pids) & fs & (item i of ns) & fs & (item i of ars) & fs & (item i of als) & linefeed
            end repeat
            set recheck to persistent ID of every track of pl
            set recheck to recheck as list
            considering case
                if recheck is not pids then error "\(playlistIDsChangedError)" number 1002
            end considering
        end if
        return output
        """
}

/// Parse `playlistTrackIDsScript`'s reply into queue entries, in reply order.
/// Pure. Fails closed: nil, never a partial list, when the count line is
/// missing or not a number, the number of rows differs from it (a torn or
/// over-long reply), or any row does not have exactly four fields with a
/// sixteen-hex-digit persistent ID first.
func parsePlaylistTrackIDs(_ raw: String) -> [TrackListEntry]? {
    var lines = raw.components(separatedBy: "\n")
    while lines.last == "" { lines.removeLast() }
    guard let header = lines.first, let count = Int(header), count >= 0 else { return nil }
    let rows = lines.dropFirst()
    guard rows.count == count else { return nil }
    var out: [TrackListEntry] = []
    out.reserveCapacity(count)
    for line in rows {
        let f = line.split(separator: asFieldSep, maxSplits: 4, omittingEmptySubsequences: false).map(String.init)
        guard f.count == 4,
              let entry = persistentIDQueueEntry(persistentID: f[0], name: f[1], artist: f[2], album: f[3])
        else { return nil }
        out.append(entry)
    }
    return out
}

/// `playlistTrackIDsScript`'s reply as a read: `.missing` for exactly
/// `playlistMissingReply` (and nothing after it), else the tracks
/// `parsePlaylistTrackIDs` finds, else nil. Pure.
func parsePlaylistTrackIDsRead(_ raw: String) -> PlaylistTrackIDsRead? {
    var lines = raw.components(separatedBy: "\n")
    while lines.last == "" { lines.removeLast() }
    if lines == [playlistMissingReply] { return .missing }
    return parsePlaylistTrackIDs(raw).map { .tracks($0) }
}

/// The tracks of the playlist whose persistent ID is `playlistID`, as
/// identity-addressed queue entries, in playlist order; `.missing` when no
/// playlist has that ID any more; or nil when the ID is not sixteen hex digits
/// (no script runs), or the read failed, was torn, saw the tracks change
/// (`playlistIDsChangedError`), or returned any malformed ID. An empty
/// playlist is an empty list, not nil.
func fetchPlaylistTrackIDs(backend: AppleScriptBackend, playlistID: String) -> PlaylistTrackIDsRead? {
    guard isPersistentIDText(playlistID),
          let raw = try? backend.runMusicBlocking(playlistTrackIDsScript(playlistID: playlistID), timeout: 30)
    else { return nil }
    return parsePlaylistTrackIDsRead(raw)
}

/// Parse the FS-separated "index<FS>name<FS>artist" lines from
/// `fetchLibraryTracksWithPositions` into rows. Pure, so it's unit-testable.
func parseLibraryTrackPositions(_ raw: String) -> [TrackListEntry] {
    var out: [TrackListEntry] = []
    for line in raw.components(separatedBy: "\n") where !line.isEmpty {
        let f = line.split(separator: asFieldSep, maxSplits: 3).map(String.init)
        guard f.count >= 3, let idx = Int(f[0]) else { continue }
        out.append(TrackListEntry(index: idx, name: f[1], artist: f[2], isCurrent: false,
                                  album: f.count >= 4 ? f[3] : nil))
    }
    return out
}

/// Fetch the library tracks matching an AppleScript `whose` clause, WITH each
/// track's position in the whole-library "Library" playlist — the (playlist,
/// position) an AppQueue needs to drive album/artist playback around the macOS
/// 26.x queue regression. A `repeat` over the filtered set (per-element reads)
/// is fine here: album/artist track counts are small, unlike a full-library bulk
/// read. `whereClause` is an AppleScript boolean over `t`, already escaped by the
/// caller.
func fetchLibraryTracksWithPositions(backend: AppleScriptBackend, whereClause: String) -> [TrackListEntry] {
    let raw = (try? backend.runMusicBlocking("""
            set fs to (ASCII character 31)
            set out to ""
            repeat with t in (every track of library playlist 1 whose \(whereClause))
                set out to out & (index of t) & fs & (name of t) & fs & (artist of t) & fs & (album of t) & linefeed
            end repeat
            return out
        """, timeout: 30)) ?? ""
    return parseLibraryTrackPositions(raw)
}

/// A library track row carrying the album artist (to disambiguate a same-titled
/// album once the strict `whose` clause has missed), the cloud status (to drop
/// tracks Music can't play yet), the disc/track numbers (to play in album
/// order — the `whose` fetch yields Library position order, which can start an
/// album mid-way), and the track's own album title. Parsed from the 8-field
/// album fetch below. 0 for disc/track means Music has no number set.
///
/// `album` exists ONLY to group rows by album identity (§16.6,
/// `groupRowsByAlbum`) before an album resolution decides which single album
/// to play — a bare `album contains "<query>"` where-clause can match many
/// distinct albums, and every matched row must never be treated as one flat
/// set. It defaults to `""` for the song/artist fetches that don't need it,
/// which is indistinguishable from "no album" and therefore always groups as
/// one bucket — exactly today's un-grouped behaviour for those call sites.
struct LibraryAlbumRow: Equatable {
    let index: Int
    let name: String
    let artist: String
    let albumArtist: String
    let cloudStatus: String
    let disc: Int
    let track: Int
    let album: String
    /// The track's persistent ID (sixteen hex digits), read only by the
    /// identity variant of the album read (`persistentIDs: true`); "" otherwise.
    let persistentID: String

    init(index: Int, name: String, artist: String, albumArtist: String, cloudStatus: String,
         disc: Int = 0, track: Int = 0, album: String = "", persistentID: String = "") {
        self.index = index
        self.name = name
        self.artist = artist
        self.albumArtist = albumArtist
        self.cloudStatus = cloudStatus
        self.disc = disc
        self.track = track
        self.album = album
        self.persistentID = persistentID
    }
}

/// Parse "index<FS>name<FS>artist<FS>albumArtist<FS>cloudStatus<FS>disc<FS>track<FS>album"
/// lines (the album fetch output) into rows. Empty fields are preserved (a track
/// with no album artist keeps its column) so the eight fields stay aligned;
/// malformed lines (non-numeric index/disc/track or wrong field count — including
/// the pre-§16.6 seven-field shape, now rejected) are dropped. Pure → unit-tested.
func parseLibraryAlbumRows(_ raw: String) -> [LibraryAlbumRow] {
    var out: [LibraryAlbumRow] = []
    for line in raw.components(separatedBy: "\n") where !line.isEmpty {
        let f = line.split(separator: asFieldSep, maxSplits: 7, omittingEmptySubsequences: false).map(String.init)
        guard f.count == 8, let idx = Int(f[0]), let disc = Int(f[5]), let track = Int(f[6]) else { continue }
        out.append(LibraryAlbumRow(index: idx, name: f[1], artist: f[2], albumArtist: f[3], cloudStatus: f[4],
                                   disc: disc, track: track, album: f[7]))
    }
    return out
}

/// The identity variant of `parseLibraryAlbumRows`: nine fields, the eighth
/// being the album and the ninth the track's persistent ID (sixteen hex digits).
/// Fails closed: it returns nil, never a shorter list, when ANY non-empty line
/// is malformed (wrong field count, non-numeric index/disc/track, or an ID that
/// is not sixteen hex digits), because a dropped row is a track silently missing
/// from an identity-addressed queue. An empty reply is an empty list (no match).
func parseLibraryAlbumRowsWithIDs(_ raw: String) -> [LibraryAlbumRow]? {
    var out: [LibraryAlbumRow] = []
    for line in raw.components(separatedBy: "\n") where !line.isEmpty {
        let f = line.split(separator: asFieldSep, maxSplits: 8, omittingEmptySubsequences: false).map(String.init)
        guard f.count == 9, let idx = Int(f[0]), let disc = Int(f[5]), let track = Int(f[6]),
              isPersistentIDText(f[8]) else { return nil }
        out.append(LibraryAlbumRow(index: idx, name: f[1], artist: f[2], albumArtist: f[3], cloudStatus: f[4],
                                   disc: disc, track: track, album: f[7], persistentID: f[8]))
    }
    return out
}

/// Whether `s` is a persistent ID `persistentIDQueueEntry` would accept.
func isPersistentIDText(_ s: String) -> Bool {
    s.count == 16 && s.allSatisfy(\.isHexDigit)
}

/// Album play order for resolved rows: disc, then track number, with the fetch
/// order breaking ties only. A disc of 0 counts as disc 1 (an unset disc is the
/// only/first disc, not one before it); a track of 0 can't be placed, so those
/// rows follow the numbered ones in fetched order. Sorted over enumerated
/// offsets because Swift's sort is not documented stable.
func sortRowsByAlbumOrder(_ rows: [LibraryAlbumRow]) -> [LibraryAlbumRow] {
    func key(_ r: LibraryAlbumRow, _ offset: Int) -> (Int, Int, Int) {
        (r.disc <= 0 ? 1 : r.disc, r.track <= 0 ? Int.max : r.track, offset)
    }
    return rows.enumerated()
        .sorted { key($0.element, $0.offset) < key($1.element, $1.offset) }
        .map(\.element)
}

/// Whether Music can actually play a track with this cloud status. A denylist, NOT
/// an allowlist: local-file tracks report "unknown"/other statuses and must stay
/// playable, so only genuinely-unavailable statuses are excluded. "prerelease" was
/// verified live (on the pre-release "Mere Mortals", `play track` silently no-ops on
/// it); "removed"/"no longer available" are unavailable by definition. Pure → tested.
func isPlayableCloudStatus(_ status: String) -> Bool {
    let unplayable: Set<String> = ["prerelease", "removed", "no longer available"]
    return !unplayable.contains(status.lowercased().trimmingCharacters(in: .whitespaces))
}

/// Fold the punctuation that separates a multi-artist credit so Apple Music's
/// display form ("A, B") and the local library's stored form ("A & B") compare
/// equal: lowercase, turn "&"/"," into spaces, collapse whitespace. Deliberately
/// does NOT fold the word "and" — it appears inside real titles and single names,
/// so folding it would over-match. Pure → unit-tested.
///
/// Whitespace means EVERY `Character.isWhitespace`, not the three ASCII ones
/// this used to split on. Anthony, 2026-09-03: the whole class is intentionally
/// equivalent. A no-break space, a narrow no-break space and an ideographic
/// space all occur in real music metadata, and a carriage return was not
/// handled either. §19's credit rule is untouched: this widens what counts as a
/// separator and changes nothing about the `&`/`,` folding or the literal
/// string equality the rule rests on.
func normalizeCredit(_ s: String) -> String {
    let swapped = s.lowercased()
        .replacingOccurrences(of: "&", with: " ")
        .replacingOccurrences(of: ",", with: " ")
    return swapped.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
}

/// Fold an album title for exact-match comparison: lowercase, trim, collapse
/// internal whitespace. Deliberately simpler than `normalizeCredit` — an album
/// title's punctuation ("Rock & Roll") is part of its identity, unlike a
/// multi-artist credit string, so it is not folded away here. Pure → tested.
/// Splits on the full `Character.isWhitespace` class, as `normalizeCredit`
/// does; that asymmetry with punctuation is the deliberate part.
func normalizeAlbumTitle(_ s: String) -> String {
    s.lowercased()
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .split(whereSeparator: { $0.isWhitespace })
        .joined(separator: " ")
}

/// One distinct album within a set of matched rows, identified by its
/// normalised (album title, album artist) pair. `displayName` keeps the
/// first UN-normalised album title seen, for an honest ambiguity message.
struct AlbumGroup: Equatable {
    let displayName: String
    let rows: [LibraryAlbumRow]
}

/// Group library rows by album identity — normalised album title AND
/// normalised album artist, so two genuinely different albums that merely
/// share a title (by different artists) are never merged, while punctuation
/// drift in the album-artist credit (the same drift `normalizeCredit`
/// tolerates everywhere else in this file) never splits one album in two.
///
/// §16.6: `music play --album "live"` runs a bare `album contains "live"`
/// fetch, which can and does match many distinct albums. This is what makes
/// that fact visible to `decideAlbumPlay` BEFORE a container is built from
/// the flattened row set — the bug this exists to close. Order-preserving,
/// so an ambiguity error message lists albums in a stable, deterministic
/// order. Pure → unit-tested.
func groupRowsByAlbum(_ rows: [LibraryAlbumRow]) -> [AlbumGroup] {
    var order: [String] = []
    var buckets: [String: [LibraryAlbumRow]] = [:]
    var display: [String: String] = [:]
    for r in rows {
        let key = normalizeAlbumTitle(r.album) + "\u{1}" + normalizeCredit(r.albumArtist)
        if buckets[key] == nil {
            order.append(key)
            display[key] = r.album
        }
        buckets[key, default: []].append(r)
    }
    let fineGroups = order.map { AlbumGroup(displayName: display[$0] ?? "", rows: buckets[$0] ?? []) }
    return collapseCompatibleAlbumArtistGroups(fineGroups)
}

/// §19 (corrects §16.6's grouping and supersedes §17.3's/§18.3's own
/// description of it, both now stale): collapse groups that share a
/// normalised album title when their EFFECTIVE album-artist credits — a
/// group's own credit, or its rows' track-artist fallback per §18.3 when
/// that credit is empty — are literally EQUAL as normalised strings.
/// Neither an empty credit nor a subset/containment relation is compatible
/// any more; see `albumArtistCreditsAreCompatible` and `creditsAreCompatible`
/// below for why. The album-artist field is not reliably uniform within one
/// real album: it is commonly empty on locally added tracks and drifts on
/// compilations and classical releases, so the fine-grained (title,
/// album-artist) grouping above can split one genuine album into two groups
/// and return an unactionable `.ambiguous` naming the same title twice.
/// Groups whose credits are genuinely different stay split, because two
/// different albums may legitimately share a title (`--artist` resolves
/// that case).
///
/// All-or-nothing per title bucket: if ANY pair of credits in a same-titled
/// bucket is incompatible, nothing in that bucket merges. This is
/// deliberately conservative — it never lets an incompatible pair merge
/// through a third, mutually-compatible group — at the cost of not
/// collapsing a compatible subset when an unrelated album also shares the
/// title. That trade favours the same asymmetry as the rest of this feature:
/// a wrongly-kept-split album is a solvable `--artist` prompt; a wrongly
/// merged one seeds the container with the wrong tracks. Consistent with
/// `selectAlbumTracks`'s existing tolerance for per-track soloist credits
/// (a singleton album-artist set plays whole). Order-preserving. Pure →
/// unit-tested.
func collapseCompatibleAlbumArtistGroups(_ groups: [AlbumGroup]) -> [AlbumGroup] {
    var titleOrder: [String] = []
    var byTitle: [String: [AlbumGroup]] = [:]
    for g in groups {
        let titleKey = normalizeAlbumTitle(g.displayName)
        if byTitle[titleKey] == nil { titleOrder.append(titleKey) }
        byTitle[titleKey, default: []].append(g)
    }
    var result: [AlbumGroup] = []
    for titleKey in titleOrder {
        let bucket = byTitle[titleKey] ?? []
        if bucket.count > 1, albumArtistCreditsAreCompatible(bucket) {
            result.append(AlbumGroup(displayName: bucket[0].displayName, rows: bucket.flatMap { $0.rows }))
        } else {
            result.append(contentsOf: bucket)
        }
    }
    return result
}

/// Whether every pair of these groups' album-artist credits is compatible:
/// their `effectiveAlbumArtistCredit`s are strictly EQUAL after the §18.3
/// track-artist fallback runs (§19; corrects §17.3's/§18.3's subset arm,
/// which is now closed). Containment used to pass a pair when one credit's
/// tokens were a subset of the other's, on the reasoning that "Queen"
/// folding into "Queen & David Bowie" is overwhelmingly a drifted
/// collaboration credit — but the predicate cannot distinguish that shape
/// from two different artists whose names happen to be token-prefixes of
/// one another ("Queen" vs. "Queen Latifah"), so containment is rejected:
/// it is not identity. The accepted cost is the collaboration case itself —
/// "Queen" against "Queen & David Bowie" now produces an `.ambiguous`
/// prompt that no `--artist` value resolves (§19.4): `--artist "Queen"`
/// still matches both groups (`albumArtistFilter` narrows the fetch, it does
/// not disambiguate the regrouped result), and `--artist "David Bowie"`
/// matches only one, so it would silently play a partial album rather than
/// fixing anything. The real remedy is correcting the drifted credit in
/// Music; the CLI will not merge it speculatively. Each group here is
/// already homogeneous on `normalizeCredit(albumArtist)` (that's what
/// fine-grained grouping partitioned on), so `effectiveAlbumArtistCredit`
/// represents the whole group.
func albumArtistCreditsAreCompatible(_ groups: [AlbumGroup]) -> Bool {
    let credits = groups.map(effectiveAlbumArtistCredit)
    guard credits.count > 1 else { return true }
    for i in 0..<(credits.count - 1) {
        for j in (i + 1)..<credits.count where !creditsAreCompatible(credits[i], credits[j]) {
            return false
        }
    }
    return true
}

/// §18.3 (corrects §17.3's empty arm): a group's own album-artist credit,
/// falling back to its rows' TRACK artist when that credit is empty — the
/// idiom `selectArtistTracks` already uses when matching on either credit.
///
/// §17.3 treated an empty album-artist credit as compatible with anything,
/// on the reasoning that a locally added track commonly has no album-artist
/// tag. That reasoning holds for the collapse itself, but the compatibility
/// TEST it fed read absence of evidence as evidence of sameness: in a
/// two-group title bucket the empty group is the only counterparty, so
/// nothing could ever contradict it, and a locally ripped *Greatest Hits*
/// with a blank album artist would merge with ANY other *Greatest Hits*,
/// including one by an entirely different artist.
///
/// The fix keeps the same reasoning but demands it point at real evidence: a
/// blank album-artist tag is not itself proof of a match, but the row's
/// track-artist tag usually still is — a locally ripped *Moon Safari* keeps
/// "Air" in its track artist even with a blank album artist. If every row in
/// the group agrees on one normalised track artist, that becomes the
/// group's effective credit; if the group's rows disagree (or are also
/// blank), there is genuinely no evidence, and this returns "" — which,
/// after this fix, `creditsAreCompatible` no longer treats as compatible
/// with everything. Pure → tested.
func effectiveAlbumArtistCredit(_ group: AlbumGroup) -> String {
    let ownCredit = normalizeCredit(group.rows.first?.albumArtist ?? "")
    guard ownCredit.isEmpty else { return ownCredit }
    let trackArtists = Set(group.rows.map { normalizeCredit($0.artist) }.filter { !$0.isEmpty })
    guard trackArtists.count == 1, let only = trackArtists.first else { return "" }
    return only
}

/// §19 (corrects §18.3's and §17.3's subset arm): two nonempty effective
/// credits are compatible only when they are strictly EQUAL. §18.3 already
/// closed the empty-credit arm here — an empty credit is no longer
/// automatically compatible with everything; `effectiveAlbumArtistCredit`
/// above is where "empty" gets its one real chance to resolve to actual
/// evidence (the group's track artist), and a credit that reaches this
/// function still empty stays incompatible.
///
/// The subset arm used to pass a pair when one credit's tokens were a subset
/// of the other's, on the reasoning that "Queen" folding into "Queen & David
/// Bowie" is overwhelmingly a drifted credit for one collaborative album.
/// That reasoning covers collaboration drift, but the predicate cannot tell
/// it apart from a token-prefix pair of two genuinely different single
/// artists: `{"queen"}` is a subset of `{"queen", "latifah"}`, so *Greatest
/// Hits* by Queen and *Greatest Hits* by Queen Latifah collapsed into one
/// group and seeded one container with both albums — bounded and silent,
/// with no ambiguity prompt, violating the hard invariant that a container
/// must never silently hold more than one album. Containment is not
/// identity, so it is rejected here for the same reason §18.3 rejected
/// "empty means compatible": absence of a distinguishing signal is not
/// evidence of sameness. The accepted cost is that genuine collaboration
/// drift now surfaces as `.ambiguous` too, and — unlike the case §19
/// defends — no `--artist` value reassembles it (§19.4): any value either
/// still matches every drifted group (ambiguity persists) or matches only
/// some of them (a partial album plays, silently). A prompt the user can
/// act on by fixing the metadata in Music beats a container holding an
/// album they did not ask for.
private func creditsAreCompatible(_ a: String, _ b: String) -> Bool {
    guard !a.isEmpty, !b.isEmpty else { return false }
    return a == b
}

/// Pick an album's tracks from a title-only library fetch, resolving the artist in
/// Swift when the strict album+artist `whose` clause missed — Apple Music's display
/// credit having drifted from the stored album artist (comma vs ampersand, seen live
/// on the pre-release "Mere Mortals") or per-track soloist credits. One album-artist
/// group → play all of it (no ambiguity). A genuine same-title collision → the group
/// whose album artist matches the requested one (punctuation-tolerant); if none
/// matches, refuse to guess and return [] so the caller errors rather than plays the
/// wrong album. Pure → unit-tested.
func selectAlbumTracks(_ rows: [LibraryAlbumRow], requestedArtist: String) -> [LibraryAlbumRow] {
    guard !rows.isEmpty else { return [] }
    var groups: [String] = []
    for r in rows where !groups.contains(r.albumArtist) { groups.append(r.albumArtist) }
    if groups.count == 1 { return rows }
    let want = normalizeCredit(requestedArtist)
    guard let hit = groups.first(where: { normalizeCredit($0) == want }) else { return [] }
    return rows.filter { $0.albumArtist == hit }
}

/// The leading artist in a credit string, used only to build a loose `contains`
/// pre-filter for the artist fallback fetch. "A, B & C" and "A & B" both yield "A",
/// which is what lets one AppleScript clause reach every punctuation variant of a
/// credit. Pure → unit-tested.
func primaryCreditComponent(_ credit: String) -> String {
    let first = credit.split(whereSeparator: { $0 == "," || $0 == "&" }).first.map(String.init) ?? ""
    return first.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Keep the rows belonging to one artist as the REST-sourced Artists list names them.
/// A track belongs if either its own credit or its album artist folds to the requested
/// one: the first catches compilations (album artist "Various Artists"), the second
/// catches classical and collaborative albums where every track credits a different
/// soloist but the album artist is uniform — the live "Mere Mortals" case, where four
/// distinct track artists share one album artist. Exact after folding on purpose: the
/// `contains` pre-filter is loose, so this is what stops "Floating Points" swallowing
/// every collaboration it leads. Pure → unit-tested.
func selectArtistTracks(_ rows: [LibraryAlbumRow], requestedArtist: String) -> [LibraryAlbumRow] {
    let want = normalizeCredit(requestedArtist)
    return rows.filter { normalizeCredit($0.artist) == want || normalizeCredit($0.albumArtist) == want }
}

/// Pick one song from a title-scoped fetch, resolving the artist punctuation-tolerantly.
/// Refuses rather than guesses when nothing folds — same rule as selectAlbumTracks, so
/// a same-titled song by someone else never plays in place of the one asked for.
/// Pure → unit-tested.
func selectSongTrack(_ rows: [LibraryAlbumRow], requestedArtist: String) -> LibraryAlbumRow? {
    let want = normalizeCredit(requestedArtist)
    return rows.first { normalizeCredit($0.artist) == want || normalizeCredit($0.albumArtist) == want }
}

/// Resolve every library track for one artist, tolerating the drift between the
/// Artists list's REST display credit and the library's stored credits. Strict
/// `artist is` first (unchanged fast path, so nothing that plays today can regress),
/// then a loose `contains` fetch on the primary credit component narrowed in Swift.
/// Drops tracks Music silently refuses to play — the pre-release layer of the same
/// bug, which bites here exactly as it did for albums. A read that fails at either
/// step is reported as `.readFailure`: a strict read that did not answer is not an
/// empty one, so it never falls through to the loose fetch.
func resolveArtistPlaybackTracks(backend: AppleScriptBackend, artist: String) -> AlbumResolution {
    let escArtist = escapeAppleScriptString(artist)
    guard let strict = fetchLibraryAlbumRows(backend: backend, whereClause: "artist is \"\(escArtist)\"") else {
        return .readFailure
    }
    var matched = strict
    if matched.isEmpty {
        let primary = primaryCreditComponent(artist)
        if !primary.isEmpty {
            let escPrimary = escapeAppleScriptString(primary)
            guard let loose = fetchLibraryAlbumRows(
                backend: backend,
                whereClause: "artist contains \"\(escPrimary)\" or album artist contains \"\(escPrimary)\"")
            else { return .readFailure }
            matched = selectArtistTracks(loose, requestedArtist: artist)
        }
    }
    let playable = matched.filter { isPlayableCloudStatus($0.cloudStatus) }
        .map { TrackListEntry(index: $0.index, name: $0.name, artist: $0.artist, isCurrent: false,
                              album: $0.album) }
    return AlbumResolution(tracks: playable, matched: matched.count)
}

/// The rows one Artists-list row lists, by the list's own rule: credit (album
/// artist, else artist) equal to `credit` EXACTLY, and a non-empty album, which is
/// what `groupLibraryArtists` and `groupLibraryArtistAlbums` group by. Exact on
/// purpose: Music's `is` ignores case, so the fetch for "Groove Armada" also
/// returns the 36 tracks credited "groove armada", which the list shows as a
/// separate row (measured 2026-10-27). `trackRange` is the Artists view's tier
/// (`ArtistFilterMode.trackRange`): an album is kept only when its row count, every
/// row and not only the playable ones, is in range, which is the count the drill-in
/// scopes by. Pure → unit-tested.
func selectListedArtistTracks(_ rows: [LibraryAlbumRow], credit: String,
                              trackRange: ClosedRange<Int>? = nil) -> [LibraryAlbumRow] {
    let listed = rows.filter { !$0.album.isEmpty && ($0.albumArtist.isEmpty ? $0.artist : $0.albumArtist) == credit }
    guard let trackRange else { return listed }
    let counts = Dictionary(listed.map { ($0.album, 1) }, uniquingKeysWith: +)
    return listed.filter { trackRange.contains(counts[$0.album] ?? 0) }
}

/// One artist's rows in the order the drill-in shows them: albums sorted as
/// `groupLibraryAlbums` sorts them (name, case-insensitively; first fetched breaks
/// ties), each album in disc/track order. Pure → unit-tested.
func sortRowsByListedAlbumOrder(_ rows: [LibraryAlbumRow]) -> [LibraryAlbumRow] {
    var order: [String] = []
    var byAlbum: [String: [LibraryAlbumRow]] = [:]
    for row in rows {
        if byAlbum[row.album] == nil { order.append(row.album) }
        byAlbum[row.album, default: []].append(row)
    }
    return order.enumerated()
        .sorted { lhs, rhs in
            let byName = lhs.element.localizedCaseInsensitiveCompare(rhs.element)
            if byName != .orderedSame { return byName == .orderedAscending }
            return lhs.offset < rhs.offset
        }
        .flatMap { sortRowsByAlbumOrder(byAlbum[$0.element] ?? []) }
}

/// The fetch for one Artists-list row: a superset of its rows (case-insensitive),
/// narrowed exactly by `selectListedArtistTracks`. Pure → unit-tested.
func listedArtistWhereClause(credit: String) -> String {
    let esc = escapeAppleScriptString(credit)
    return "album artist is \"\(esc)\" or (album artist is \"\" and artist is \"\(esc)\")"
}

/// Resolve an Artists-list row for `p`/`s`: exactly the tracks of the albums that
/// row lists, in listed order (ruling 2026-10-27 15:04: playing an artist plays
/// exactly the albums listed under them). `resolveArtistPlaybackTracks` matched
/// the TRACK artist, so 156 of 740 rows played a set other than the one shown
/// (Four Tet missed his 26-track DJ mix). The CLI's `--artist` keeps that
/// resolver: there the name is a performer typed by hand, not a list credit.
func resolveListedArtistPlaybackTracks(backend: AppleScriptBackend, credit: String,
                                       trackRange: ClosedRange<Int>? = nil) -> AlbumResolution {
    guard let fetched = fetchLibraryAlbumRows(backend: backend, whereClause: listedArtistWhereClause(credit: credit))
    else { return .readFailure }
    let matched = selectListedArtistTracks(fetched, credit: credit, trackRange: trackRange)
    let playable = sortRowsByListedAlbumOrder(matched).filter { isPlayableCloudStatus($0.cloudStatus) }
        .map { TrackListEntry(index: $0.index, name: $0.name, artist: $0.artist, isCurrent: false,
                              album: $0.album) }
    return AlbumResolution(tracks: playable, matched: matched.count)
}

/// Resolve a single library song the same way: strict title+artist first, then a
/// title-only fetch disambiguated in Swift. A failed read at either step is
/// `.readFailure`, never a fall-through.
func resolveSongPlaybackTrack(backend: AppleScriptBackend, title: String, artist: String) -> AlbumResolution {
    let escTitle = escapeAppleScriptString(title)
    let escArtist = escapeAppleScriptString(artist)
    guard let strict = fetchLibraryAlbumRows(
        backend: backend, whereClause: "name is \"\(escTitle)\" and artist is \"\(escArtist)\"")
    else { return .readFailure }
    var row = strict.first
    if row == nil {
        guard let byTitle = fetchLibraryAlbumRows(backend: backend, whereClause: "name is \"\(escTitle)\"")
        else { return .readFailure }
        row = selectSongTrack(byTitle, requestedArtist: artist)
    }
    guard let hit = row else { return AlbumResolution(tracks: [], matched: 0) }
    let playable = isPlayableCloudStatus(hit.cloudStatus)
        ? [TrackListEntry(index: hit.index, name: hit.name, artist: hit.artist, isCurrent: false,
                          album: hit.album)]
        : []
    return AlbumResolution(tracks: playable, matched: 1)
}

/// Fetch library tracks matching a `whose` clause, WITH each track's play-order
/// position, album artist, cloud status, and disc/track numbers — the richer read
/// the album resolver needs to disambiguate a drifted artist credit, drop tracks
/// Music can't play, and queue in album order.
///
/// Returns nil when the read FAILED (script error or watchdog timeout) and [] when
/// Music answered with no matches. Those are different answers: collapsing them
/// with `try? ... ?? ""` is what made a timed-out Radiohead read say "Couldn't
/// load" as if the artist were not in the library (2026-09-23).
///
/// The script is `libraryAlbumRowsScript`, a bulk read. The per-element shape it
/// replaced (one Apple Event per property per track) was justified by "album
/// track counts are small", which is false for an artist: 295 Radiohead rows
/// took 46.5s against the 30s watchdog. See that function for the measurements.
/// The watchdog stays at 30s: the bulk read measured 0.3s.
func fetchLibraryAlbumRows(backend: AppleScriptBackend, whereClause: String) -> [LibraryAlbumRow]? {
    guard let raw = try? backend.runMusicBlocking(libraryAlbumRowsScript(whereClause: whereClause), timeout: 30) else { return nil }
    return parseLibraryAlbumRows(raw)
}

/// The album-rows read as COLUMNS: each property is one bulk get of
/// `<prop> of every track of library playlist 1 whose <clause>` (one Apple Event
/// per column, the LibraryIndex idiom), and the eight-field line format
/// `parseLibraryAlbumRows` reads is assembled in AppleScript by indexing the
/// in-memory lists, which sends no Apple Events.
///
/// Field semantics match the per-track loop it replaced, byte for byte (diffed
/// live 2026-09-23 on `album is "In Rainbows"` and `artist is "Radiohead"`):
/// cloud status is coerced to text per row and defaults to "unknown" when that
/// fails; disc and track default to 0 and album to "" only in the per-track
/// fallback. Cloud status, disc, track and album can throw on some local files,
/// so each of those bulk reads is guarded, and if one throws THAT column alone
/// falls back to the old guarded per-track read. Columns of different lengths
/// (the library changed between gets, or a fallback saw a different set) raise
/// an error, which the caller reports as a failed read: a misaligned row would
/// pair one track's index with another's name, and play the wrong thing.
///
/// Equal lengths are not enough: every column re-evaluates the `whose`, so a
/// change that keeps the count (a replace or reorder during a cloud sync) would
/// still misalign rows. So the set's `database ID`s are read in bulk before the
/// first column and again after the last one (after any per-column fallback),
/// and anything but an identical list raises the same kind of error. Capturing
/// the track list once instead does not work: a bulk property get on a captured
/// list fails in Music ("Can't get name of {shared track id ...}"), and per-item
/// reads are the slow path this replaces. The ids are not part of the output.
///
/// The `count` guard comes first because a bulk property get of an EMPTY `whose`
/// set is not an empty list: Music raises -1728 ("Can't get index of every
/// track ... whose ..."), probed live 2026-09-23. Without the guard every "no
/// match" would read as a failure and the strict-then-loose fallbacks would stop
/// falling back. `count` of the same set answers 0. A single match still comes
/// back as a one-item list.
///
/// Measured 2026-09-23 via osascript on this library: `artist is "Radiohead"`
/// (295 rows) 0.32s, against 46.5s for the per-track loop, which is past the 30s
/// watchdog; `album is "In Rainbows"` (19 rows) 0.33s against 2.9s.
///
/// `persistentIDs: true` adds one more guarded column, `persistent ID`, as a
/// ninth field (read by `parseLibraryAlbumRowsWithIDs`) and one more length
/// check; with the default `false` the script text is exactly the eight-field
/// read every existing caller uses.
func libraryAlbumRowsScript(whereClause: String, persistentIDs: Bool = false) -> String {
    let hits = "every track of library playlist 1 whose \(whereClause)"
    func guarded(_ list: String, _ prop: String, _ item: String, _ fallback: String, _ read: String) -> String {
        """
        set \(list) to missing value
        try
            set \(list) to (\(prop) of \(hits))
        end try
        if \(list) is missing value then
            set \(list) to {}
            repeat with t in (\(hits))
                set \(item) to \(fallback)
                try
                    set \(item) to \(read)
                end try
                set end of \(list) to \(item)
            end repeat
        end if
        """
    }
    let pidColumn = persistentIDs ? "\n" + guarded("pids", "persistent ID", "pidText", "\"\"", "(persistent ID of t)") : ""
    let pidCountCheck = persistentIDs ? " or (count of pids) is not n" : ""
    let pidField = persistentIDs ? " & fs & (item i of pids)" : ""
    return """
        set fs to (ASCII character 31)
        if (count of (\(hits))) is 0 then return ""
        set idsBefore to (database ID of \(hits))
        set ixs to (index of \(hits))
        set ns to (name of \(hits))
        set ars to (artist of \(hits))
        set aas to (album artist of \(hits))
        set n to (count of ixs)
        \(guarded("css", "cloud status", "cs", "\"unknown\"", "(cloud status of t as text)"))
        \(guarded("dns", "disc number", "dn", "0", "(disc number of t)"))
        \(guarded("tns", "track number", "tn", "0", "(track number of t)"))
        \(guarded("als", "album", "al", "\"\"", "(album of t)"))\(pidColumn)
        set idsAfter to (database ID of \(hits))
        if idsAfter is not idsBefore then error "album rows: the matching tracks changed during the read" number 1002
        if (count of ns) is not n or (count of ars) is not n or (count of aas) is not n or (count of css) is not n or (count of dns) is not n or (count of tns) is not n or (count of als) is not n\(pidCountCheck) then error "album rows: column lengths differ" number 1001
        set outLines to {}
        repeat with i from 1 to n
            set cs to "unknown"
            try
                set cs to ((item i of css) as text)
            end try
            set end of outLines to "" & (item i of ixs) & fs & (item i of ns) & fs & (item i of ars) & fs & (item i of aas) & fs & cs & fs & (item i of dns) & fs & (item i of tns) & fs & (item i of als)\(pidField) & linefeed
        end repeat
        set astid to AppleScript's text item delimiters
        set AppleScript's text item delimiters to ""
        set out to outLines as text
        set AppleScript's text item delimiters to astid
        return out
        """
}

/// The outcome of resolving an album for playback: the ordered tracks that can
/// actually play, plus how many tracks the album matched before the playability
/// filter — so the caller can report "playing N of M" when a pre-release album has
/// only some of its movements available yet.
///
/// `readFailed` is true when the library read itself did not answer (script error
/// or timeout). It is not "matched nothing": the caller says Music didn't answer,
/// not that the item is missing.
struct AlbumResolution: Equatable {
    let tracks: [TrackListEntry]
    let matched: Int
    var readFailed: Bool = false

    static let readFailure = AlbumResolution(tracks: [], matched: 0, readFailed: true)
}

/// What to say when a library read did not answer. Shared by the TUI and CLI.
func libraryReadFailedMessage(_ name: String) -> String {
    "Music didn't answer while reading '\(name)'. Try again."
}

/// The footer message for a resolution with nothing to play: the read-failure
/// message when the read failed, else `unavailable` when tracks matched but none
/// can play yet, else `notFound`. Pure → unit-tested.
func emptyResolutionMessage(_ res: AlbumResolution, name: String,
                            unavailable: String, notFound: String) -> String {
    if res.readFailed { return libraryReadFailedMessage(name) }
    return res.matched > 0 ? unavailable : notFound
}

/// Resolve an album for playback (shared with the tracklist preview so the two never
/// diverge). Try the strict album+artist clause first — unchanged for the common
/// case, and it still disambiguates a same-titled album when the artist DOES match.
/// Only if that matches nothing fall back to matching by album title alone and
/// resolving the artist in Swift (selectAlbumTracks), so no album that plays today can
/// regress. Either way, drop tracks Music can't play yet (pre-release/removed), which
/// otherwise make `play track` silently no-op; `matched` keeps the pre-filter count
/// for the "N of M" message.
func resolveAlbumPlaybackTracks(backend: AppleScriptBackend, title: String, artist: String) -> AlbumResolution {
    guard let matched = resolveAlbumRows(title: title, artist: artist, read: {
        fetchLibraryAlbumRows(backend: backend, whereClause: $0)
    }) else { return .readFailure }
    return orderedPlayableAlbumTracks(matched)
}

/// `resolveAlbumPlaybackTracks`, with each track addressed by its persistent ID:
/// the same strict-then-title-only matching (`resolveAlbumRows`), the same album
/// order and the same playability filter (`orderedPlayableAlbumRows` is
/// shared), but the library read carries each track's persistent ID, and every
/// returned entry is a `persistentIDQueueEntry`. Fails closed: a read that
/// failed, or any row whose ID is not a persistent ID, is `.readFailure`, never
/// a shorter list. `matched` is the pre-filter count, as everywhere.
func resolveAlbumPlaybackTrackIDs(backend: AppleScriptBackend, title: String, artist: String) -> AlbumResolution {
    guard let matched = resolveAlbumRows(title: title, artist: artist, read: { clause in
        guard let raw = try? backend.runMusicBlocking(
            libraryAlbumRowsScript(whereClause: clause, persistentIDs: true), timeout: 30)
        else { return nil }
        return parseLibraryAlbumRowsWithIDs(raw)
    }) else { return .readFailure }
    var entries: [TrackListEntry] = []
    for row in orderedPlayableAlbumRows(matched) {
        guard let entry = persistentIDQueueEntry(persistentID: row.persistentID, name: row.name,
                                                 artist: row.artist, album: row.album) else { return .readFailure }
        entries.append(entry)
    }
    return AlbumResolution(tracks: entries, matched: matched.count)
}

/// The one copy of the album matching: try the strict album+artist clause, and
/// only if it matches nothing fall back to the title-only clause with the artist
/// resolved in Swift (`selectAlbumTracks`). `read` runs a `whose` clause and
/// answers nil when the read failed; a failed strict read never reaches the
/// fallback. Returns nil when a read failed, else the matched rows (unsorted,
/// unfiltered).
private func resolveAlbumRows(title: String, artist: String,
                              read: (String) -> [LibraryAlbumRow]?) -> [LibraryAlbumRow]? {
    let escTitle = escapeAppleScriptString(title)
    let escArtist = escapeAppleScriptString(artist)
    guard let strict = read(
        "album is \"\(escTitle)\" and (artist is \"\(escArtist)\" or album artist is \"\(escArtist)\")")
    else { return nil }
    // Strict is already artist-scoped by the clause; only the title-only fallback
    // needs Swift-side disambiguation. A failed strict read never reaches it.
    if !strict.isEmpty { return strict }
    guard let byTitle = read("album is \"\(escTitle)\"") else { return nil }
    return selectAlbumTracks(byTitle, requestedArtist: artist)
}

/// The album resolver's single exit, shared by the strict and fallback paths:
/// sort into album order FIRST (the `whose` fetch yields Library position order,
/// which can start an album mid-way), then drop tracks Music can't play yet.
/// `matched` keeps the pre-filter count so "Playing N of M" is unaffected.
func orderedPlayableAlbumTracks(_ matched: [LibraryAlbumRow]) -> AlbumResolution {
    let playable = orderedPlayableAlbumRows(matched)
        .map { TrackListEntry(index: $0.index, name: $0.name, artist: $0.artist, isCurrent: false,
                              album: $0.album) }
    return AlbumResolution(tracks: playable, matched: matched.count)
}

/// The sort-then-filter half of `orderedPlayableAlbumTracks`, on rows, so the
/// position-addressed and identity-addressed resolutions cannot order or filter
/// differently.
func orderedPlayableAlbumRows(_ matched: [LibraryAlbumRow]) -> [LibraryAlbumRow] {
    sortRowsByAlbumOrder(matched).filter { isPlayableCloudStatus($0.cloudStatus) }
}

/// The full play-order track list the now-playing view shows, with the current
/// track marked. Unlike Music's windowed context (which paged to limit AppleScript
/// fetches), the app queue is already in memory, so we expose every track — the
/// user can scroll up to track 1 and down to the end. Each entry's `index` is the
/// play-order position so Enter can jump by it (NowPlayingScene).
func appQueueWindow(_ q: AppQueue) -> (tracks: [TrackListEntry], name: String) {
    let rows = q.tracks.enumerated().map { (i, t) in
        TrackListEntry(index: i + 1, name: t.name, artist: t.artist, isCurrent: (i + 1) == q.currentIndex)
    }
    return (rows, q.contextLabel)
}

/// Shuffle: when an app queue is active, reshuffle its play order and restart from
/// the new first track. With no app queue, fall back to toggling Music's native
/// shuffle (e.g. while browsing, affecting whatever Music plays next).
@discardableResult
func shufflePlayCurrent(backend: AppleScriptBackend, appQueue: AppQueueStore) -> Bool {
    guard let q = appQueue.read() else {
        return (try? backend.runMusicBlocking("set shuffle enabled to (not shuffle enabled)")) != nil
    }
    let reordered = q.tracks.shuffled()
    appQueue.set(AppQueue(playlistName: q.playlistName, tracks: reordered, currentIndex: 1, displayName: q.displayName))
    guard let first = reordered.first else { return false }
    return playQueueEntry(backend: backend, appQueue: appQueue, playlist: q.playlistName, position: first.index,
                          command: .shuffle).accepted
}

/// Build a fresh app queue from a playlist in shuffled order and play its first
/// track. Used by the end-of-queue "Shuffle" action to replay a finished playlist.
@discardableResult
func shufflePlayPlaylist(backend: AppleScriptBackend, appQueue: AppQueueStore, playlist: String) -> Bool {
    let tracks = fetchPlaylistTracks(backend: backend, playlist: playlist).shuffled()
    guard let first = tracks.first else { return false }
    appQueue.set(AppQueue(playlistName: playlist, tracks: tracks, currentIndex: 1))
    return playQueueEntry(backend: backend, appQueue: appQueue, playlist: playlist, position: first.index,
                          command: .shuffle).accepted
}
