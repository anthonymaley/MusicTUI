// tools/music/Sources/TUI/DiscoverLegacyRecovery.swift
//
// What is left of Discover's temporary library copies (Option B, Phase 3): the
// way OLD ones are finished. MusicTUI makes no new ones; a journal
// written by any earlier version may still name a copy or an album container
// that version made, songs it added, or shuffle and repeat it switched off.
// This replays that journal at launch, watches a copy that is still playing,
// and deletes only what the journal proves MusicTUI made.
//
// It cannot make a copy, by construction: its journal has no `insert`, its
// before-set has no write, and nothing here holds SpanDAC's add, its ensure, a
// consent, or a play. `DiscoverLegacyRecoveryScanTests` pins that for every
// file it reaches. The guards are the shipped ones, unchanged: the deletion
// guard, the mode guard, the album proof and the song guard.
import Foundation

// MARK: - What recovery may hold

/// The journal, for finishing entries that exist. No `insert`.
protocol DiscoverRecoveryJournal: AnyObject {
    func entries() throws -> [DiscoverCopyEntry]                 // creation order
    @discardableResult
    func update(txn: String, _ change: (inout DiscoverCopyEntry) -> Void) throws -> DiscoverCopyEntry
}

/// B's side file, for proving and for clearing away. No write.
protocol DiscoverBeforeSetReading: AnyObject {
    /// Throws DiscoverCopyJournalError.unreadable for a missing, malformed or misnamed file.
    func readBeforeSet(file: String) throws -> Set<String>
    func deleteBeforeSet(file: String)     // best effort
}

/// What the journal replay reaches outside itself.
struct DiscoverRecoverySeams {
    var journal: DiscoverRecoveryJournal
    /// READ-ONLY: his library's copies of a catalogue playlist.
    var findCopies: (_ playlistID: String) throws -> [CatalogPlaylistCopy]
    /// The deletion guard, for one entry.
    var deleteIfOwned: (_ txn: String) -> DiscoverCopyDeleteResult
    var restoreModes: (_ txn: String) -> Void
    /// Hand a copy that is still playing to the end watcher.
    var adopt: (_ txn: String, _ hex: String) -> Void
    /// The replay may ask SpanDAC anything only while this is true.
    var spandacDataSelected: () -> Bool
    var now: () -> Date
    var log: (String) -> Void
}

// MARK: - The replay

/// Replays the journal. The shell runs it once, at launch (`atLaunch` true);
/// false replays without telling him again. It deletes only what the deletion
/// guard allows, and restores.
///
/// Every entry is replayed for its state (delete, adopt, close), and then
/// every entry whose snapshot holds a recorded shuffle or repeat, in every
/// state and whatever its delete answered, is offered to `restoreModes`. That
/// is the one guarded restore: it holds whenever a copy the journal names may
/// be playing, so reconcile keeps no player guard of its own.
struct DiscoverCopyReconciler {
    let copy: DiscoverRecoverySeams
    let post: (DiscoverToast) -> Void
    /// Album-cleanup: where an album entry goes INSTEAD of the copy replay
    /// below (whose `intent` branch would ask `copies(ofCatalogPlaylist:)` with
    /// an album id). nil: an album entry is left untouched, nothing deleted,
    /// nothing told. A closed album entry is never replayed (CH9).
    var albumReplay: ((_ entry: DiscoverCopyEntry, _ atLaunch: Bool) -> Void)? = nil

    func run(atLaunch: Bool) {
        let start = copy.now()
        // An unreadable journal: do nothing, post nothing.
        guard let entries = try? copy.journal.entries() else {
            copy.log("discover copy reconcile: journal not readable; nothing done")
            return
        }
        for entry in entries { reconcile(entry, atLaunch: atLaunch) }
        let ms = Int((copy.now().timeIntervalSince(start) * 1000).rounded())
        copy.log("discover copy reconcile: \(entries.count) entries, \(ms) ms")
    }

    private func reconcile(_ entry: DiscoverCopyEntry, atLaunch: Bool) {
        if entry.kind == .albumContainer {
            if entry.state != .closed { albumReplay?(entry, atLaunch) }
        } else {
            replay(entry, atLaunch: atLaunch)
        }
        if entry.priorShuffle != nil || entry.priorRepeat != nil { copy.restoreModes(entry.txn) }
    }

