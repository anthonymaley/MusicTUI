// tools/music/Sources/Listen/ListenSession.swift
//
// Listening on this Mac without adding (Option B plan §2.2): a distributed
// state machine over MusicTUI's own player (Music.app), MusicTUI Companion's
// Mac listen engine, and the record `listen-session.json`.
//
//   inactive -> starting -> active <-> paused -> stopping -> inactive
//                        \-> recovering (Companion did not answer for us)
//
// **Start** (one fence, held throughout):
//   1. Take the fence: the in-process ordering boundary, `output.lock`, and a
//      new rate fence, so any rate-aware Music.app play still in flight plays
//      nothing (`RateFence`, M3).
//   2. Pause MusicTUI's player and CONFIRM it paused (a read back).
//   3. Suspend rate follow: the record now holds, and the DAC rate executor
//      writes no rate while it does.
//   4. Start Companion's engine and confirm it is PLAYING our queue token.
//   5. Then `active`.
// **Stop / Return** (`o`, `music output return`):
//   1. `stopping`.  2. Stop Companion and confirm it stopped.
//   3. Restore the saved route and rate follow; verify the AirPlay selection
//      by name.  4. Leave MusicTUI's player paused (D-B4).  5. `inactive`.
//
// **Fencing.** The routing coordinator refuses every Music.app play and
// transport while the record holds (`RoutingCoordinator.listenStore`); the
// CLI re-checks it under the output lock before a Music.app body runs; the
// poller reads Companion instead of Music.app; the DAC rate executor writes no
// rate. Transport is redirected here by its callers (the shell's keys, the
// CLI's verbs) BEFORE they reach the coordinator.
//
// **Recovery.** A paused or transiently unreachable session is never cleared.
// `recover` asks Companion about the record's session: the same instance and
// token resume it; a different instance means Companion restarted, and the
// session ends with a line; unreachable keeps the record and says so.
//
// **Quitting the TUI does not stop listening**: nothing here runs at exit.
// The next TUI and every CLI command attach to the record.
import Foundation

// MARK: - Ordering

/// The fence a transition runs inside: the in-process ordering boundary and
/// the cross-process output lock, after checking nothing moved the output
/// selection underneath. `RoutingCoordinator` is the production one.
/// `timeout` bounds the wait for the output lock: a recovery the poller asks
/// for waits briefly, so a transition another process is running (it holds
/// the lock) is left to finish rather than judged abandoned.
protocol ListenOrdering: AnyObject {
    func withListenFence<T>(timeout: TimeInterval, _ body: () throws -> T) throws -> T
}

/// Only `output.lock`: for a composition with no coordinator (tests).
final class OutputLockListenOrdering: ListenOrdering {
    let lock: OutputLock
    init(lock: OutputLock) { self.lock = lock }
    func withListenFence<T>(timeout: TimeInterval, _ body: () throws -> T) throws -> T {
        do { return try lock.withLock(timeout: timeout, body) } catch let error as OutputLockError {
            throw ActionError(message: error.message(for: .tui))
        }
    }
}

// MARK: - Seams

/// How the AirPlay selection came back at Return.
enum ListenRouteRestore: Equatable {
    /// Read back by name, and it is what was saved.
    case verified
    /// Read back by name, and it is not what was saved. `missing`: saved
    /// speakers Music no longer has; `failed`: saved speakers Music has but
    /// would not select (a sleeping HomePod, say).
    case mismatch(found: [String], missing: [String], failed: [String])
    /// Nothing to verify by name, and why. `incomplete`: the restore could
    /// not be done or checked (a selection that couldn't be read, a DAC with
    /// no identity to check): said to the person.
    case notChecked(String, incomplete: Bool)
    /// Not restored, on purpose: MusicTUI's pause couldn't be confirmed, so
    /// moving the speakers could send its music somewhere (C-I1).
    case skipped(String)
}

/// Everything a transition touches outside the record and the engine.
/// Production composes them in `ListenSessionController.live`; tests pass
/// fakes, so no test can pause Music.app, read AirPlay or move the real fence.
struct ListenSessionSeams {
    /// Whether sound goes to MusicTUI's own player now (not a Companion
    /// output, no play-out). Asked inside the fence at Start.
    var outputIsMusicTUI: () -> Bool
    /// Pause MusicTUI's player and confirm, by reading it back, that it is
    /// not playing. False or a throw: not confirmed. Asked at Start AND at
    /// Return (D-B4: MusicTUI stays paused, even if something resumed it).
    var confirmMusicTUIPaused: () throws -> Bool
    /// The route to come back to.
    var readRoute: () -> ListenSavedRoute
    /// Put the saved route back and verify the AirPlay selection by name.
    var restoreRoute: (ListenSavedRoute) -> ListenRouteRestore
    /// Called once the record holds at Start (rate follow suspended) and
    /// before the record is cleared at Return (`resumeRateFollow`).
    var suspendRateFollow: () -> Void
    var resumeRateFollow: (ListenSavedRoute) -> Void
    /// Moves the rate fence, holding the lock (M1). Returns the new fence.
    var takeRateFence: () throws -> Int
    /// True only on evidence that no Companion PROCESS exists (S2 (c)). The
    /// socket file is not evidence: a crash leaves it behind (G-B1). A failed
    /// connect alone is not proof either.
    var companionAbsent: () -> Bool = { false }
    var newID: () -> String = { UUID().uuidString.lowercased() }
    var now: () -> Date = Date.init
    /// "tui 1234" / "cli 5678".
    var writer: String
}

