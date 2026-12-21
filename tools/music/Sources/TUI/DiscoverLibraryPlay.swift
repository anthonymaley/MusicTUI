// tools/music/Sources/TUI/DiscoverLibraryPlay.swift
//
// A Discover or search play on a MusicTUI output (AirPlay, this Mac, the Mac
// DAC route) with Companion's data, Option B (plan §1.1, B4):
//
//   1. Membership first (`LibraryMembership`): which songs are his, which are
//      confirmed absent, which can't be checked, and which an earlier add
//      already sent (the write-ahead record): those are waited on, never
//      added again.
//   2. `PlaybackPlanner` decides: play what he owns, ask before adding, or
//      refuse.
//   3. Every play is by library identity: the verified persistent IDs, in
//      container order, go to the app queue (`persistentIDQueueSource`) or,
//      on the Mac DAC route, to `MacRouteSongPlay`. No temporary playlist is
//      made for any of them, so Up Next jumps work through the app queue at
//      once. The legacy Discover copy machinery and its journal recovery stay
//      for old entries (Phase 3 retires them); new plays never reach them.
import Foundation

// MARK: - Membership for a play

/// Membership for a Discover play: Companion's relations read
/// (`CompanionLibraryMembership`), with Companion's lookup standing in where
/// the relations read could not say. The lookup can only PROVE OWNERSHIP (an
/// alias it returns is a library track, verified again before anything
/// plays); its "no alias" is never read as absent, so a song the relations
/// read could not check stays `cantCheck`.
///
/// The lookup goes in batches of `batchSize` (Companion's 100-id limit, review
/// B5); a batch that fails leaves only its own ids as they were.
struct DiscoverLibraryMembership: LibraryMembership {
    let primary: LibraryMembership
    let lookup: SpanDACLibraryAdding?
    var batchSize: Int = companionIDsPerBatch

    func membership(of catalogueIDs: [String]) -> [String: LibraryMembershipStatus] {
        var out = primary.membership(of: catalogueIDs)
        let unsure = orderedDistinct(catalogueIDs).filter {
            switch out[$0] {
            case .cantCheck?, .ownedUnresolved?, nil: return true
            default: return false
            }
        }
        guard !unsure.isEmpty, let lookup else { return out }
        for batch in unsure.chunked(batchSize) {
            guard let found = try? lookup.lookup(catalogueIDs: batch) else { continue }
            for id in batch {
                if case .some(.some(let alias)) = found[id] { out[id] = .owned(alias: alias) }
            }
        }
        return out
    }
}

/// The membership a play over `ops` reads: Companion's relations over the
/// SAME transport its writes use, so it asks the same Companion.
func discoverLibraryMembership(ops: SpanDACLibraryAdding) -> LibraryMembership {
    let primary: LibraryMembership
    if let client = ops as? SpanDACLibraryAdd {
        primary = CompanionLibraryMembership(relations: SpanDACLibraryRelations(path: client.path,
                                                                                transport: client.transport))
    } else {
        primary = UncheckableLibraryMembership(reason: "MusicTUI can't check your library from here.")
    }
    return DiscoverLibraryMembership(primary: primary, lookup: ops)
}

// MARK: - The decision

/// What a Discover play on a MusicTUI output does next.
enum DiscoverMusicAppDecision: Equatable {
    /// Nothing to add and nothing on its way: play what he owns.
    case playOwned(LibraryAddPlan)
    /// Nothing new to add, but an earlier add's songs are still on their way:
    /// wait for them read-only (no consent: nothing is written).
    case reconcile(LibraryAddPlan)
    /// Songs confirmed absent: ask first (the prompt's [A], or the test seam).
    case needsConsent(LibraryAddPlan, LibraryAddConsentRequest)
    /// Nothing can be proven absent and something can't be checked: the
    /// prompt offers only [Esc] and names `music add`.
    case cantCheck(LibraryAddConsentRequest)
    case unavailable(String)
}