    private func replay(_ entry: DiscoverCopyEntry, atLaunch: Bool) {
        let txn = entry.txn
        switch entry.state {
        case .closed:
            return

        case .uncertain:
            // Never touched. He is told once, at the next launch.
            guard atLaunch, !entry.toldAtLaunch else { return }
            post(.refused(uncertainText(title: entry.title, copySeen: entry.copySeen)))
            update(txn) { $0.toldAtLaunch = true }

        case .intent:
            // CH7: asking would start SpanDAC on this Mac; otherwise it waits.
            guard copy.spandacDataSelected() else { return }
            guard let found = try? copy.findCopies(entry.playlistID) else { return }
            if found.isEmpty {
                update(txn) { $0.state = .closed }
            } else {
                // A copy exists and nothing proves the add made it.
                update(txn) {
                    $0.state = .uncertain
                    $0.copySeen = true
                    $0.toldAtLaunch = atLaunch
                }
                post(.refused(discoverCopyLeftText(playlist: entry.title)))
            }

        case .owned, .listening, .preexisting:
            guard let hex = entry.hex else { return }
            switch copy.deleteIfOwned(txn) {
            case .spared:
                update(txn) {
                    $0.watching = true
                    if $0.state == .owned { $0.state = .listening }
                }
                copy.adopt(txn, hex)
            case .deleted, .alreadyGone, .kept:
                if entry.state == .preexisting {
                    update(txn) { if $0.state == .preexisting { $0.state = .closed } }
                }
            case .failed:
                return   // the copy is left for the next reconcile
            }
        }
    }

    private func uncertainText(title: String, copySeen: Bool) -> String {
        copySeen ? discoverCopyLeftText(playlist: title) : discoverCopyMaybeAddedText(playlist: title)
    }

    private func update(_ txn: String, _ change: (inout DiscoverCopyEntry) -> Void) {
        let stamp = Int(copy.now().timeIntervalSince1970)
        do {
            try copy.journal.update(txn: txn) { entry in
                change(&entry)
                entry.updatedAt = stamp
            }
        } catch {
            copy.log("discover copy reconcile \(txn): journal write failed: \(error)")
        }
    }
}

// MARK: - The composition

/// Where the one watcher's end goes. The watcher is held weakly (it owns the
/// closure that reaches this, not the reverse).
final class DiscoverEndRouter {
    weak var watcher: DiscoverCopyWatcher?
    var handleEnd: ((String) -> Void)?
}

/// ONE watcher, ONE deletion guard, ONE mode guard, over one journal.
struct DiscoverRecoveryCore {
    let modeGuard: DiscoverModeGuard
    let deleter: DiscoverCopyDeleter
    let watcher: DiscoverCopyWatcher
    let router: DiscoverEndRouter
    /// The end handler's guarded restore (re-adopts a held restore's copy).
    let restoreAtEnd: (String) -> Void
    /// The end handler's re-adopt of a spared copy.
    let readopt: (String, String) -> Void
    /// Every other caller's one guarded restore.
    let settle: (String) -> Void
}

/// The router's `handleEnd` starts as the playlist copy's own end;
/// `composeDiscoverLegacyRecovery` replaces it with the dispatch by kind.
func composeDiscoverRecoveryCore(journal: DiscoverRecoveryJournal, modes: DiscoverModeGuard.Seams,
                                 run: @escaping ScriptRunner, now: @escaping () -> Date,
                                 log: @escaping (String) -> Void,
                                 enqueue: @escaping (@escaping () -> Void) -> Void) -> DiscoverRecoveryCore {
    let modeGuard = DiscoverModeGuard(journal: journal, seams: modes)
    let deleter = DiscoverCopyDeleter(journal: journal, run: run)

    // The end handler re-adopts a spared copy, and hands a held restore's
    // copy to the watcher, so it needs the watcher it is a seam of. Held
    // weakly: the watcher owns the closure, not the reverse.
    let router = DiscoverEndRouter()
    let restoreAtEnd: (String) -> Void = { [weak router] txn in
        discoverCopySettleModes(txn: txn, modes: modeGuard,
                                adopt: { router?.watcher?.adopt(txn: $0, hex: $1) },
                                log: log)
    }
    let readopt: (String, String) -> Void = { [weak router] in router?.watcher?.adopt(txn: $0, hex: $1) }
    router.handleEnd = { txn in
        discoverCopyHandleEnd(txn: txn, deleter: deleter, journal: journal,
                              restoreModes: restoreAtEnd, readopt: readopt)
    }
    let watcher = DiscoverCopyWatcher(seams: DiscoverCopyWatcher.Seams(
        read: { discoverCopyPlayerRead(fromScriptOutput: run(discoverCopyObservationScript)) },
        now: now,
        // The watcher owns the router (nothing else may); the router holds
        // the watcher weakly, and its closures reach it only through itself
        // weakly, so there is no cycle.
        enqueueEnd: { txn in
            enqueue { router.handleEnd?(txn) }
        }))
    router.watcher = watcher
    let settle: (String) -> Void = { txn in
        discoverCopySettleModes(txn: txn, modes: modeGuard,
                                adopt: { watcher.adopt(txn: $0, hex: $1) }, log: log)
    }
    return DiscoverRecoveryCore(modeGuard: modeGuard, deleter: deleter, watcher: watcher, router: router,
                                restoreAtEnd: restoreAtEnd, readopt: readopt, settle: settle)
}