// MARK: - Outcomes and sentences

enum ListenStartOutcome: Equatable {
    /// A new session, playing.
    case started(ListenSessionRecord, ListenStatus)
}

enum ListenReturnOutcome: Equatable {
    case notListening
    /// Companion is silent and the record released. `paused`: MusicTUI's own
    /// pause was confirmed (only then were the speakers restored). `note`:
    /// anything else to say.
    case returned(to: String, route: ListenRouteRestore, paused: Bool, note: String?)
    /// The record could not be read; it was reset (after Companion was shown
    /// to have no session, or to be absent).
    case reset(String)

    var line: String {
        switch self {
        case .notListening: return notListeningOnMacLine
        case .reset(let why): return why
        case .returned(let name, let route, let paused, let note):
            var parts: [String]
            if paused {
                parts = ["Back to \(terminalSafeLine(name)). MusicTUI is paused."]
            } else {
                // C-I1 / G-O3: never claim a pause that wasn't confirmed.
                parts = ["\(companionName) stopped. Couldn't confirm MusicTUI paused, so your speakers weren't "
                         + "changed; pause it, then choose \(terminalSafeLine(name)) on the Output tab."]
            }
            switch route {
            case .verified, .skipped: break
            case .notChecked(let why, let incomplete):
                if incomplete { parts.append("Route unverified (\(why)); check it on the Output tab.") }
            case .mismatch(let found, let missing, let failed):
                let now = found.isEmpty ? "no speakers" : found.joined(separator: " + ")
                var sentence = "AirPlay came back as \(terminalSafeLine(now))"
                var reasons: [String] = []
                if !missing.isEmpty { reasons.append("\(terminalSafeLine(missing.joined(separator: " + "))) not found") }
                if !failed.isEmpty {
                    reasons.append("\(terminalSafeLine(failed.joined(separator: " + "))) didn't answer")
                }
                if !reasons.isEmpty { sentence += " (" + reasons.joined(separator: "; ") + ")" }
                parts.append(sentence + "; choose your speakers on the Output tab.")
            }
            if let note { parts.append(note) }
            return parts.joined(separator: " ")
        }
    }
}

enum ListenRecovery: Equatable {
    /// No session.
    case none
    /// Companion answered for this session; the record stands.
    case resumed(ListenSessionRecord)
    /// A start is still in flight at Companion (`starting`): the record is
    /// kept and looked at again.
    case inFlight(ListenSessionRecord)
    /// The session ended, and the record is inactive. The line says why.
    case ended(String)
    /// Nothing proved the session over; the record is kept. The line says why.
    case unreachable(String)
}

let notListeningOnMacLine = "Not listening on this Mac."
/// No session at Companion, and another process instance: it restarted.
let listenCompanionRestartedLine = "\(companionName) restarted, so listening on this Mac ended."
/// Companion has a session MusicTUI didn't start (S2: never stopped by
/// recovery; the record goes inactive).
let listenAnotherSessionLine = "\(companionName) is playing something MusicTUI didn't start, so listening on this Mac ended."
/// Companion says it has no session.
let listenSessionGoneLine = "\(companionName) has no listening session now, so listening on this Mac ended."
/// No Companion process at all.
let listenCompanionQuitLine = "\(companionName) isn't running, so listening on this Mac ended."
let companionNotReachableLine = "\(companionName) not reachable. Still listening on this Mac; MusicTUI stays paused."
/// Every play surface, and every Output-tab and Mac-route change, while a
/// session holds (S1, B5).
let listenOutputTabRefusal = "Listening on this Mac \u{2014} press o to go back first."
/// A choice or delayed play made before the session fence moved (B6).
let listenChangedSinceLine = "Listening on this Mac changed since this was asked; nothing was changed."

/// The refusal a Music.app play or transport meets while a session holds.
func listenHoldsMusicTUIRefusal(savedName: String?, surface: InvocationSurface) -> String {
    let name = terminalSafeLine(savedName ?? musicTUIOutputName)
    switch surface {
    case .tui: return "Listening on this Mac without adding. Press o on Now or Output to go back to \(name) first."
    case .cli: return "Listening on this Mac without adding. Run music output return to go back to \(name) first."
    }
}

/// The refusal while the record cannot be read.
func listenRecordUnreadableRefusal(_ why: String, surface: InvocationSurface) -> String {
    switch surface {
    case .tui: return "\(why) Press o on Now or Output to reset it."
    case .cli: return "\(why) Run music output return to reset it."
    }
}

