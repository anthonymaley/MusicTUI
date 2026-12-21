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
protocol ListenOrdering: AnyObject {
    func withListenFence<T>(_ body: () throws -> T) throws -> T
}

/// Only `output.lock`: for a composition with no coordinator (tests).
final class OutputLockListenOrdering: ListenOrdering {
    let lock: OutputLock
    init(lock: OutputLock) { self.lock = lock }
    func withListenFence<T>(_ body: () throws -> T) throws -> T {
        do { return try lock.withLock(body) } catch let error as OutputLockError {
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
    /// set it again).
    case mismatch(found: [String])
    /// Nothing to verify by name (the Mac DAC route, or no AirPlay device was
    /// selected), or the read failed; the reason says which.
    case notChecked(String)
}

/// Everything a transition touches outside the record and the engine.
/// Production composes them in `ListenSessionController.live`; tests pass
/// fakes, so no test can pause Music.app, read AirPlay or move the real fence.
struct ListenSessionSeams {
    /// Whether sound goes to MusicTUI's own player now (not a Companion
    /// output, no play-out). Asked inside the fence at Start.
    var outputIsMusicTUI: () -> Bool
    /// Pause MusicTUI's player and confirm, by reading it back, that it is
    /// not playing. False or a throw: not confirmed.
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
    /// The record could not be read; it was reset.
    case reset(String)

    var line: String {
        switch self {
        case .notListening: return notListeningOnMacLine
        case .reset(let why): return why
        case .returned(let name, let route, let note):
            var parts = ["Back to \(terminalSafeLine(name)). MusicTUI is paused."]
            switch route {
            case .verified, .notChecked: break
            case .mismatch(let found):
                let now = found.isEmpty ? "no speakers" : found.joined(separator: " + ")
                parts.append("AirPlay came back as \(terminalSafeLine(now)); choose your speakers on the Output tab.")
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
    /// The session ended (Companion restarted, or the start never took). The
    /// line says so.
    case ended(String)
    /// Companion did not answer; the record is kept.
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
let companionNotReachableLine = "\(companionName) not reachable. Still listening on this Mac; MusicTUI stays paused."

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
    /// answer: what Now and Output draw from without a file read per frame.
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
    @discardableResult
    func start(ids: [String], startIndex: Int = 0, title: String) throws -> ListenStartOutcome {
        let ids = ids.compactMap { validCatalogueSongID($0) }
        guard !ids.isEmpty else {
            throw ActionError(message: "There's nothing to listen to: no song has a valid Apple Music id.")
        }
        let start = min(max(0, startIndex), ids.count - 1)
        return try ordering.withListenFence {
            switch store.read() {
            case .unreadable(let why):
                throw ActionError(message: listenRecordUnreadableRefusal(why, surface: surface))
            case .held(let record):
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
                                      queueToken: record.queueToken)
        } catch let error as ListenWireError {
            switch error {
            case .unreachable:
                // It may be playing: keep the record and find out (recovery).
                record.phase = .recovering
                record.resumePhase = .active
                try? write(advanced(record))
                throw ActionError(message: "\(companionName) didn't answer, so MusicTUI can't tell whether it's "
                                  + "playing. MusicTUI stays paused; \(goBack).")
            default:
                try abandonStart(record)
                throw ActionError(message: "Listening on this Mac didn't start: \(error.message) MusicTUI is paused.")
            }
        }
        guard status.matches(sessionID: record.sessionID, queueToken: record.queueToken), status.state == .playing else {
            _ = try? engine.send(.stop, sessionID: record.sessionID, queueToken: record.queueToken)
            try abandonStart(record)
            throw ActionError(message: "\(companionName) didn't start playing this, so listening on this Mac "
                              + "didn't start. MusicTUI is paused.")
        }
        // 5. Active.
        record.instanceID = status.instanceID
        record.phase = .active
        record = advanced(record)
        try write(record)
        setStatus(status)
        return .started(record, status)
    }

    /// A start that never took: the route and rate follow go back, MusicTUI
    /// stays paused, and the record is inactive.
    private func abandonStart(_ record: ListenSessionRecord) throws {
        seams.resumeRateFollow(record.savedRoute)
        _ = seams.restoreRoute(record.savedRoute)
        var done = record
        done.phase = .inactive
        try write(advanced(done))
    }

    private func replaceQueue(_ record: ListenSessionRecord, ids: [String], startIndex: Int,
                              title: String) throws -> ListenStartOutcome {
        var next = record
        next.queueToken = seams.newID()
        next.title = title
        next.ids = ids
        next.phase = .starting
        next.resumePhase = record.phase
        next = advanced(next)
        try write(next)
        let status: ListenStatus
        do {
            status = try engine().start(ids: ids, startIndex: startIndex, sessionID: next.sessionID,
                                        queueToken: next.queueToken)
        } catch let error as ListenWireError {
            if case .unreachable = error {
                next.phase = .recovering
                next.resumePhase = .active
                try? write(advanced(next))
            } else {
                // Companion refused; the old queue is still its current one.
                try? write(advanced(record))
            }
            throw ActionError(message: error.message)
        }
        guard status.matches(sessionID: next.sessionID, queueToken: next.queueToken),
              status.instanceID == record.instanceID || record.instanceID == nil,
              status.state == .playing else {
            next.phase = .recovering
            next.resumePhase = .active
            try? write(advanced(next))
            throw ActionError(message: "\(companionName) didn't start playing this. Checking where listening stands.")
        }
        next.instanceID = status.instanceID
        next.phase = .active
        next.resumePhase = nil
        next = advanced(next)
        try write(next)
        setStatus(status)
        return .replaced(next, status)
    }

    // MARK: Return

    /// `o` / `music output return`: stop Companion, confirm it stopped, put the
    /// saved route and rate follow back, leave MusicTUI paused.
    @discardableResult
    func returnToSavedOutput() throws -> ListenReturnOutcome {
        try ordering.withListenFence {
            switch store.read() {
            case .none:
                refreshCache()
                return .notListening
            case .unreadable(let why):
                // The only way out of an unreadable record: reset it. Nothing
                // in it can be trusted, so nothing in it is sent to Companion.
                let fence = (try? seams.takeRateFence()) ?? 0
                try write(ListenSessionRecord(fence: fence, phase: .inactive, sessionID: "", instanceID: nil,
                                              queueToken: "", savedRoute: seams.readRoute(), title: "", ids: [],
                                              resumePhase: nil, writer: seams.writer, updatedAt: stamp()))
                return .reset("\(why) It was reset. If \(companionName) is still playing, pause it there.")
            case .held(let record):
                return try stop(record)
            }
        }
    }

    /// Steps 1-5 of Return, for a caller inside the fence.
    private func stop(_ record: ListenSessionRecord) throws -> ListenReturnOutcome {
        var next = record
        next.phase = .stopping
        next.resumePhase = record.phase == .stopping ? record.resumePhase : record.phase
        next = advanced(next)
        try write(next)

        var note: String?
        do {
            let status = try engine().send(.stop, sessionID: record.sessionID, queueToken: record.queueToken)
            guard status.state == .stopped || !status.matches(sessionID: record.sessionID, queueToken: record.queueToken)
            else { throw ListenWireError.refused("it is still playing") }
        } catch let error as ListenWireError {
            switch error {
            case .staleSession:
                // Companion's current session is not ours: ours is not playing.
                break
            case .notRunning:
                // No Companion process: nothing of ours can be playing.
                break
            case .unlicensed(let sentence):
                // Companion refuses every op while not serving. MusicTUI is not
                // held hostage by a licence; the person is told what it said.
                note = "\(companionName) said: \(sentence) If it is still playing, pause it there."
            default:
                // Not confirmed: the session stands as it was.
                var back = record
                back.resumePhase = record.resumePhase
                try? write(advanced(back))
                throw ActionError(message: "Couldn't confirm \(companionName) stopped (\(error.message)) "
                                  + "Still listening on this Mac.")
            }
        }
        seams.resumeRateFollow(record.savedRoute)
        let route = seams.restoreRoute(record.savedRoute)
        var done = next
        done.phase = .inactive
        done.resumePhase = nil
        try write(advanced(done))
        setStatus(nil)
        return .returned(to: record.savedRoute.displayName, route: route, note: note)
    }

    // MARK: Transport

    /// Play/pause, next, previous, seek: redirected here while a session
    /// holds. Returns the engine's answer.
    @discardableResult
    func transport(_ op: ListenTransportOp, seekSeconds: Double? = nil) throws -> ListenStatus {
        try ordering.withListenFence {
            guard let record = try heldForTransport() else { throw ActionError(message: notListeningOnMacLine) }
            do {
                let status: ListenStatus
                if let seekSeconds {
                    status = try engine().seek(toSeconds: max(0, seekSeconds), sessionID: record.sessionID,
                                               queueToken: record.queueToken)
                } else {
                    status = try engine().send(op, sessionID: record.sessionID, queueToken: record.queueToken)
                }
                guard status.matches(sessionID: record.sessionID, queueToken: record.queueToken),
                      record.instanceID == nil || status.instanceID == record.instanceID else {
                    throw ListenWireError.staleSession("", current: status)
                }
                try settle(record, with: status)
                return status
            } catch let error as ListenWireError {
                switch error {
                case .staleSession(_, let current):
                    // Companion no longer has our session: the refusal says
                    // whose it has now; end ours with the line that fits.
                    switch try sessionMoved(record, current: current) {
                    case .ended(let line), .unreachable(let line): throw ActionError(message: line)
                    case .resumed, .none: throw ActionError(message: error.message)
                    }
                case .nothingLoaded(let detail, let current):
                    // Our session's queue stopped: a paused session, kept.
                    if let current, current.matches(sessionID: record.sessionID, queueToken: record.queueToken),
                       record.instanceID == nil || current.instanceID == record.instanceID {
                        try settle(record, with: current)
                        throw ActionError(message: error.message)
                    }
                    switch try sessionMoved(record, current: current) {
                    case .ended(let line), .unreachable(let line): throw ActionError(message: line)
                    case .resumed, .none: throw ActionError(message: detail)
                    }
                case .notRunning, .unreachable:
                    var kept = record
                    if kept.phase != .recovering { kept.resumePhase = kept.phase }
                    kept.phase = .recovering
                    try? write(advanced(kept))
                    throw ActionError(message: companionNotReachableLine)
                default:
                    throw ActionError(message: error.message)
                }
            }
        }
    }

    /// Space: pause when the engine plays, resume otherwise.
    @discardableResult
    func togglePlayPause() throws -> ListenStatus {
        let playing: Bool
        switch current {
        case .held(let record): playing = (lastStatus?.state ?? (record.phase == .active ? .playing : .paused)) == .playing
        default: playing = false
        }
        return try transport(playing ? .pause : .resume)
    }

    /// The record for a transport op: held and settled (active or paused). A
    /// recovering record is recovered first; starting/stopping refuse.
    private func heldForTransport() throws -> ListenSessionRecord? {
        switch store.read() {
        case .none: refreshCache(); return nil
        case .unreadable(let why): throw ActionError(message: listenRecordUnreadableRefusal(why, surface: surface))
        case .held(let record):
            switch record.phase {
            case .active, .paused: return record
            case .recovering:
                switch try recoverHolding(record) {
                case .resumed(let now): return now
                case .ended(let line), .unreachable(let line): throw ActionError(message: line)
                case .none: return nil
                }
            default:
                throw ActionError(message: "Listening on this Mac is still changing; try again in a moment.")
            }
        }
    }

    /// The record's phase follows what the engine says: playing is `active`;
    /// paused, or a queue that ran out (stopped), is `paused`. A paused
    /// session is never cleared.
    private func settle(_ record: ListenSessionRecord, with status: ListenStatus) throws {
        setStatus(status)
        let phase: ListenPhase = status.state == .playing ? .active : .paused
        guard phase != record.phase || record.instanceID != status.instanceID else { refreshCache(); return }
        var next = record
        next.phase = phase
        next.instanceID = status.instanceID
        next.resumePhase = nil
        try write(advanced(next))
    }

    // MARK: Recovery

    /// Attach to the record: at TUI launch, before a CLI command acts on a
    /// held record, and when the poller sees Companion answer for another
    /// session.
    @discardableResult
    func recover() throws -> ListenRecovery {
        try ordering.withListenFence {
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
            case .staleSession(_, let current), .nothingLoaded(_, let current):
                return try sessionMoved(record, current: current)
            case .notRunning, .unreachable, .unlicensed:
                // Never cleared for a Companion that does not answer.
                var kept = record
                if kept.phase != .recovering { kept.resumePhase = kept.phase }
                kept.phase = .recovering
                try? write(advanced(kept))
                return .unreachable(companionNotReachableLine)
            default:
                return .unreachable(error.message)
            }
        }
        if let known = record.instanceID, status.instanceID != known {
            return try end(record, line: listenCompanionRestartedLine)
        }
        guard status.matches(sessionID: record.sessionID, queueToken: record.queueToken) else {
            return try end(record, line: listenAnotherSessionLine)
        }
        if record.phase == .starting && status.state != .playing && record.instanceID == nil {
            return try end(record, line: "Listening on this Mac didn't start.")
        }
        var next = record
        next.instanceID = status.instanceID
        next.phase = status.state == .playing ? .active : .paused
        next.resumePhase = nil
        next = advanced(next)
        try write(next)
        setStatus(status)
        return .resumed(next)
    }

    /// Companion refused our session (`stale_session`, or `nothing_loaded` for
    /// another). The current `listen` object it carried says why: another
    /// `instance_id` is a restart; the same instance with another session or
    /// token is a session that took over; none is the neutral line.
    private func sessionMoved(_ record: ListenSessionRecord, current: ListenStatus?) throws -> ListenRecovery {
        guard let known = record.instanceID else {
            return try end(record, line: "Listening on this Mac didn't start.")
        }
        guard let current else { return try end(record, line: listenSessionGoneLine) }
        if current.instanceID != known { return try end(record, line: listenCompanionRestartedLine) }
        return try end(record, line: listenAnotherSessionLine)
    }

    /// The session is over without our Stop: the route and rate follow go
    /// back (verified by name), MusicTUI stays paused, the record is inactive.
    private func end(_ record: ListenSessionRecord, line: String) throws -> ListenRecovery {
        seams.resumeRateFollow(record.savedRoute)
        let route = seams.restoreRoute(record.savedRoute)
        var done = record
        done.phase = .inactive
        done.resumePhase = nil
        try write(advanced(done))
        setStatus(nil)
        let back = ListenReturnOutcome.returned(to: record.savedRoute.displayName, route: route, note: nil).line
        return .ended(line + " " + back)
    }

    // MARK: Polling

    /// What the poller shows while a session holds. Read-only: `listen.status`
    /// and the record, no lock. Nil when no session holds.
    func poll() -> ListenPoll? {
        let read = refresh()
        switch read {
        case .none: return nil
        case .unreadable(let why): return ListenPoll(record: nil, status: nil, problem: why, needsRecovery: false)
        case .held(let record):
            guard record.phase != .starting, record.phase != .stopping else {
                return ListenPoll(record: record, status: lastStatus, problem: nil, needsRecovery: false)
            }
            do {
                let status = try engine().send(.status, sessionID: record.sessionID, queueToken: record.queueToken)
                let ours = status.matches(sessionID: record.sessionID, queueToken: record.queueToken)
                    && (record.instanceID == nil || record.instanceID == status.instanceID)
                if ours { setStatus(status) }
                let phaseMoved = ours && ((status.state == .playing) != (record.phase == .active))
                return ListenPoll(record: record, status: ours ? status : nil,
                                  problem: ours ? nil : "\(companionName) is playing something else now.",
                                  needsRecovery: !ours || record.phase == .recovering || phaseMoved)
            } catch let error as ListenWireError {
                if case .staleSession = error {
                    return ListenPoll(record: record, status: nil, problem: error.message, needsRecovery: true)
                }
                return ListenPoll(record: record, status: nil, problem: companionNotReachableLine,
                                  needsRecovery: record.phase != .recovering)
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
    /// Companion answered for another session, or a recovering record can be
    /// resolved: the shell runs `recover` on its action queue.
    let needsRecovery: Bool
}