/// Everything recovery reaches outside itself. Production fills it from the
/// real backend and coordinator; a test hands in fakes.
struct DiscoverRecoveryParts {
    var journal: DiscoverRecoveryJournal
    var beforeSet: DiscoverBeforeSetReading
    /// READ-ONLY, both: his library's copies of a playlist, and the relations read.
    var findCopies: (_ playlistID: String) throws -> [CatalogPlaylistCopy]
    var relations: () -> SpanDACLibraryRelationsReading
    /// A container's ordered track IDs; nil = unreadable.
    var readEntryIDs: (_ hex: String) -> [String]?
    var spandacDataSelected: () -> Bool
    var modes: DiscoverModeGuard.Seams
    /// Runs the deletion guard's script and the watcher's one read per tick.
    var run: ScriptRunner
    /// Runs one P-read, bounded by `DiscoverAlbumTiming.proofReadTimeout`.
    var runProofRead: ScriptRunner
    /// Runs one song-guard script, bounded by `DiscoverAlbumTiming.guardScriptTimeout`.
    var runGuard: ScriptRunner
    var now: () -> Date
    var log: (String) -> Void
    /// Onto the shell's serial action queue, with no status post.
    var enqueue: (@escaping () -> Void) -> Void
    var post: (DiscoverToast) -> Void
}

/// The whole recovery: replay at launch, watch and prove on the poller's
/// tick, finish on the action queue. It stands alone.
struct DiscoverLegacyRecovery {
    let core: DiscoverRecoveryCore
    let collector: DiscoverAlbumProofCollector
    let cleaner: DiscoverAlbumCleaner
    /// One album entry's replay.
    let replayAlbum: (_ entry: DiscoverCopyEntry, _ atLaunch: Bool) -> Void
    fileprivate let seams: DiscoverRecoverySeams
    fileprivate let post: (DiscoverToast) -> Void

    var watcher: DiscoverCopyWatcher { core.watcher }

    /// What the watcher's end runs, dispatched by entry kind.
    func handleEnd(_ txn: String) { core.router.handleEnd?(txn) }

    /// Replays the journal.
    func run(atLaunch: Bool) {
        DiscoverCopyReconciler(copy: seams, post: post, albumReplay: replayAlbum).run(atLaunch: atLaunch)
    }

    /// The poller's tick; none of the three runs a script while it has nothing to do.
    func tick() {
        watcher.tick()
        collector.tick()
        cleaner.tick()
    }
}