/// The active line, as Now and Output read it while a session holds (§2.3),
/// fitted to `width`: the longest of a ladder of forms that fits, the last cut.
func listenActiveLine(savedName: String, phase: ListenPhase, width: Int) -> String {
    let name = terminalSafeLine(savedName)
    let lead: String
    switch phase {
    case .starting: lead = "Starting to listen on this Mac without adding"
    case .stopping: lead = "Going back to \(name)"
    case .recovering: lead = "\(companionName) not reachable"
    default: lead = "Listening on this Mac without adding"
    }
    let ladder: [String]
    switch phase {
    case .stopping:
        ladder = [lead + "…"]
    case .recovering:
        ladder = [lead + " · Library unchanged · [o] Back to \(name)",
                  lead + " · [o] Back to \(name)",
                  "\(companionShortName) not reachable · [o] Back"]
    default:
        ladder = [lead + " · AAC 44.1 observed · Library unchanged · [o] Back to \(name)",
                  lead + " · AAC 44.1 observed · [o] Back to \(name)",
                  "Listening on this Mac · AAC · [o] Back to \(name)",
                  "Listening on this Mac · [o] Back"]
    }
    for line in ladder where terminalDisplayWidth(line) <= width { return line }
    return clipHelpText(ladder.last ?? lead, to: max(0, width))
}

/// How long a recovery the poller asks for waits for the output lock.
let listenPollRecoveryLockWait: TimeInterval = 0.2

// MARK: - The controller

final class ListenSessionController {
    let store: ListenSessionStore
    private let ordering: ListenOrdering
    private let engine: () -> ListenEngine
    private let seams: ListenSessionSeams
    /// Which surface this process is: refusals name its own way back ("press
    /// o" in the TUI, "run music output return" on the CLI).
    let surface: InvocationSurface

    /// The record as this process last read or wrote it, and the engine's last
    /// answer for it: what Now and Output DRAW from without a file read per
    /// frame. The answer is kept with the identity it answered for (C-I4).
    private let cacheLock = NSLock()
    private var cachedRead: ListenSessionRead = .none(fence: 0)
    private var cachedStatus: ListenStatus?

    init(store: ListenSessionStore, ordering: ListenOrdering, engine: @escaping () -> ListenEngine,
         seams: ListenSessionSeams, surface: InvocationSurface = .tui) {
        self.store = store
        self.ordering = ordering
        self.engine = engine
        self.seams = seams
        self.surface = surface
        cachedRead = store.read()
    }

    private var goBack: String {
        surface == .tui ? "press o to go back" : "run music output return to go back"
    }

    private func fenced<T>(timeout: TimeInterval = OutputLock.defaultTimeout, _ body: () throws -> T) throws -> T {
        try ordering.withListenFence(timeout: timeout, body)
    }

    // MARK: Reading

    /// The record now, read from disk (and cached).
    @discardableResult
    func refresh() -> ListenSessionRead {
        let read = store.read()
        cacheLock.lock(); cachedRead = read; cacheLock.unlock()
        return read
    }

    /// The cached read: no file access.
    var current: ListenSessionRead {
        cacheLock.lock(); defer { cacheLock.unlock() }
        return cachedRead
    }

