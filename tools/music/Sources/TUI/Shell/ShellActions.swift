// tools/music/Sources/TUI/Shell/ShellActions.swift
import Foundation

// MARK: - Status toast

/// A one-line message shown in the footer band, replacing the key hints.
/// The shell's only error/feedback channel: every user-initiated AppleScript
/// action used to be `_ = try?`, making a failed play/toggle/seek visually
/// identical to success.
///
/// Two lifetimes. A TRANSIENT status ("Playing X", "Paired with Y") expires
/// on its own after a few seconds. A message that means something will NOT
/// play (a refused play, queue or switch; songs skipped as unavailable)
/// carries no expiry: it stays until the next state change, because a
/// person who looked away must still be able to read why nothing, or not
/// everything, is playing.
struct StatusToast: Equatable {
    let text: String
    let isError: Bool
    /// nil: stays until the next state change.
    let expiresAt: Date?

    var staysUntilStateChange: Bool { expiresAt == nil }
}

/// The routing coordinator's two switch counters, read when a lasting
/// message is posted: a committed output or data-source switch moves one of
/// them, and that clears the message.
struct StatusSwitchStamp: Equatable {
    let epoch: Int
    let dataEpoch: Int
}

/// Thread-safe holder for the current toast (same shape as NowPlayingStore:
/// one lock, one value). Posted from the action queue or scenes; read by the
/// render loop once per iteration.
final class StatusStore {
    /// How long after a lasting message is posted a new track still counts as
    /// the start of the play that posted it, not as the next track change. A
    /// play posts its notice as soon as the output accepts the queue, and
    /// playback reports the first song a poll or two later; without this, a
    /// notice about skipped songs would vanish the moment its own play began.
    static let trackSettle: TimeInterval = 10

    private struct Lasting {
        let postedAt: Date
        let stamp: StatusSwitchStamp
        var track: String?
    }

    private let lock = NSLock()
    private var toast: StatusToast?
    /// Which post `toast` is, for `withdraw`.
    private var toastID = 0
    private var lastID = 0
    private var lasting: Lasting?
    private var lastTrack: String?
    private let switchStamp: () -> StatusSwitchStamp

    /// `switchStamp` reads the routing coordinator's switch counters; the
    /// default never moves (tests, and any store with no coordinator).
    init(switchStamp: @escaping () -> StatusSwitchStamp = { StatusSwitchStamp(epoch: 0, dataEpoch: 0) }) {
        self.switchStamp = switchStamp
    }

    /// `untilStateChange`: a won't-play message, which ignores `ttl` and stays
    /// until `stateChanged()`, the next track change, a committed output or
    /// data-source switch, or the next post (which replaces it).
    ///
    /// Returns this post's id, for `withdraw`.
    @discardableResult
    func post(_ text: String, error: Bool = false, ttl: TimeInterval = 3,
              untilStateChange: Bool = false, now: Date = Date()) -> Int {
        // Read before taking the lock: the coordinator has a lock of its own.
        let stamp = untilStateChange ? switchStamp() : nil
        lock.lock(); defer { lock.unlock() }
        lastID += 1
        toastID = lastID
        if let stamp {
            toast = StatusToast(text: text, isError: error, expiresAt: nil)
            lasting = Lasting(postedAt: now, stamp: stamp, track: lastTrack)
        } else {
            toast = StatusToast(text: text, isError: error, expiresAt: now.addingTimeInterval(ttl))
            lasting = nil
        }
        return toastID
    }

    /// Takes back the post `id` while it is still the one showing; any other
    /// message, later or earlier, is left alone. `replacingWith` shows in its
    /// place, as a message that stays until the next state change (what the
    /// play said before the warning replaced it).
    func withdraw(_ id: Int, replacingWith text: String? = nil, now: Date = Date()) {
        // Read before taking the lock: the coordinator has a lock of its own.
        let stamp = text != nil ? switchStamp() : nil
        lock.lock(); defer { lock.unlock() }
        guard toast != nil, toastID == id else { return }
        if let text, let stamp {
            lastID += 1
            toastID = lastID
            toast = StatusToast(text: text, isError: false, expiresAt: nil)
            lasting = Lasting(postedAt: now, stamp: stamp, track: lastTrack)
        } else {
            toast = nil
            lasting = nil
        }
    }