/// The watcher's end is dispatched by the entry's kind: an album entry goes
/// through `discoverAlbumHandleEnd` (the container, then its songs), every
/// other entry through `discoverCopyHandleEnd`. An entry whose kind cannot be
/// read (the journal unreadable at that moment) takes the album end, which for
/// a copy entry does what the copy end does and nothing more.
func composeDiscoverLegacyRecovery(_ parts: DiscoverRecoveryParts) -> DiscoverLegacyRecovery {
    let journal = parts.journal
    let core = composeDiscoverRecoveryCore(journal: journal, modes: parts.modes, run: parts.run, now: parts.now,
                                           log: parts.log, enqueue: parts.enqueue)
    let watcher = core.watcher
    let deleter = core.deleter

    let songGuard = DiscoverOwnedSongDeleter(journal: journal, run: parts.runGuard, now: parts.now)
    let cleaner = DiscoverAlbumCleaner(seams: DiscoverAlbumCleaner.Seams(
        journal: journal,
        beforeSet: parts.beforeSet,
        guardSong: { songGuard.run(txn: $0, position: $1) },
        enqueue: parts.enqueue,
        post: parts.post,
        now: parts.now,
        log: parts.log))
    let collector = DiscoverAlbumProofCollector(seams: DiscoverAlbumProofCollector.Seams(
        journal: journal,
        beforeSet: parts.beforeSet,
        relations: parts.relations,
        readEntry: { hex in parseDiscoverAlbumEntryRead(parts.runProofRead(discoverAlbumProofReadScript(hex: hex))) },
        spandacDataSelected: parts.spandacDataSelected,
        now: parts.now,
        enqueue: parts.enqueue,
        ownedAfterEnd: { cleaner.handToGuard(txn: $0, position: $1) },
        settled: { cleaner.settle(txn: $0) },
        log: parts.log))
    let reconciler = DiscoverAlbumReconciler(seams: DiscoverAlbumReconciler.Seams(
        journal: journal,
        beforeSet: parts.beforeSet,
        relations: parts.relations,
        findContainers: { name in parseDiscoverAlbumFoundContainers(parts.run(discoverAlbumFindContainerScript(name: name))) },
        readEntryIDs: parts.readEntryIDs,
        deleteIfOwned: { deleter.end(txn: $0) },
        adopt: { watcher.adopt(txn: $0, hex: $1) },
        startProof: { collector.adopt(txn: $0) },
        cleaner: cleaner,
        spandacDataSelected: parts.spandacDataSelected,
        post: parts.post,
        now: parts.now,
        log: parts.log))

    let restoreAtEnd = core.restoreAtEnd
    let readopt = core.readopt
    let copyEnd = core.router.handleEnd
    core.router.handleEnd = { txn in
        let kind = (try? journal.entries()).map { entries in entries.first(where: { $0.txn == txn })?.kind }
        switch kind {
        case .some(.some(.albumContainer)), .none:
            discoverAlbumHandleEnd(txn: txn, deleter: deleter, journal: journal,
                                   restoreModes: restoreAtEnd, readopt: readopt, cleaner: cleaner)
        default:
            copyEnd?(txn)
        }
    }
    return DiscoverLegacyRecovery(
        core: core, collector: collector, cleaner: cleaner,
        replayAlbum: { reconciler.replay($0, atLaunch: $1) },
        seams: DiscoverRecoverySeams(journal: journal, findCopies: parts.findCopies,
                                     deleteIfOwned: { deleter.end(txn: $0) },
                                     restoreModes: core.settle,
                                     adopt: { watcher.adopt(txn: $0, hex: $1) },
                                     spandacDataSelected: parts.spandacDataSelected,
                                     now: parts.now, log: parts.log),
        post: parts.post)
}

// MARK: - Reading a container

/// READ-ONLY, and as strict as the read that recorded these IDs when the album
/// played: the track IDs in the container's own order joined by ASCII 31, then
/// ASCII 30, the first track's name, ASCII 30, its artist, ASCII 30, its length
/// in whole milliseconds (empty when it has none). A missing container, or a
/// first track whose name or artist cannot be read, is an error: the IDs are
/// evidence a deletion rests on, so a half-readable container gives none.
func discoverEntryIDsScript(hex: String) -> String {
    """
    set fs to (ASCII character 31)
    set rs to (ASCII character 30)
    \(discoverCopyLookupPreamble(hex: hex))
    if pl is missing value then error "the container is missing"
    set idList to persistent ID of every track of pl
    set AppleScript's text item delimiters to fs
    set idText to idList as text
    set AppleScript's text item delimiters to ""
    set t to track 1 of pl
    set lengthText to ""
    try
        set lengthText to (round ((duration of t) * 1000) rounding as taught in school) as text
    end try
    return idText & rs & (name of t) & rs & (artist of t) & rs & lengthText
    """
}

/// The IDs of an answer with exactly its four ASCII-30 fields; nil for a failed
/// run or anything else. The caller checks each ID's form.
func parseDiscoverEntryIDs(_ output: String?) -> [String]? {
    guard let fields = output?.components(separatedBy: "\u{1E}"), fields.count == 4 else { return nil }
    return fields[0].isEmpty ? [] : fields[0].components(separatedBy: "\u{1F}")
}

