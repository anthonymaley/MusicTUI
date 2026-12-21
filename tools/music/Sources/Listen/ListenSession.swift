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
    /// Read back by name, and it is not what was saved (after one attempt to
    /// set it again). `missing`: saved speakers Music no longer has.
    case mismatch(found: [String], missing: [String] = [])
    /// Nothing to verify by name, and why: the Mac DAC route, no AirPlay
    /// device was selected, or a selection that could not be read (at Start
    /// or now). Only the last is an incomplete restore.
    case notChecked(String, incomplete: Bool = false)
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
    /// True only on INDEPENDENT evidence that no Companion process exists
    /// (not running per LaunchServices AND no socket file): the one proof of
    /// silence besides a confirmed stop (B4). A failed connect is not proof.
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
    /// The session's queue was replaced; the saved route is the original one.
    case replaced(ListenSessionRecord, ListenStatus)
}

enum ListenReturnOutcome: Equatable {
    case notListening
    /// Back on the saved route. `note`: what could not be confirmed.
    case returned(to: String, route: ListenRouteRestore, note: String?)
    /// The record could not be read; it was reset (after Companion was
    /// confirmed silent).
    case reset(String)

    var line: String {
        switch self {
        case .notListening: return notListeningOnMacLine
        case .reset(let why): return why
        case .returned(let name, let route, let note):
            var parts = ["Back to \(terminalSafeLine(name)). MusicTUI is paused."]
            switch route {
            case .verified: break
            case .notChecked(let why, let incomplete):
                if incomplete {
                    parts.append("Your AirPlay speakers weren't restored (\(why)); choose them on the Output tab.")
                }
            case .mismatch(let found, let missing):
                let now = found.isEmpty ? "no speakers" : found.joined(separator: " + ")
                var sentence = "AirPlay came back as \(terminalSafeLine(now))"
                if !missing.isEmpty {
                    sentence += " (\(terminalSafeLine(missing.joined(separator: " + "))) not found)"
                }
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
    /// A start or replacement is still in flight at Companion (`starting`):
    /// the record is kept and looked at again.
    case inFlight(ListenSessionRecord)
    /// The session ended (Companion restarted, or the start never took). The
    /// line says so.
    case ended(String)
    /// Companion did not answer, or could not be shown silent; the record is
    /// kept.
    case unreachable(String)
}

let notListeningOnMacLine = "Not listening on this Mac."
/// Companion's refusal named another process instance: it restarted.
let listenCompanionRestartedLine = "\(companionName) restarted, so listening on this Mac ended."
/// The same Companion now plays another session.
let listenAnotherSessionLine = "\(companionName) is playing something else now, so listening on this Mac ended."
/// Companion answered `stale_session` for a session that was playing, and
/// said nothing about its own (an older Companion).
let listenSessionGoneLine = "\(companionName) no longer has this listening session (it restarted, or something else "
    + "plays there now), so listening on this Mac ended."
/// No Companion process at all (independently established).
let listenCompanionQuitLine = "\(companionName) isn't running, so listening on this Mac ended."
let companionNotReachableLine = "\(companionName) not reachable. Still listening on this Mac; MusicTUI stays paused."
/// Every Output-tab and Mac-route change while a session holds (B5).
let listenOutputTabRefusal = "Listening on this Mac \u{2014} press o to go back first."
/// A prompt choice or delayed play made before the session changed (B6).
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
    /// answer: what Now and Output DRAW from without a file read per frame.
    /// Never what a transport decides from (I4).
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

    /// "press o to go back" / "run music output return to go back".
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

    var lastStatus: ListenStatus? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        return cachedStatus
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
    /// `startIndex` without adding them. A session already active or paused
    /// has its queue replaced (the saved route is the original one).
    ///
    /// `expectingFence` (B6): the durable session fence the caller's choice
    /// was made under (a prompt raised, a play reserved). If the session moved
    /// since, nothing is started.
    @discardableResult
    func start(ids: [String], startIndex: Int = 0, title: String, expectingFence: Int? = nil) throws -> ListenStartOutcome {
        let ids = ids.compactMap { validCatalogueSongID($0) }
        guard !ids.isEmpty else {
            throw ActionError(message: "There's nothing to listen to: no song has a valid Apple Music id.")
        }
        let start = min(max(0, startIndex), ids.count - 1)
        return try fenced {
            let read = store.read()
            if let expectingFence, read.fence != expectingFence {
                throw ActionError(message: listenChangedSinceLine)
            }
            switch read {
            case .unreadable(let why):
                throw ActionError(message: listenRecordUnreadableRefusal(why, surface: surface))
            case .held(var record):
                if record.phase == .recovering || record.phase == .starting {
                    // Gemini I3, Codex B3: settle it first (this fence holds
                    // the lock, so a transition still running elsewhere is not
                    // being judged).
                    switch try recoverHolding(record) {
                    case .resumed(let now): record = now
                    case .ended: return try startNew(ids: ids, startIndex: start, title: title,
                                                     lastFence: store.read().fence ?? record.fence)
                    case .inFlight, .unreachable(_), .none:
                        throw ActionError(message: "Listening on this Mac is still changing; try again in a moment.")
                    }
                }
                switch record.phase {
                case .active, .paused:
                    return try replaceQueue(record, ids: ids, startIndex: start, title: title)
                default:
                    throw ActionError(message: "Listening on this Mac is still changing; try again in a moment.")
                }
            case .none(let lastFence):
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

        // 2. Pause MusicTUI's player and confirm it.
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
                                      queueToken: record.queueToken, expect: nil)
        } catch let error as ListenWireError {
            switch error {
            case .unreachable, .notRunning:
                // It may be playing: keep the record and find out (recovery).
                try keepRecovering(record, resume: .active)
                throw ActionError(message: "\(companionName) didn't answer, so MusicTUI can't tell whether it's "
                                  + "playing. MusicTUI stays paused; \(goBack).")
            case .playerFailed(let detail, let current?), .startRefused(_, let detail, let current?),
                 .staleSession(let detail, let current?), .nothingLoaded(let detail, let current?):
                // A1: every start refusal carries Companion's session. Only a
                // silent Companion lets the fence go: stopped (our new ids, or
                // the old session unchanged), or stopped by us and confirmed.
                return try settleFailedStart(record, current: current, detail: detail)
            case .playerFailed(let detail, nil):
                return try settleFailedStart(record, current: nil, detail: detail)
            default:
                // Refused before any mutation (A1): nothing plays.
                try abandonStart(record)
                throw ActionError(message: "Listening on this Mac didn't start: \(error.message) MusicTUI is paused.")
            }
        }
        guard status.matches(sessionID: record.sessionID, queueToken: record.queueToken) else {
            return try settleFailedStart(record, current: status, detail: "\(companionName) answered for another session.")
        }
        switch status.state {
        case .playing:
            // 5. Active.
            record.instanceID = status.instanceID
            record.phase = .active
            record = advanced(record)
            try write(record)
            setStatus(status)
            return .started(record, status)
        case .starting:
            // A2: still in flight; kept, and looked at again.
            record.instanceID = status.instanceID
            try keepRecovering(record, resume: .active)
            throw ActionError(message: "\(companionName) is still starting this. It shows here once it plays; \(goBack).")
        case .paused, .stopped:
            return try settleFailedStart(record, current: status, detail: "\(companionName) didn't start playing this.")
        }
    }

    /// A start Companion answered for but is not playing ours: it may be
    /// stopped (the fence goes only once that is confirmed), or still hold
    /// something. The compensating stop must be confirmed too (B4).
    private func settleFailedStart(_ record: ListenSessionRecord, current: ListenStatus?, detail: String) throws -> ListenStartOutcome {
        if let current, current.state == .stopped {
            // Our new ids stopped (queue touched), or the old session unchanged
            // and stopped: Companion is silent.
            try abandonStart(record)
            throw ActionError(message: "Listening on this Mac didn't start: \(detail) MusicTUI is paused.")
        }
        var identities = [(record.sessionID, record.queueToken)]
        if let current, !current.sessionID.isEmpty, !current.queueToken.isEmpty,
           !current.matches(sessionID: record.sessionID, queueToken: record.queueToken) {
            identities.append((current.sessionID, current.queueToken))
        }
        switch proveSilent(identities, current: current) {
        case .silent:
            try abandonStart(record)
            throw ActionError(message: "Listening on this Mac didn't start: \(detail) MusicTUI is paused.")
        case .notProven(let why):
            try keepRecovering(record, resume: .active)
            throw ActionError(message: "Listening on this Mac didn't start, and \(why) MusicTUI stays paused; \(goBack).")
        }
    }

    /// A start that never took and Companion is silent: the route and rate
    /// follow go back, MusicTUI stays paused, and the record is inactive.
    private func abandonStart(_ record: ListenSessionRecord) throws {
        seams.resumeRateFollow(record.savedRoute)
        _ = seams.restoreRoute(record.savedRoute)
        var done = record
        done.phase = .inactive
        done.pending = nil
        try write(advanced(done))
        setStatus(nil)
    }

    /// B2: the replacement keeps the previous identity (`queueToken`) and the
    /// pending one until Companion says which is current, and sends `expect`
    /// so Companion refuses it when the previous one is not current.
    private func replaceQueue(_ record: ListenSessionRecord, ids: [String], startIndex: Int,
                              title: String) throws -> ListenStartOutcome {
        let pending = ListenPendingQueue(queueToken: seams.newID(), title: title, ids: ids)
        var next = record
        next.pending = pending
        next.phase = .starting
        next.resumePhase = record.phase
        next = advanced(next)
        try write(next)
        let status: ListenStatus
        do {
            status = try engine().start(ids: ids, startIndex: startIndex, sessionID: next.sessionID,
                                        queueToken: pending.queueToken,
                                        expect: (next.sessionID, record.queueToken))
        } catch let error as ListenWireError {
            switch error {
            case .unreachable, .notRunning:
                // Either queue may be the current one: both are kept.
                try keepRecovering(next, resume: .active)
                throw ActionError(message: companionNotReachableLine)
            case .staleSession(_, let current), .playerFailed(_, let current), .nothingLoaded(_, let current),
                 .startRefused(_, _, let current):
                // A1: the refusal carries what Companion has: the old session
                // unchanged (refused before the queue was touched), the new
                // ids (touched: stopped, or the player's real state), or
                // something else.
                if let current, current.matches(sessionID: next.sessionID, queueToken: record.queueToken) {
                    // The old one is still current: nothing changed for us.
                    var back = record
                    back.instanceID = current.instanceID
                    switch current.state {
                    case .playing: back.phase = .active
                    case .paused, .stopped: back.phase = .paused
                    case .starting: back.phase = record.phase
                    }
                    try write(advanced(back))
                    throw ActionError(message: error.message)
                }
                if let current, current.matches(sessionID: next.sessionID, queueToken: pending.queueToken) {
                    // The new one is current; it failed to play.
                    let adopted = adopt(next, current)
                    try write(adopted)
                    setStatus(current)
                    throw ActionError(message: "\(error.message) Listening on this Mac is paused; \(goBack).")
                }
                if case .startRefused = error {
                    // Refused with nothing of ours current: keep both
                    // identities and settle it in recovery.
                    try keepRecovering(next, resume: .active)
                    throw ActionError(message: error.message)
                }
                // Neither is ours any more: make sure nothing plays, then end,
                // then start this one afresh.
                switch try sessionMoved(next, current: current) {
                case .ended:
                    return try startNew(ids: ids, startIndex: startIndex, title: title,
                                        lastFence: store.read().fence ?? next.fence)
                case .unreachable(let line), .ended(let line):
                    throw ActionError(message: line)
                case .resumed, .inFlight, .none:
                    throw ActionError(message: error.message)
                }
            default:
                // Refused before any mutation (A1): the previous queue stands.
                try write(advanced(record))
                throw ActionError(message: error.message)
            }
        }
        guard status.matches(sessionID: next.sessionID, queueToken: pending.queueToken) else {
            try keepRecovering(next, resume: .active)
            throw ActionError(message: "\(companionName) answered for another queue. Checking where listening stands.")
        }
        let adopted = adopt(next, status)
        try write(adopted)
        setStatus(status)
        switch status.state {
        case .playing: return .replaced(adopted, status)
        case .starting: throw ActionError(message: "\(companionName) is still starting this.")
        case .paused, .stopped: throw ActionError(message: "\(companionName) didn't start playing this. "
                                                + "Listening on this Mac is paused; \(goBack).")
        }
    }

    /// The pending queue confirmed current: it becomes the record's identity.
    private func adopt(_ record: ListenSessionRecord, _ status: ListenStatus) -> ListenSessionRecord {
        var next = record
        if let pending = record.pending {
            next.queueToken = pending.queueToken
            next.title = pending.title
            next.ids = pending.ids
        }
        next.pending = nil
        next.instanceID = status.instanceID
        next.resumePhase = nil
        switch status.state {
        case .playing: next.phase = .active
        case .paused, .stopped: next.phase = .paused
        case .starting: next.phase = .recovering; next.resumePhase = .active
        }
        return advanced(next)
    }

    // MARK: Return

    /// `o` / `music output return`: stop Companion, confirm it stopped (or
    /// that no Companion process exists), pause MusicTUI and confirm it, put
    /// the saved route and rate follow back.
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

    /// The only way out of an unreadable record. Nothing in it can be trusted,
    /// so Companion is asked what it has (a refusal carries its current
    /// session), and that is stopped; the record is reset only once Companion
    /// is silent or provably absent (B4).
    private func resetUnreadable(_ why: String) throws -> ListenReturnOutcome {
        var current: ListenStatus?
        var probeFailed: String?
        do {
            current = try engine().send(.status, sessionID: "-", queueToken: "-")
        } catch let error as ListenWireError {
            switch error {
            case .staleSession(_, let c), .nothingLoaded(_, let c), .playerFailed(_, let c): current = c
            case .notOffered: break
            case .notRunning where seams.companionAbsent(): break
            default: probeFailed = error.message
            }
        }
        if let probeFailed {
            throw ActionError(message: "\(why) It wasn't reset: \(probeFailed)")
        }
        if let current, current.state != .stopped {
            guard !current.sessionID.isEmpty, !current.queueToken.isEmpty,
                  case .silent = proveSilent([(current.sessionID, current.queueToken)], current: current) else {
                throw ActionError(message: "\(why) It wasn't reset: \(companionName) is still playing and didn't stop.")
            }
        }
        let fence = (try? seams.takeRateFence()) ?? 0
        let paused = (try? seams.confirmMusicTUIPaused()) ?? false
        try write(ListenSessionRecord(fence: fence, phase: .inactive, sessionID: "", instanceID: nil,
                                      queueToken: "", savedRoute: seams.readRoute(), title: "", ids: [],
                                      resumePhase: nil, writer: seams.writer, updatedAt: stamp()))
        setStatus(nil)
        var line = "\(why) It was reset; \(companionName) is not playing."
        if !paused { line += " Couldn't confirm MusicTUI paused." }
        return .reset(line)
    }

    /// Return, for a caller inside the fence.
    private func stop(_ record: ListenSessionRecord) throws -> ListenReturnOutcome {
        var next = record
        next.phase = .stopping
        next.resumePhase = record.phase == .stopping ? record.resumePhase : record.phase
        next = advanced(next)
        try write(next)

        var identities = [(record.sessionID, record.queueToken)]
        if let pending = record.pending { identities.append((record.sessionID, pending.queueToken)) }
        switch proveSilent(identities, current: nil) {
        case .silent:
            break
        case .notProven(let why):
            // Not confirmed: the session stands as it was, fence held.
            var back = record
            if back.phase == .stopping { back.phase = .recovering; back.resumePhase = .active }
            try? write(advanced(back))
            throw ActionError(message: "Couldn't confirm \(companionName) stopped: \(why) Still listening on this Mac.")
        }
        return try release(record, line: nil)
    }

    /// Companion is silent: MusicTUI's pause is confirmed (I1), rate follow
    /// and the saved route come back, the record goes inactive.
    private func release(_ record: ListenSessionRecord, line: String?) throws -> ListenReturnOutcome {
        let paused = (try? seams.confirmMusicTUIPaused()) ?? false
        seams.resumeRateFollow(record.savedRoute)
        let route = seams.restoreRoute(record.savedRoute)
        var done = record
        done.phase = .inactive
        done.resumePhase = nil
        done.pending = nil
        try write(advanced(done))
        setStatus(nil)
        var notes: [String] = []
        if let line { notes.append(line) }
        if !paused { notes.append("Couldn't confirm MusicTUI paused.") }
        return .returned(to: record.savedRoute.displayName, route: route,
                         note: notes.isEmpty ? nil : notes.joined(separator: " "))
    }

    /// Whether nothing of `identities` (the record's, and any session
    /// Companion holds) plays at Companion: each is stopped and the stop
    /// confirmed, or Companion holds none of them and is itself stopped, or
    /// no Companion process exists (independently established).
    private enum Silence { case silent, notProven(String) }

    private func proveSilent(_ identities: [(String, String)], current known: ListenStatus?) -> Silence {
        var queue = identities
        var tried = Set<String>()
        var lastCurrent = known
        var retriedUnconfirmed = false
        while let (session, token) = queue.first {
            queue.removeFirst()
            guard tried.insert(session + "\u{1F}" + token).inserted else { continue }
            do {
                let status = try engine().send(.stop, sessionID: session, queueToken: token)
                guard status.matches(sessionID: session, queueToken: token) else {
                    return .notProven("\(companionName) answered for another session.")
                }
                guard status.state == .stopped else {
                    return .notProven("\(companionName) still reports \(status.state.rawValue).")
                }
                // Stopped. Companion has one session at a time: done.
                return .silent
            } catch let error as ListenWireError {
                switch error {
                case .stopUnconfirmed(let detail, _):
                    // A2: the player didn't confirm. One more try, then the
                    // fence stays (Return may be retried).
                    guard !retriedUnconfirmed else { return .notProven(detail) }
                    retriedUnconfirmed = true
                    tried.remove(session + "\u{1F}" + token)
                    queue.insert((session, token), at: 0)
                case .staleSession(_, let current), .nothingLoaded(_, let current), .playerFailed(_, let current),
                     .startRefused(_, _, let current):
                    guard let current else {
                        lastCurrent = nil
                        if seams.companionAbsent() { return .silent }
                        return .notProven("\(companionName) didn't say what it is playing.")
                    }
                    lastCurrent = current
                    if current.state == .stopped { return .silent }
                    if current.state == .starting {
                        return .notProven("\(companionName) is still starting something.")
                    }
                    // Something else is current and not stopped: stop it
                    // too (only MusicTUI starts listening sessions).
                    guard !current.sessionID.isEmpty, !current.queueToken.isEmpty else {
                        return .notProven("\(companionName) reports \(current.state.rawValue) with no session.")
                    }
                    queue.append((current.sessionID, current.queueToken))
                case .notOffered:
                    // A Companion with no listen engine cannot be listening.
                    return .silent
                case .notRunning:
                    if seams.companionAbsent() { return .silent }
                    return .notProven("\(companionName) couldn't be reached, and it may still be running.")
                case .unlicensed(let sentence):
                    return .notProven("\(companionName) refused to stop (\(sentence)).")
                default:
                    return .notProven(error.message)
                }
            } catch {
                return .notProven(error.localizedDescription)
            }
        }
        if let lastCurrent, lastCurrent.state == .stopped { return .silent }
        return .notProven("\(companionName) didn't confirm it stopped.")
    }

    // MARK: Transport

    /// Pause, resume, next, previous: redirected here while a session holds.
    /// Against the record read inside the fence; returns the engine's answer.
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

    /// Seek by `delta` from where the engine IS, read fresh in the same fence
    /// (I4, Gemini I5): never from a cached position.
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
            guard status.matches(sessionID: record.sessionID, queueToken: record.queueToken),
                  record.instanceID == nil || status.instanceID == record.instanceID else {
                throw ListenWireError.staleSession("", current: status)
            }
            try settle(record, with: status)
            return status
        } catch let error as ListenWireError {
            switch error {
            case .staleSession(_, let current):
                switch try sessionMoved(record, current: current) {
                case .ended(let line), .unreachable(let line): throw ActionError(message: line)
                case .resumed, .inFlight, .none: throw ActionError(message: error.message)
                }
            case .nothingLoaded(let detail, let current), .playerFailed(let detail, let current):
                if let current, current.matches(sessionID: record.sessionID, queueToken: record.queueToken),
                   record.instanceID == nil || current.instanceID == record.instanceID {
                    // Our session, its queue stopped: kept, paused.
                    try settle(record, with: current)
                    throw ActionError(message: error.message)
                }
                switch try sessionMoved(record, current: current) {
                case .ended(let line), .unreachable(let line): throw ActionError(message: line)
                case .resumed, .inFlight, .none: throw ActionError(message: detail)
                }
            case .notRunning, .unreachable:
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
    /// paused, or a queue that ran out (stopped), is `paused`; starting is a
    /// start in flight. A paused session is never cleared.
    private func settle(_ record: ListenSessionRecord, with status: ListenStatus) throws {
        setStatus(status)
        let phase: ListenPhase
        switch status.state {
        case .playing: phase = .active
        case .paused, .stopped: phase = .paused
        case .starting: phase = .recovering
        }
        guard phase != record.phase || record.instanceID != status.instanceID else { refreshCache(); return }
        var next = record
        next.phase = phase
        next.instanceID = status.instanceID
        next.resumePhase = phase == .recovering ? .active : nil
        try write(advanced(next))
    }

    // MARK: Recovery

    /// Attach to the record: at TUI launch, before a CLI command acts on a
    /// held record, and when the poller asks. Inside the fence, so a
    /// transition another process is running (it holds the lock) is never
    /// judged abandoned: `lockTimeout` bounds the wait, and a busy lock
    /// changes nothing.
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
                let outcome = try stop(record)
                return .ended(outcome.line)
            } catch let error as ActionError {
                return .unreachable(error.message)
            }
        }
        let status: ListenStatus
        do {
            status = try engine().send(.status, sessionID: record.sessionID, queueToken: record.queueToken)
        } catch let error as ListenWireError {
            switch error {
            case .staleSession(_, let current), .nothingLoaded(_, let current), .playerFailed(_, let current):
                if let current, let pending = record.pending,
                   current.matches(sessionID: record.sessionID, queueToken: pending.queueToken) {
                    // A replacement that reached Companion: adopt it.
                    let adopted = adopt(record, current)
                    try write(adopted)
                    setStatus(current)
                    return adopted.phase == .recovering ? .inFlight(adopted) : .resumed(adopted)
                }
                if let current, current.matches(sessionID: record.sessionID, queueToken: record.queueToken) {
                    // Ours, queue stopped (nothing_loaded): paused, kept.
                    return try resumeFrom(record, current)
                }
                return try sessionMoved(record, current: current)
            case .notRunning where seams.companionAbsent():
                return try end(record, line: listenCompanionQuitLine)
            case .notOffered:
                // The Companion running now has no listen engine.
                return try end(record, line: listenSessionGoneLine)
            default:
                // Never cleared for a Companion that does not answer.
                try keepRecovering(record, resume: record.phase == .recovering ? (record.resumePhase ?? .active)
                                                                               : (record.phase == .starting ? .active : record.phase))
                return .unreachable(companionNotReachableLine)
            }
        }
        if let known = record.instanceID, status.instanceID != known {
            // Our ids answered by another process instance: it restarted.
            return try sessionMoved(record, current: status, forceRestart: true)
        }
        guard status.matches(sessionID: record.sessionID, queueToken: record.queueToken) else {
            return try sessionMoved(record, current: status)
        }
        return try resumeFrom(record, status)
    }