/// Pure: from the membership read and the write-ahead record's submitted ids.
/// `pending` are ids an earlier transaction may have sent and has not
/// verified: never added again, waited on instead. `storefront`: the
/// catalogue's, when known (review B3); it goes into the request (so the
/// consent carries it) and the plan (so the add declares it). Companion does
/// not report one, so it is nil on today's Discover path.
func decideDiscoverMusicAppPlay(title: String, ids: [String], statuses: [String: LibraryMembershipStatus],
                                pending: Set<String>, surface: PlaybackSurface, kind: PlaybackItemKind,
                                output: PlaybackOutputKind, storefront: String? = nil) -> DiscoverMusicAppDecision {
    let summary = LibraryMembershipSummary(ids: ids, statuses: statuses)
    let plan = PlaybackPlanner.plan(PlaybackPlanInput(surface: surface, kind: kind, membership: summary,
                                                      output: output, companion: .free))
    var owned: [String: String] = [:]
    var cantCheck: [String] = []
    for id in orderedDistinct(ids) {
        switch summary.statuses[id] {
        case .owned(let alias?)?: owned[id] = alias
        case .absent?: break
        default: cantCheck.append(id)
        }
    }
    let absent = summary.absentIDs
    let toAdd = absent.filter { !pending.contains($0) }
    let waiting = absent.filter { pending.contains($0) }
    let addPlan = LibraryAddPlan(title: title, orderedIDs: ids, owned: owned, toAdd: toAdd, waiting: waiting,
                                 cantCheck: cantCheck, storefront: storefront)
    let request = LibraryAddConsentRequest.addSongs(title: title, ids: toAdd, addCount: toAdd.count,
                                                    alreadyOwned: summary.ownedCount,
                                                    cantCheck: summary.cantCheckCount, storefront: storefront)
    switch plan {
    case .unavailable(let why):
        return .unavailable(why)
    case .playCompanion:
        return .unavailable(pickASpanDACOutput)
    case .listenOnMac:
        // Never asked here (this plan does not request listening): [Enter]
        // in the prompt starts the session itself.
        return .unavailable(pickASpanDACOutput)
    case .playExisting:
        return owned.isEmpty ? .unavailable("There's nothing to play.") : .playOwned(addPlan)
    case .requiresConsent:
        if !toAdd.isEmpty { return .needsConsent(addPlan, request) }
        // Nothing new to add. Songs an earlier add sent are waited on,
        // read-only, even when some others can't be checked (review I3):
        // those are never added and never played, and the line says so.
        if !waiting.isEmpty { return .reconcile(addPlan) }
        return .cantCheck(request)
    }
}

// MARK: - The play, by identity

/// One song of the play, verified.
struct DiscoverQueueSong: Equatable {
    let hex: String
    let title: String
    let artist: String
    let album: String?
}

/// Plays verified songs off the route: the app queue, by persistent ID. False
/// when nothing started (no queue is left behind).
typealias DiscoverQueuePlaying = (_ label: String, _ songs: [DiscoverQueueSong]) -> Bool

/// The live app-queue player: the queue `MarkedSetPlay` and the hand-off use,
/// so the poller's advance, next/previous and Up Next jumps play by identity.
func liveDiscoverQueuePlayer(backend: AppleScriptBackend, appQueue: AppQueueStore) -> DiscoverQueuePlaying {
    { label, songs in
        let entries = songs.compactMap {
            persistentIDQueueEntry(persistentID: $0.hex, name: $0.title, artist: $0.artist, album: $0.album)
        }
        guard !entries.isEmpty, entries.count == songs.count else { return false }
        let queue = AppQueue(playlistName: persistentIDQueueSource, tracks: entries, currentIndex: 1,
                             displayName: label)
        appQueue.set(queue)
        let played = playRequestedQueueTrack(backend: backend, appQueue: appQueue, playlist: persistentIDQueueSource,
                                             position: queue.currentSourcePosition, title: label)
        if !played { appQueue.clear() }
        return played
    }
}

/// The songs to queue: `hexByID`'s, in the play's container order, EVERY
/// place kept: a song the container holds twice plays twice, where the
/// container has it (review I5). Adding dedupes on its own (`toAdd` is
/// distinct); playing follows the container. `rows` names them; a song with
/// no row takes its id.
func discoverQueueSongs(orderedIDs: [String], hexByID: [String: String], rows: [MusicRow]) -> [DiscoverQueueSong] {
    let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    return orderedIDs.compactMap { id -> DiscoverQueueSong? in
        guard let hex = hexByID[id] else { return nil }
        let row = byID[id]
        return DiscoverQueueSong(hex: hex, title: row?.title ?? id, artist: row?.artist ?? "", album: row?.album)
    }
}

/// The partial-arrival choice's counts, by PLAYBACK occurrences (review round
/// 2, I5): what "Play available (n/m)" would play, and of how many places,
/// counted exactly as the playing line counts them afterwards. A song the
/// container holds twice counts twice on both sides, so [A, B, A] with only A
/// there says 2 of 3, never 1 of 2. Pure.
func arrivalPromptCounts(plan: LibraryAddPlan, found: [String: String]) -> (available: Int, total: Int) {
    let playable = Set(plan.playable)
    let places = plan.orderedIDs.filter(playable.contains)
    return (places.filter { found[$0] != nil }.count, places.count)
}

/// "Play available", checked again against Music just before it plays
/// (review round 2, I5): the choice can be answered long after the last look,
/// so each found song's persistent ID is verified once more (one batched,
/// read-only check) and only those still exactly one library track play.
/// Throws when the check itself could not run; nothing plays then.
func revalidatedPlayAvailable(_ found: [String: String],
                              verify: ([String]) throws -> [String: LibraryTrackCheck]) throws -> [String: String] {
    let hexes = orderedDistinct(found.values.map { $0.uppercased() }).sorted()
    guard !hexes.isEmpty else { return [:] }
    let checks = try verify(hexes)
    return found.filter { checks[$0.value.uppercased()] == .present }
}

/// Said when a play by identity could not start.
func discoverQueueNotStarted(_ label: String) -> String { "Couldn't play '\(label)'." }