// MARK: - What the person is told

enum DiscoverToast: Equatable {
    /// Something was left in his library: it stays until the next state change.
    case refused(String)
    /// Quiet, not an error.
    case progress(String)
}

func discoverToastPoster(status: StatusStore) -> (DiscoverToast) -> Void {
    return { toast in
        switch toast {
        case .refused(let text): status.post(text, error: true, untilStateChange: true)
        case .progress(let text): status.post(text, ttl: 60)
        }
    }
}

// MARK: - At launch and at exit

/// Runs the replay once, off the caller so a slow Music does not delay first
/// paint, and gives one still running at exit a bounded wait. The journal
/// keeps what an unfinished replay had left, so the next launch takes it up.
final class DiscoverLaunchReplay {
    static let exitWait: TimeInterval = 2

    private let replay: () -> Void
    private let executor: (@escaping () -> Void) -> Void
    private let condition = NSCondition()
    private var started = false   // guarded by `condition`
    private var finished = false  // guarded by `condition`

    init(executor: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.global().async(execute: $0) },
         replay: @escaping () -> Void) {
        self.executor = executor
        self.replay = replay
    }

    /// Marked started before returning, so an exit on the next line waits.
    func start() {
        condition.lock()
        guard !started else { condition.unlock(); return }
        started = true
        condition.unlock()
        executor { [self] in
            replay()
            condition.lock()
            finished = true
            condition.broadcast()
            condition.unlock()
        }
    }

    /// True when the replay had finished or never started; false when it was
    /// still running at the bound.
    @discardableResult
    func waitAtExit(upTo bound: TimeInterval = DiscoverLaunchReplay.exitWait) -> Bool {
        let deadline = Date().addingTimeInterval(bound)
        condition.lock()
        defer { condition.unlock() }
        while started && !finished {
            if !condition.wait(until: deadline) { return finished }
        }
        return true
    }
}

// MARK: - Production

/// One AppleScript body inside `tell application "Music"`, bounded by
/// `timeout`; nil when the call failed or ran past its bound.
func discoverLiveScriptRunner(backend: AppleScriptBackend, timeout: TimeInterval) -> ScriptRunner {
    return { script in
        try? backend.runMusicBlocking(script, timeout: timeout)
    }
}

/// Whether SpanDAC is MusicTUI's data now: the replay asks it nothing otherwise.
func discoverSpandacDataSelected(_ routing: RoutingCoordinator) -> Bool {
    if case .consistent(.spandacMac, _) = routing.selection { return true }
    return false
}

/// The production recovery. `paths` is `.live` in the shell and a temporary
/// directory anywhere else; `enqueue` is the shell's quiet action queue.
/// Of SpanDAC it is given two reads, asked each time.
func makeDiscoverLegacyRecovery(backend: AppleScriptBackend, routing: RoutingCoordinator, paths: DiscoverCopyPaths,
                                status: StatusStore,
                                enqueue: @escaping (@escaping () -> Void) -> Void) -> DiscoverLegacyRecovery {
    let journal = FileDiscoverCopyJournalStore(paths: paths)
    let run = discoverLiveScriptRunner(backend: backend, timeout: DiscoverCopyTiming.scriptTimeout)
    return composeDiscoverLegacyRecovery(DiscoverRecoveryParts(
        journal: journal,
        beforeSet: journal,
        findCopies: { try routing.dataClient().catalogPlaylistCopies().copies(ofCatalogPlaylist: $0) },
        relations: { routing.dataClient().libraryRelations() },
        readEntryIDs: { hex in
            guard discoverCopyHexIsWellFormed(hex) else { return nil }
            return parseDiscoverEntryIDs(run(discoverEntryIDsScript(hex: hex)))
        },
        spandacDataSelected: { discoverSpandacDataSelected(routing) },
        modes: DiscoverModeGuard.Seams(restore: { discoverModeRestore(run: run, $0) }),
        run: run,
        runProofRead: discoverLiveScriptRunner(backend: backend, timeout: DiscoverAlbumTiming.proofReadTimeout),
        runGuard: discoverLiveScriptRunner(backend: backend, timeout: DiscoverAlbumTiming.guardScriptTimeout),
        now: { Date() },
        log: { verbose($0) },
        enqueue: enqueue,
        post: discoverToastPoster(status: status)))
}