    /// The engine's last answer, ONLY while it is about the record held now
    /// (session, token, and instance once known): never another queue's.
    var lastStatus: ListenStatus? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        guard let status = cachedStatus, case .held(let record) = cachedRead,
              Self.isOurs(status, record) else { return nil }
        return status
    }

    static func isOurs(_ status: ListenStatus, _ record: ListenSessionRecord) -> Bool {
        status.matches(sessionID: record.sessionID, queueToken: record.queueToken)
            && (record.instanceID == nil || record.instanceID == status.instanceID)
    }

    /// Now and Output's line, or nil when no session holds (cached).
    func activeLine(width: Int) -> String? {
        switch current {
        case .none: return nil
        case .unreadable:
            return clipHelpText("Listening record unreadable · [o] Reset", to: max(0, width))
        case .held(let record):
            return listenActiveLine(savedName: record.savedRoute.displayName, phase: record.phase, width: width)
        }
    }

    // MARK: Start

    /// [Enter] in the prompt, or `--listen-on-mac`: listen to `ids` from
    /// `startIndex` without adding them. S1: ONE session; while one holds,
    /// this refuses ("press o to go back first").
    ///
    /// `expectingFence` (B6): the durable session fence when the person acted.
    /// If the session fence moved since, nothing is started.
    @discardableResult
    func start(ids: [String], startIndex: Int = 0, title: String, expectingFence: Int? = nil) throws -> ListenStartOutcome {
        let ids = ids.compactMap { validCatalogueSongID($0) }
        guard !ids.isEmpty else {
            throw ActionError(message: "There's nothing to listen to: no song has a valid Apple Music id.")
        }
        let start = min(max(0, startIndex), ids.count - 1)
        return try fenced {
            let read = store.read()
            switch read {
            case .unreadable(let why):
                throw ActionError(message: listenRecordUnreadableRefusal(why, surface: surface))
            case .held:
                throw ActionError(message: listenOutputTabRefusal)
            case .none(let lastFence):
                if let expectingFence, lastFence != expectingFence {
                    throw ActionError(message: listenChangedSinceLine)
                }
                return try startNew(ids: ids, startIndex: start, title: title, lastFence: lastFence)
            }
        }
    }

    private func startNew(ids: [String], startIndex: Int, title: String, lastFence: Int) throws -> ListenStartOutcome {
        guard seams.outputIsMusicTUI() else {
            throw ActionError(message: "Listening on this Mac works from the MusicTUI output. Choose it on the Output tab first.")
        }
        let engine = self.engine()
        // Capability first: nothing is paused for a Companion that cannot
        // listen. Without it, its licence says whether a licence or an update
        // is what is missing.
        let availability: ListenAvailability
        do { availability = try engine.availability() } catch let error as ListenWireError {
            throw ActionError(message: error.message)
        } catch {
            throw ActionError(message: (error as? SourceAppError)?.message ?? error.localizedDescription)
        }
        if let why = availability.refusal { throw ActionError(message: why) }

        let saved = seams.readRoute()
        // 1. The fence: a new rate fence, so a Music.app rate play in flight
        //    plays nothing, and the record says `starting` before anything moves.
        let fence = try seams.takeRateFence()
        var record = ListenSessionRecord(fence: max(fence, lastFence + 1), phase: .starting,
                                         sessionID: seams.newID(), instanceID: nil, queueToken: seams.newID(),
                                         savedRoute: saved, title: title, ids: ids, resumePhase: nil,
                                         writer: seams.writer, updatedAt: stamp())
        try write(record)

        // 2. Pause MusicTUI's player and confirm it. Companion was not asked
        //    anything yet, so nothing of ours plays: the record can go.
        let paused = (try? seams.confirmMusicTUIPaused()) ?? false
        guard paused else {
            record.phase = .inactive
            try? write(advanced(record))
            throw ActionError(message: "Couldn't confirm MusicTUI paused, so listening on this Mac didn't start.")
        }
        // 3. Rate follow is suspended while the record holds.
        seams.suspendRateFollow()

        // 4. Companion plays our queue.
        let status: ListenStatus
        do {
            status = try engine.start(ids: ids, startIndex: startIndex, sessionID: record.sessionID,
                                      queueToken: record.queueToken)
        } catch let error as ListenWireError {
            return try settleRefusedStart(record, error)
        }
        guard Self.isOurs(status, record) else {
            // An ok reply about another session: ambiguous; settled by recovery.
            try keepRecovering(record, resume: .active)
            throw ActionError(message: "\(companionName) answered for another session. Checking where listening "
                              + "stands; MusicTUI stays paused.")
        }
        record.instanceID = status.instanceID
        setStatus(status)
        switch status.state {
        case .playing:
            // 5. Active.
            record.phase = .active
            record = advanced(record)
            try write(record)
            return .started(record, status)
        case .starting:
            // A first start in flight; kept, looked at again.
            try keepRecovering(record, resume: .active)
            throw ActionError(message: "\(companionName) is still starting this. It shows here once it plays; \(goBack).")
        case .paused, .stopped:
            // Our session exists at Companion and is silent; only a confirmed
            // stop (Return) ends it.
            record.phase = .paused
            try write(advanced(record))
            throw ActionError(message: "\(companionName) didn't start playing this. Listening on this Mac is paused; "
                              + "\(goBack).")
        }
    }

    /// A start Companion refused, or did not answer. The record is released
    /// only on S2's evidence that nothing of ours exists at Companion: a
    /// refusal before anything was touched (no listen, or a listen with no
    /// session), or Companion's absence. Everything else keeps the fence.
    private func settleRefusedStart(_ record: ListenSessionRecord, _ error: ListenWireError) throws -> ListenStartOutcome {
        switch error {
        case .unreachable, .notRunning, .malformed:
            if case .notRunning = error, seams.companionAbsent() {
                try abandonStart(record)
                throw ActionError(message: "Listening on this Mac didn't start: \(companionName) isn't running. "
                                  + "MusicTUI is paused.")
            }
            // It may be playing: kept and found out (B2: an ok reply that
            // doesn't hold to the contract is ambiguous too).
            try keepRecovering(record, resume: .active)
            throw ActionError(message: "\(companionName) didn't answer clearly, so MusicTUI can't tell whether it's "
                              + "playing. MusicTUI stays paused; \(goBack).")
        case .sessionActive:
            // S1: a session exists at Companion. The fence is kept; recovery
            // settles what that session is.
            try keepRecovering(record, resume: .active)
            throw ActionError(message: listenOutputTabRefusal)
        case .playerFailed(let detail, let current?), .startRefused(_, let detail, let current?),
             .staleSession(let detail, let current?), .nothingLoaded(let detail, let current?):
            if Self.isOurs(current, record) {
                // Our session exists and failed to play: kept, paused.
                var kept = record
                kept.instanceID = current.instanceID
                kept.phase = current.state == .playing ? .active : (current.state == .starting ? .recovering : .paused)
                kept.resumePhase = kept.phase == .recovering ? .active : nil
                try write(advanced(kept))
                setStatus(current)
                // Gemini O2: say what it is now.
                throw ActionError(message: "\(detail) Listening on this Mac is "
                                  + "\(kept.phase == .active ? "still playing" : "paused"); \(goBack).")
            }
            if error.isPreMutationStartRefusal {
                // C-B2: explicitly before anything was touched (null ids,
                // stopped): no session at Companion.
                try abandonStart(record)
                // `start_busy`: Companion's own sentence is the whole line.
                if case .startRefused("start_busy", _, _) = error { throw ActionError(message: detail) }
                throw ActionError(message: "Listening on this Mac didn't start: \(detail) MusicTUI is paused.")
            }
            // Something else is there (or starting): kept, settled by recovery.
            try keepRecovering(record, resume: .active)
            throw ActionError(message: "Listening on this Mac didn't start: \(detail) MusicTUI stays paused; \(goBack).")
        case .playerFailed, .stopUnconfirmed:
            // A failure after the player was touched with nothing to say what
            // it holds now: kept.
            try keepRecovering(record, resume: .active)
            throw ActionError(message: "\(error.message) MusicTUI stays paused; \(goBack).")
        default:
            // C-B2: a refusal that doesn't SHOW nothing was touched (no
            // listen, an unreadable one, `start_timeout`) stays ambiguous:
            // kept, settled by recovery's status read.
            try keepRecovering(record, resume: .active)
            throw ActionError(message: "Listening on this Mac didn't start: \(error.message) MusicTUI stays paused; "
                              + "\(goBack).")
        }
    }

    /// A start that never took: nothing of ours exists at Companion. Rate
    /// follow and the route go back, MusicTUI stays paused, record inactive.
    private func abandonStart(_ record: ListenSessionRecord) throws {
        seams.resumeRateFollow(record.savedRoute)
        _ = seams.restoreRoute(record.savedRoute)
        var done = record
        done.phase = .inactive
        try write(advanced(done))
        setStatus(nil)
    }

    // MARK: Return

    /// `o` / `music output return`: stop Companion and have its silence
    /// confirmed (or its absence), then pause MusicTUI and confirm it, then
    /// put the saved route and rate follow back.
    @discardableResult
    func returnToSavedOutput() throws -> ListenReturnOutcome {
        try fenced {
            switch store.read() {
            case .none:
                refreshCache()
                return .notListening
            case .unreadable(let why):
                return try resetUnreadable(why)
            case .held(let record):
                return try stop(record)
            }
        }
    }

    /// The only way out of an unreadable record (G-B6). Nothing in it can be
    /// trusted, so nothing is stopped: Companion must say it has NO session
    /// (S2 (b)), or be absent (S2 (c)). Anything else keeps it.
    private func resetUnreadable(_ why: String) throws -> ListenReturnOutcome {
        switch noSessionProof(sessionID: "-", queueToken: "-") {
        case .proven(let how):
            let fence = (try? seams.takeRateFence()) ?? 0
            let paused = (try? seams.confirmMusicTUIPaused()) ?? false
            try write(ListenSessionRecord(fence: max(fence, 1), phase: .inactive, sessionID: "", instanceID: nil,
                                          queueToken: "", savedRoute: seams.readRoute(), title: "", ids: [],
                                          resumePhase: nil, writer: seams.writer, updatedAt: stamp()))
            setStatus(nil)
            var line = "\(why) It was reset; \(how)."
            if !paused { line += " Couldn't confirm MusicTUI paused." }
            return .reset(line)
        case .notProven(let reason):
            throw ActionError(message: "\(why) It wasn't reset: \(reason)")
        }
    }

    /// Return, for a caller inside the fence.
    private func stop(_ record: ListenSessionRecord) throws -> ListenReturnOutcome {
        var next = record
        next.phase = .stopping
        next.resumePhase = record.phase == .stopping ? record.resumePhase : record.phase
        next = advanced(next)
        try write(next)
        switch stopProof(record) {
        case .proven:
            return try release(record, note: nil)
        case .notProven(let why):
            // Not confirmed: the session stands as it was, fence held.
            var back = record
            if back.phase == .stopping { back.phase = .recovering; back.resumePhase = .active }
            try? write(advanced(back))
            throw ActionError(message: "Couldn't confirm \(companionName) stopped: \(why) Still listening on this "
                              + "Mac; \(goBack) again.")
        }
    }

    private enum Proof { case proven(String), notProven(String) }

    /// S2: stopping OUR session is proven only by (a) an ok `listen.stop` for
    /// it with `state:"stopped"`, (b) a status saying Companion has no session
    /// at all, or (c) Companion's process being absent. Never by stopping a
    /// session that isn't ours.
    private func stopProof(_ record: ListenSessionRecord) -> Proof {
        do {
            let status = try engine().send(.stop, sessionID: record.sessionID, queueToken: record.queueToken)
            if Self.isOurs(status, record), status.state == .stopped { return .proven("it stopped") }   // (a)
            return .notProven("its answer didn't say it stopped.")
        } catch let error as ListenWireError {
            switch error {
            case .staleSession, .nothingLoaded:
                // Not ours to stop now: does Companion have any session?
                return noSessionProof(sessionID: record.sessionID, queueToken: record.queueToken)
            case .stopUnconfirmed(let detail, _):
                return .notProven(detail.isEmpty ? "it didn't confirm silence." : detail)
            case .notRunning, .unreachable:
                return seams.companionAbsent() ? .proven("it isn't running")
                    : .notProven("\(companionName) couldn't be reached, and it may still be running.")
            default:
                return .notProven(error.message)
            }
        } catch {
            return .notProven(error.localizedDescription)
        }
    }

    /// S2 (b) or (c), asked with `listen.status` for the given ids.
    private func noSessionProof(sessionID: String, queueToken: String) -> Proof {
        do {
            _ = try engine().send(.status, sessionID: sessionID, queueToken: queueToken)
            return .notProven("\(companionName) still has a session.")
        } catch let error as ListenWireError {
            if error.provesNoSession { return .proven("\(companionName) has no listening session") }   // (b)
            switch error {
            case .staleSession(_, let current?) where !current.noSession:
                return .notProven("\(companionName) is playing something MusicTUI didn't start; stop it in "
                                  + "\(companionName).")
            case .staleSession, .nothingLoaded, .playerFailed:
                return .notProven("\(companionName)'s answer didn't show that it has no session.")
            case .notRunning, .unreachable:
                return seams.companionAbsent() ? .proven("\(companionName) isn't running")       // (c)
                    : .notProven("\(companionName) couldn't be reached, and it may still be running.")
            default:
                return .notProven(error.message)
            }
        } catch {
            return .notProven(error.localizedDescription)
        }
    }

    /// Companion is silent (or holds nothing of ours): MusicTUI's pause is
    /// confirmed (I1) and only then are the speakers restored; rate follow
    /// comes back; the record goes inactive.
    private func release(_ record: ListenSessionRecord, note: String?) throws -> ListenReturnOutcome {
        let paused = (try? seams.confirmMusicTUIPaused()) ?? false
        seams.resumeRateFollow(record.savedRoute)
        let route: ListenRouteRestore = paused
            ? seams.restoreRoute(record.savedRoute)
            : .skipped("MusicTUI's pause couldn't be confirmed")
        var done = record
        done.phase = .inactive
        done.resumePhase = nil
        try write(advanced(done))
        setStatus(nil)
        return .returned(to: record.savedRoute.displayName, route: route, paused: paused, note: note)
    }

    // MARK: Transport

    /// Pause, resume, next, previous: redirected here while a session holds.
    @discardableResult
    func transport(_ op: ListenTransportOp) throws -> ListenStatus {
        try fenced {
            guard let record = try heldForTransport() else { throw ActionError(message: notListeningOnMacLine) }
            return try send(record) { engine, r in try engine.send(op, sessionID: r.sessionID, queueToken: r.queueToken) }
        }
    }

    /// Space: pause when the engine plays, resume otherwise, decided from a
    /// FRESH status read inside the same fence as the mutation (I4).
    @discardableResult
    func togglePlayPause() throws -> ListenStatus {
        try fenced {
            guard let record = try heldForTransport() else { throw ActionError(message: notListeningOnMacLine) }
            let now = try send(record) { engine, r in try engine.send(.status, sessionID: r.sessionID, queueToken: r.queueToken) }
            let op: ListenTransportOp = (now.state == .playing || now.state == .starting) ? .pause : .resume
            return try send(record) { engine, r in try engine.send(op, sessionID: r.sessionID, queueToken: r.queueToken) }
        }
    }

    /// Seek to an absolute position (the contract's `seconds`, ruled absolute).
    @discardableResult
    func seek(toSeconds seconds: Double) throws -> ListenStatus {
        try fenced {
            guard let record = try heldForTransport() else { throw ActionError(message: notListeningOnMacLine) }
            return try send(record) { engine, r in
                try engine.seek(toSeconds: max(0, seconds), sessionID: r.sessionID, queueToken: r.queueToken)
            }
        }
    }

    /// Seek by `delta` from where the engine IS, read fresh in the same fence.
    @discardableResult
    func seek(by delta: Double) throws -> ListenStatus {
        try fenced {
            guard let record = try heldForTransport() else { throw ActionError(message: notListeningOnMacLine) }
            let now = try send(record) { engine, r in try engine.send(.status, sessionID: r.sessionID, queueToken: r.queueToken) }
            guard let position = now.position else {
                throw ActionError(message: "Couldn't read where \(companionName) is in the song, so nothing was moved.")
            }
            return try send(record) { engine, r in
                try engine.seek(toSeconds: max(0, position + delta), sessionID: r.sessionID, queueToken: r.queueToken)
            }
        }
    }

    /// One op for `record`, its answer checked against the record's identity,
    /// the record following it. Refusals are settled here, in the fence.
    private func send(_ record: ListenSessionRecord,
                      _ op: (ListenEngine, ListenSessionRecord) throws -> ListenStatus) throws -> ListenStatus {
        do {
            let status = try op(engine(), record)
            guard Self.isOurs(status, record) else {
                throw ListenWireError.staleSession("", current: status)
            }
            try settle(record, with: status)
            return status
        } catch let error as ListenWireError {
            switch error {
            case .staleSession(_, let current), .nothingLoaded(_, let current), .playerFailed(_, let current):
                if let current, Self.isOurs(current, record) {
                    // Our session, still there (its queue stopped, or the
                    // player failed): kept, following it.
                    try settle(record, with: current)
                    throw ActionError(message: error.message)
                }
                if case .playerFailed = error, current == nil {
                    // G-B4: a transport failure that says nothing more is not
                    // a moved session: kept as it is.
                    throw ActionError(message: error.message)
                }
                // Not ours: settled by recovery's own status read (C-B2: only
                // a status refusal proves no session).
                switch try recoverHolding(record) {
                case .ended(let line), .unreachable(let line): throw ActionError(message: line)
                case .inFlight: throw ActionError(message: "\(companionName) is still starting this; try again in a moment.")
                case .resumed, .none: throw ActionError(message: error.message)
                }
            case .notRunning, .unreachable:
                if case .notRunning = error, seams.companionAbsent() {
                    // S2 (c): no Companion process.
                    if case .ended(let line) = try end(record, line: listenCompanionQuitLine) {
                        throw ActionError(message: line)
                    }
                }
                try keepRecovering(record, resume: record.phase == .recovering ? (record.resumePhase ?? .active) : record.phase)
                throw ActionError(message: companionNotReachableLine)
            default:
                throw ActionError(message: error.message)
            }
        }
    }

    /// The record for a transport op: held and settled (active or paused). A
    /// recovering or abandoned starting record is recovered first (this runs
    /// in the fence, so its starter is gone or done); stopping refuses.
    private func heldForTransport() throws -> ListenSessionRecord? {
        switch store.read() {
        case .none: refreshCache(); return nil
        case .unreadable(let why): throw ActionError(message: listenRecordUnreadableRefusal(why, surface: surface))
        case .held(let record):
            switch record.phase {
            case .active, .paused: return record
            case .recovering, .starting:
                switch try recoverHolding(record) {
                case .resumed(let now): return now
                case .inFlight: throw ActionError(message: "\(companionName) is still starting this; try again in a moment.")
                case .ended(let line), .unreachable(let line): throw ActionError(message: line)
                case .none: return nil
                }
            default:
                throw ActionError(message: "Listening on this Mac is still changing; try again in a moment.")
            }
        }
    }

    /// The record's phase follows what the engine says: playing is `active`;
    /// paused (a queue that ran out is paused, S2) or stopped is `paused`;
    /// starting is a first start in flight. Never cleared from here.
    private func settle(_ record: ListenSessionRecord, with status: ListenStatus) throws {
        let phase: ListenPhase
        switch status.state {
        case .playing: phase = .active
        case .paused, .stopped: phase = .paused
        case .starting: phase = .recovering
        }
        var next = record
        next.instanceID = status.instanceID
        if phase != record.phase || record.instanceID != status.instanceID {
            next.phase = phase
            next.resumePhase = phase == .recovering ? .active : nil
            next = advanced(next)
            try write(next)
        } else {
            refreshCache()
        }
        setStatus(status)
    }

    // MARK: Recovery

    /// Attach to the record: at TUI launch, before a CLI command acts on a
    /// held record, and when the poller asks. Inside the fence, so a
    /// transition another process is running (it holds the lock) is never
    /// judged abandoned: `lockTimeout` bounds the wait.
    @discardableResult
    func recover(lockTimeout: TimeInterval = OutputLock.defaultTimeout) throws -> ListenRecovery {
        try fenced(timeout: lockTimeout) {
            switch store.read() {
            case .none: refreshCache(); return .none
            case .unreadable(let why): return .unreachable(why)
            case .held(let record): return try recoverHolding(record)
            }
        }
    }

    private func recoverHolding(_ record: ListenSessionRecord) throws -> ListenRecovery {
        if record.phase == .stopping {
            // A Return that did not finish: finish it.
            do {
                return .ended(try stop(record).line)
            } catch let error as ActionError {
                return .unreachable(error.message)
            }
        }
        let status: ListenStatus
        do {
            status = try engine().send(.status, sessionID: record.sessionID, queueToken: record.queueToken)
        } catch let error as ListenWireError {
            switch error {
            case _ where error.provesNoSession:
                // S2 (b): Companion has no session.
                guard case .nothingLoaded(_, let current?) = error else { return .none }
                let restarted = record.instanceID != nil && current.instanceID != record.instanceID
                return try end(record, line: record.instanceID == nil ? "Listening on this Mac didn't start."
                                   : (restarted ? listenCompanionRestartedLine : listenSessionGoneLine))
            case .staleSession(_, let current), .nothingLoaded(_, let current), .playerFailed(_, let current):
                if let current, Self.isOurs(current, record) { return try resumeFrom(record, current) }
                return try sessionMoved(record, current: current)
            case .notRunning where seams.companionAbsent():
                return try end(record, line: listenCompanionQuitLine)                       // (c)
            default:
                // Never cleared for a Companion that does not answer clearly.
                try keepRecovering(record, resume: record.phase == .recovering ? (record.resumePhase ?? .active)
                                                                               : (record.phase == .starting ? .active : record.phase))
                return .unreachable(companionNotReachableLine)
            }
        }
        guard Self.isOurs(status, record) else { return try sessionMoved(record, current: status) }
        return try resumeFrom(record, status)
    }

    /// Companion answers for our identity: the record follows it. `starting`
    /// is a first start in flight (kept); a matching paused or stopped
    /// session is kept as paused (S2: only a confirmed stop ends it).
    private func resumeFrom(_ record: ListenSessionRecord, _ status: ListenStatus) throws -> ListenRecovery {
        setStatus(status)
        var next = record
        next.instanceID = status.instanceID
        switch status.state {
        case .starting:
            next.phase = .recovering
            next.resumePhase = .active
            next = advanced(next)
            try write(next)
            return .inFlight(next)
        case .playing:
            next.phase = .active
        case .paused, .stopped:
            next.phase = .paused
        }
        next.resumePhase = nil
        next = advanced(next)
        try write(next)
        return .resumed(next)
    }

    /// Companion does not hold our session. S2: it has NO session (null ids:
    /// (b), released); a session MusicTUI didn't start (never stopped here;
    /// the record goes inactive with a line); a start in flight (kept); or it
    /// said nothing (kept, unless its process is absent: (c)).
    private func sessionMoved(_ record: ListenSessionRecord, current: ListenStatus?) throws -> ListenRecovery {
        guard let current else {
            if seams.companionAbsent() { return try end(record, line: listenCompanionQuitLine) }
            try keepRecovering(record, resume: record.resumePhase ?? .active)
            return .unreachable("\(companionName) no longer has this listening session and didn't say what it has "
                                + "instead. MusicTUI stays paused; \(goBack).")
        }
        if current.state == .starting {
            try keepRecovering(record, resume: record.resumePhase ?? .active)
            return .inFlight(store.read().heldRecord ?? record)
        }
        let restarted = record.instanceID != nil && current.instanceID != record.instanceID
        if current.noSession {
            // Null ids outside a `nothing_loaded` status refusal: not S2 (b)'s
            // proof (C-B2). Kept.
            try keepRecovering(record, resume: record.resumePhase ?? .active)
            return .unreachable("\(companionName)'s answer didn't show clearly that it has no session. "
                                + "MusicTUI stays paused; \(goBack).")
        }
        // A session MusicTUI didn't start: not stopped; the record goes.
        return try end(record, line: restarted ? listenCompanionRestartedLine : listenAnotherSessionLine)
    }

    /// The record released after the session ended without our Stop.
    private func end(_ record: ListenSessionRecord, line: String) throws -> ListenRecovery {
        let outcome = try release(record, note: nil)
        return .ended(line + " " + outcome.line)
    }

    /// The record kept, `recovering`, fence held.
    private func keepRecovering(_ record: ListenSessionRecord, resume: ListenPhase) throws {
        var kept = record
        kept.phase = .recovering
        kept.resumePhase = resume == .recovering || resume == .starting || resume == .stopping ? .active : resume
        try write(advanced(kept))
    }

    // MARK: Polling

    /// What the poller shows while a session holds. Read-only: `listen.status`
    /// and the record, no lock. Nil when no session holds. A `starting` or
    /// `stopping` record is flagged for recovery (B3).
    func poll() -> ListenPoll? {
        let read = refresh()
        switch read {
        case .none: return nil
        case .unreadable(let why): return ListenPoll(record: nil, status: nil, problem: why, needsRecovery: false)
        case .held(let record):
            guard record.phase != .starting, record.phase != .stopping else {
                return ListenPoll(record: record, status: lastStatus, problem: nil, needsRecovery: true)
            }
            do {
                let status = try engine().send(.status, sessionID: record.sessionID, queueToken: record.queueToken)
                let ours = Self.isOurs(status, record)
                if ours { setStatus(status) }
                let wantPhase: ListenPhase
                switch status.state {
                case .playing: wantPhase = .active
                case .paused, .stopped: wantPhase = .paused
                case .starting: wantPhase = .recovering
                }
                return ListenPoll(record: record, status: ours ? status : nil,
                                  problem: ours ? nil : "\(companionName) is playing something else now.",
                                  needsRecovery: !ours || record.phase == .recovering || wantPhase != record.phase)
            } catch let error as ListenWireError {
                switch error {
                case .staleSession, .nothingLoaded, .playerFailed:
                    return ListenPoll(record: record, status: nil, problem: error.message, needsRecovery: true)
                case .notRunning where seams.companionAbsent():
                    return ListenPoll(record: record, status: nil, problem: listenCompanionQuitLine, needsRecovery: true)
                default:
                    return ListenPoll(record: record, status: nil, problem: companionNotReachableLine,
                                      needsRecovery: record.phase != .recovering)
                }
            } catch {
                return ListenPoll(record: record, status: nil, problem: companionNotReachableLine, needsRecovery: false)
            }
        }
    }

    // MARK: Private

    private func advanced(_ record: ListenSessionRecord) -> ListenSessionRecord {
        var next = record
        next.fence = max(record.fence + 1, (try? seams.takeRateFence()) ?? record.fence + 1)
        next.writer = seams.writer
        next.updatedAt = stamp()
        return next
    }

    /// Now, to the whole second: what the record's ISO 8601 date keeps.
    private func stamp() -> Date {
        Date(timeIntervalSince1970: seams.now().timeIntervalSince1970.rounded(.down))
    }

    private func write(_ record: ListenSessionRecord) throws {
        try store.write(record)
        cacheLock.lock()
        cachedRead = record.phase == .inactive ? .none(fence: record.fence) : .held(record)
        cacheLock.unlock()
    }

    private func refreshCache() { _ = refresh() }

    private func setStatus(_ status: ListenStatus?) {
        cacheLock.lock(); cachedStatus = status; cacheLock.unlock()
    }
}

/// One poll of a held session.
struct ListenPoll: Equatable {
    /// Nil only for an unreadable record.
    let record: ListenSessionRecord?
    /// The engine's answer for OUR session; nil when it did not answer for it.
    let status: ListenStatus?
    let problem: String?
    /// The shell runs `recover` on its action queue (with a short lock wait).
    let needsRecovery: Bool
}