    /// Something the person did changed the state (a play started, a tab
    /// changed): a lasting message goes. A transient one keeps its own clock.
    func stateChanged() {
        lock.lock(); defer { lock.unlock() }
        clearLasting()
    }

    /// Once per render-loop iteration, with the track playback reports now
    /// (`statusTrackKey`). nil is not a change: a poll that failed or a queue
    /// still loading says nothing about which song is playing.
    func observe(track: String?, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        guard let track else { return }
        lastTrack = track
        guard var l = lasting else { return }
        if now < l.postedAt.addingTimeInterval(Self.trackSettle) || l.track == nil {
            // Still the play's own start (or the first song seen at all).
            l.track = track
            lasting = l
        } else if track != l.track {
            clearLasting()
        }
    }

    /// The active toast, or nil once expired (expiry clears it). A lasting
    /// message is gone once a switch has committed since it was posted.
    ///
    /// `holding`: a toast it answers true for outlives its own timer, because
    /// it is on screen as an error card, which stays until Esc (`dismiss`) or
    /// the next post. A lasting message still goes by the state-change rules.
    func current(now: Date = Date(), holding: (StatusToast) -> Bool = { _ in false }) -> StatusToast? {
        currentEntry(now: now, holding: holding)?.toast
    }

    /// `current`, with the post id it is: the shell keeps the id of the card
    /// it drew, so Esc or a click dismisses that post and never a newer one
    /// that happens to say the same thing.
    func currentEntry(now: Date = Date(), holding: (StatusToast) -> Bool = { _ in false }) -> (id: Int, toast: StatusToast)? {
        let stampNow = switchStamp()
        lock.lock(); defer { lock.unlock() }
        if let l = lasting, l.stamp != stampNow { clearLasting() }
        guard let t = toast else { return nil }
        if let expiry = t.expiresAt, now >= expiry, !holding(t) { toast = nil; return nil }
        return (toastID, t)
    }

    /// Esc or a click on an error card: takes post `id` away while it is still
    /// the toast showing. A newer message posted since the card was drawn is
    /// left alone, even one with the same words. Returns whether it dismissed
    /// anything.
    @discardableResult
    func dismiss(id: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard toast != nil, toastID == id else { return false }
        toast = nil
        lasting = nil
        return true
    }

    /// Caller holds `lock`.
    private func clearLasting() {
        guard lasting != nil else { return }
        lasting = nil
        toast = nil
    }
}

// MARK: - Action queue

/// A failure with a user-facing message; ActionRunner shows it as an error toast.
///
/// `LocalizedError` so a CLI command that lets it escape prints `message`:
/// ArgumentParser renders any other error with `String(describing:)`, which
/// would print `ActionError(message: "...")`.
struct ActionError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Throw an ActionError when a Bool-reporting helper failed.
func require(_ ok: Bool, _ message: String) throws {
    if !ok { throw ActionError(message: message) }
}

/// Runs user-initiated AppleScript off the input loop, serially (one queue for
/// the whole shell, so actions apply in press order), posting an error toast on
/// failure. The input loop never blocks on an osascript round-trip; the poller
/// reflects the effect on its next tick.
final class ActionRunner {
    private let queue = DispatchQueue(label: "music.shell.actions")
    /// Set on `queue`, so `supersedingMark()` can tell it is running there.
    private let queueKey = DispatchSpecificKey<Bool>()
    private let status: StatusStore
    private let onSuperseding: (() -> Void)?
    /// The Mac route's note of SpanDAC refusing to make the DAC the Mac's output
    /// (`route_output_refused`). An action whose play was refused says SpanDAC's
    /// sentence, not its own generic "Couldn't play ...".
    private let routeRefusal: RouteRefusalNote?
    private let supersedingLock = NSLock()
    private var supersedingEpoch = 0
    private var activeSupersedingEpoch = 0
    private var pendingNativeJumpPause = false
    private var pausedJumpNotedInActiveAction = false