/// The footer line once the play started. `leftOut`: songs that are not
/// played (can't be checked, or not arrived when he chose to play what was
/// there).
func discoverPlayingLine(_ label: String, playing: Int, of total: Int, cantCheck: Int) -> String {
    var line = "Playing \(label)"
    if playing < total { line += " (\(playing) of \(total) songs)" }
    if cantCheck > 0 { line += ". \(cantCheck) can't be checked, left out" }
    return line
}

/// The output's name as the Output tab shows it, for the prompt. Off the
/// route: the AirPlay speakers Music is playing to, "Kitchen + Office" (one
/// read-only AppleScript); on the route: the DAC Companion reports.
func selectedAirPlayNamesScript() -> String {
    """
    set fs to (ASCII character 31)
    set out to ""
    try
        set selNames to name of (every AirPlay device whose selected is true)
        repeat with i from 1 to (count of selNames)
            if out is not "" then set out to out & fs
            set out to out & (item i of selNames)
        end repeat
    end try
    return out
    """
}

/// The selected AirPlay device names, telling a selection that could not be
/// read ("<<unreadable>>", or no answer at all) from a genuinely empty one
/// (I1): every answer that is a reading starts "<<ok>>". Read-only.
func selectedAirPlayNamesStrictScript() -> String {
    """
    set fs to (ASCII character 31)
    set out to ""
    try
        set selNames to name of (every AirPlay device whose selected is true)
    on error
        return "<<unreadable>>"
    end try
    repeat with i from 1 to (count of selNames)
        if out is not "" then set out to out & fs
        set out to out & (item i of selNames)
    end repeat
    return "<<ok>>" & out
    """
}

/// The names of a `selectedAirPlayNamesStrictScript` answer; nil when it is
/// not a reading (empty array: genuinely none selected).
func parseSelectedAirPlayNamesStrict(_ raw: String?) -> [String]? {
    guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), raw.hasPrefix("<<ok>>") else { return nil }
    return String(raw.dropFirst("<<ok>>".count)).split(separator: asFieldSep)
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
}

/// "Kitchen + Office" from the script's answer; nil when it named none.
func parseSelectedAirPlayNames(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let names = raw.split(separator: asFieldSep).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    return names.isEmpty ? nil : names.joined(separator: " + ")
}

// MARK: - What the scene carries across the boundary

/// What a play needs after the boundary: its label and rows, the library ops
/// and the record, and whether Music's shuffle goes off first
/// (`disableShuffle`: every album or playlist play, D3; see
/// `DiscoverScene.playVerified`).
struct DiscoverLibraryPlayContext {
    let label: String
    let rows: [MusicRow]
    let ops: SpanDACLibraryAdding
    let store: PendingLibraryAddsStore
    var disableShuffle = false
}

/// An add-and-verify (or a read-only reconcile, or the check of what he
/// owns) reserved inside the boundary, to run after it.
struct DiscoverLibraryPhaseB {
    let plan: LibraryAddPlan
    let consent: LibraryAddConsent?
    let context: DiscoverLibraryPlayContext
    let reservation: RoutingReservation

    /// The same play, read-only: what was to be added is now on its way.
    func reconcileOnly() -> DiscoverLibraryPhaseB {
        let p = plan
        let again = LibraryAddPlan(title: p.title, orderedIDs: p.orderedIDs, owned: p.owned, toAdd: [],
                                   waiting: orderedDistinct(p.waiting + p.toAdd), cantCheck: p.cantCheck,
                                   storefront: p.storefront, account: p.account)
        return DiscoverLibraryPhaseB(plan: again, consent: nil, context: context, reservation: reservation)
    }
}

// MARK: - The worker the waits run on (review I1)

/// Runs a Discover play's slow part (the add, the wait for the songs to
/// appear, the check of what he owns) OFF the shell's serial action queue, so
/// Play, Pause, Skip, Output and Esc are never queued behind a wait of up to
/// two minutes. One job at a time: a newer job cancels the one before it,
/// which stops at its next look (each poll, and before every add).
///
/// `inline` runs each job on the caller's thread, at once: for tests that
/// drive a whole play through the action queue and then assert.
final class LibraryPlayWorker {
    /// One job's cancellation flag.
    final class Job {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    }

    let isInline: Bool
    private let queue = DispatchQueue(label: "music.shell.library-play")
    private let lock = NSLock()
    private var current: Job?

    init(inline: Bool = false) { isInline = inline }

    /// Cancels the running job (if any) and runs `body` with a new one.
    @discardableResult
    func start(_ body: @escaping (Job) -> Void) -> Job {
        let job = Job()
        lock.lock()
        current?.cancel()
        current = job
        lock.unlock()
        if isInline { body(job) } else { queue.async { body(job) } }
        return job
    }

    /// Cancels the running job, if any.
    func cancelCurrent() {
        lock.lock(); current?.cancel(); lock.unlock()
    }

    /// Blocks until every job started so far has finished. Tests only.
    func waitUntilIdle() { queue.sync {} }
}

/// Turns Music's shuffle off before an album or playlist play (review I5 for a
/// play from a chosen row; D3 for a whole one): the same command the shipped
/// Discover play sent, as its own script.
let discoverShuffleOffScript = "set shuffle enabled to false"