    /// Companion answers for our (previous) identity: the record follows it.
    /// A pending replacement that never became current is dropped. `starting`
    /// is a start in flight (kept); a matching paused session is preserved;
    /// only a first start that ended stopped is over (Companion is silent).
    private func resumeFrom(_ record: ListenSessionRecord, _ status: ListenStatus) throws -> ListenRecovery {
        setStatus(status)
        var next = record
        next.instanceID = status.instanceID
        next.pending = nil
        switch status.state {
        case .starting:
            next.phase = .recovering
            next.resumePhase = .active
            next = advanced(next)
            try write(next)
            return .inFlight(next)
        case .stopped where record.phase == .starting && record.instanceID == nil && record.pending == nil:
            return try end(record, line: "Listening on this Mac didn't start.")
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

    /// Companion no longer holds our session. Before the fence goes, whatever
    /// it holds instead is stopped and the stop confirmed (or it is stopped
    /// already, or no Companion process exists); otherwise the record stays
    /// (B2, B4). The line says why: another `instance_id` is a restart; the
    /// same instance with another session or token is a takeover; no
    /// `listen` object is the neutral line.
    private func sessionMoved(_ record: ListenSessionRecord, current: ListenStatus?,
                              forceRestart: Bool = false) throws -> ListenRecovery {
        let line: String
        if record.instanceID == nil && record.pending == nil {
            line = "Listening on this Mac didn't start."
        } else if let current {
            line = forceRestart || (record.instanceID != nil && current.instanceID != record.instanceID)
                ? listenCompanionRestartedLine : listenAnotherSessionLine
        } else {
            line = listenSessionGoneLine
        }
        guard let current else {
            if seams.companionAbsent() { return try end(record, line: line) }
            try keepRecovering(record, resume: record.resumePhase ?? .active)
            return .unreachable("\(companionName) no longer has this listening session and didn't say what it has "
                                + "instead. MusicTUI stays paused; \(goBack).")
        }
        if current.state == .starting {
            // A2: a start in flight at Companion (its stale reply for our old
            // ids says `starting`): never a takeover. Kept, looked at again.
            try keepRecovering(record, resume: record.resumePhase ?? .active)
            return .inFlight(try store.read().heldRecord ?? record)
        }
        if current.state != .stopped {
            guard !current.sessionID.isEmpty, !current.queueToken.isEmpty,
                  case .silent = proveSilent([(current.sessionID, current.queueToken)], current: current) else {
                try keepRecovering(record, resume: record.resumePhase ?? .active)
                return .unreachable("\(companionName) is still playing and didn't stop. MusicTUI stays paused; \(goBack).")
            }
        }
        return try end(record, line: line)
    }

    /// The session is over without our Stop and Companion is silent: MusicTUI's
    /// pause is confirmed, the route and rate follow go back (verified by
    /// name), the record is inactive.
    private func end(_ record: ListenSessionRecord, line: String) throws -> ListenRecovery {
        let outcome = try release(record, line: nil)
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
    /// `stopping` record is flagged for recovery (B3): the recovery waits only
    /// briefly for the lock, so one still running elsewhere is left alone.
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
                let ours = status.matches(sessionID: record.sessionID, queueToken: record.queueToken)
                    && (record.instanceID == nil || record.instanceID == status.instanceID)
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

    /// Now, to the whole second: what the record's ISO 8601 date keeps, so a
    /// record read back equals the one written.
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
    /// Companion answered for another session, a recovering record can be
    /// resolved, or a starting/stopping record may have been abandoned: the
    /// shell runs `recover` on its action queue (with a short lock wait).
    let needsRecovery: Bool
}