    /// `onSuperseding` runs ON the action queue, just before the body of any
    /// action in `supersedingLabels`: the shell's play confirmer is told that
    /// a pause, skip, play or switch came after every request queued before
    /// it, in press order.
    init(status: StatusStore, onSuperseding: (() -> Void)? = nil, routeRefusal: RouteRefusalNote? = nil) {
        self.status = status
        self.onSuperseding = onSuperseding
        self.routeRefusal = routeRefusal
        queue.setSpecific(key: queueKey, value: true)
    }

    /// Blocks until every action queued so far has run. Tests only.
    func waitUntilIdle() { queue.sync {} }

    /// Actions that start something. Queuing one is a state change: a lasting
    /// message from before it goes at the keypress, so whatever this action
    /// then posts (its own refusal, its own skip notice) is what shows.
    static let startingLabels: Set<String> = ["Play", "Play/pause", "Shuffle", "Genius", "Skip", "Back"]

    /// Actions whose failure means something did not play or did not switch:
    /// their error stays until the next state change. Any other action's
    /// error (volume, seek, favorite, EQ...) is a transient status.
    static let wontPlayLabels: Set<String> = startingLabels.union(["Output", companionName])

    /// Actions after which an earlier play's late "hasn't started" result
    /// must not speak: anything that starts, pauses, skips or switches.
    static let supersedingLabels: Set<String> = wontPlayLabels.union(["Pause"])

    /// True while a newer superseding user action has already been enqueued
    /// after the action currently executing on `queue`. Long multi-step actions
    /// (such as native playlist stepping) poll this so a newer keypress cuts
    /// them short instead of waiting behind the full jump.
    var isCurrentActionSuperseded: Bool {
        supersedingLock.lock()
        defer { supersedingLock.unlock() }
        return supersedingEpoch != activeSupersedingEpoch
    }

    /// A mark for work the CURRENT action hands off the queue (review round
    /// 2, I3): the superseding epoch the running action was enqueued at. Off
    /// the queue it is the latest epoch. `isSuperseded(since:)` then says
    /// whether the person pressed anything that starts, pauses, skips, jumps,
    /// shuffles or switches after that action.
    func supersedingMark() -> Int {
        supersedingLock.lock()
        defer { supersedingLock.unlock() }
        return DispatchQueue.getSpecific(key: queueKey) != nil ? activeSupersedingEpoch : supersedingEpoch
    }

    /// True once a superseding action was enqueued after `mark`.
    func isSuperseded(since mark: Int) -> Bool {
        supersedingLock.lock()
        defer { supersedingLock.unlock() }
        return supersedingEpoch != mark
    }

    /// Called on `queue` when a multi-step native jump cancels while holding a
    /// temporary pause (or after stepping while paused). Ownership of that
    /// temporary pause carries across any superseded replacement actions until
    /// either a non-superseded transport action replaces playback or a
    /// `"Play/pause"` toggle consumes it (staying paused instead of unpausing
    /// an unintended intermediate track).
    func noteCancelledPausedNativeJump() {
        supersedingLock.lock()
        pendingNativeJumpPause = true
        pausedJumpNotedInActiveAction = true
        supersedingLock.unlock()
    }

    /// Explicitly relinquish any inherited temporary pause ownership once
    /// replacement playback has actually been started, even if a later action
    /// superseded the confirmation wait.
    func clearPendingNativeJumpPause() {
        supersedingLock.lock()
        pendingNativeJumpPause = false
        pausedJumpNotedInActiveAction = false
        supersedingLock.unlock()
    }

    func run(_ label: String, _ body: @escaping () throws -> Void) {
        run(label, unlessSupersededSince: nil, body)
    }

    /// Queues `body` only if no superseding action was enqueued since `mark`
    /// (review round 3, I1). The check and the enqueue are one step under the
    /// superseding lock, so a Pause or Skip pressed between a worker's own
    /// check and this hand-off can never be overtaken by a stale autoplay: it
    /// is either seen here (nothing is queued, returns false) or enqueued
    /// after this action and so runs after it. A plain `run` passes nil.
    @discardableResult
    func run(_ label: String, unlessSupersededSince mark: Int?, _ body: @escaping () throws -> Void) -> Bool {
        if mark == nil, Self.startingLabels.contains(label) { status.stateChanged() }
        let lasting = Self.wontPlayLabels.contains(label)
        let isSuperseding = Self.supersedingLabels.contains(label)
        let supersede = isSuperseding ? onSuperseding : nil
        let epochAtEnqueue: Int
        supersedingLock.lock()
        if let mark, supersedingEpoch != mark {
            supersedingLock.unlock()
            return false
        }
        if isSuperseding { supersedingEpoch += 1 }
        epochAtEnqueue = supersedingEpoch
        if mark != nil, Self.startingLabels.contains(label) { status.stateChanged() }
        // The lock stays held through the enqueue (review round 4): checking
        // the mark, taking the epoch and the FIFO enqueue are one step, so a
        // Pause can never be queued between them and run before this action
        // while its epoch says otherwise. `queue.async` does not block and the
        // closure takes the lock only when it runs, so this cannot deadlock.
        defer { supersedingLock.unlock() }
        queue.async {
            var skipPlayPause = false
            self.supersedingLock.lock()
            self.activeSupersedingEpoch = epochAtEnqueue
            self.pausedJumpNotedInActiveAction = false
            if isSuperseding, label == "Play/pause", self.pendingNativeJumpPause {
                self.pendingNativeJumpPause = false
                skipPlayPause = true
            }
            self.supersedingLock.unlock()
            supersede?()
            if skipPlayPause {
                self.status.post("Jump cancelled — playback paused.", ttl: 3)
                return
            }
            defer {
                if isSuperseding {
                    self.supersedingLock.lock()
                    if !self.pausedJumpNotedInActiveAction && self.supersedingEpoch == epochAtEnqueue {
                        self.pendingNativeJumpPause = false
                    }
                    self.supersedingLock.unlock()
                }
            }
            // Only an action that starts something speaks SpanDAC's refusal.
            let refusal = lasting ? self.routeRefusal : nil
            refusal?.clear()
            do { try body() } catch let e as ActionError {
                self.status.post(refusal?.take() ?? e.message, error: true, untilStateChange: lasting)
            } catch {
                self.status.post(refusal?.take() ?? "\(label) failed.", error: true, untilStateChange: lasting)
            }
        }
        return true
    }

    /// The same serial queue, with no status post and no state change: for
    /// work nobody pressed a key for (ending a Discover copy he has stopped
    /// listening to), which must still never interleave with a play.
    func enqueueQuiet(_ body: @escaping () -> Void) {
        queue.async(execute: body)
    }
}

// MARK: - Keypress coalescing

/// Accumulates relative deltas (master volume ±5 per press). Each keypress
/// enqueues one action, but the first action to run applies the whole
/// accumulated delta and the rest no-op — holding a key never builds an
/// osascript backlog.
final class DeltaAccumulator {
    private let lock = NSLock()
    private var delta = 0

    func add(_ d: Int) { lock.lock(); delta += d; lock.unlock() }

    /// The accumulated delta, zeroing it. 0 means an earlier action already applied it.
    func take() -> Int {
        lock.lock(); defer { lock.unlock() }
        let d = delta; delta = 0; return d
    }
}

/// Latest absolute target per key (per-speaker volume). Same skip-if-taken
/// pattern as DeltaAccumulator: queued actions for superseded targets no-op.
final class TargetAccumulator {
    private let lock = NSLock()
    private var targets: [String: Int] = [:]

    func set(_ key: String, _ value: Int) { lock.lock(); targets[key] = value; lock.unlock() }

    /// The pending target for `key`, removing it. nil means already applied.
    func take(_ key: String) -> Int? {
        lock.lock(); defer { lock.unlock() }
        return targets.removeValue(forKey: key)
    }
}

/// The track the footer's lasting message watches, or nil when playback
/// reports none (stopped, loading, or a poll that failed).
func statusTrackKey(_ snap: NowPlayingSnapshot) -> String? {
    if let bridge = snap.bridge {
        return bridge.title.isEmpty ? nil : trackKey(title: bridge.title, artist: bridge.artist)
    }
    if case .active(let np) = snap.outcome, !np.track.isEmpty {
        return trackKey(title: np.track, artist: np.artist)
    }
    return nil
}
