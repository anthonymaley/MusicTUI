// tools/music/Sources/TUI/Shell/ListenShell.swift
//
// The shell's half of listening on this Mac (Option B §2.2, §2.3): the Return
// key, the global transport while a session holds, and attaching to a record
// left by another process (the CLI, or the TUI before this one). Pure where a
// test can reach it; the shell loop calls these.
import Foundation

/// The Return key: `o`, on the Now and Output tabs only, and never while a
/// scene takes raw text (the DJ box, a search, a filter). The keymap check of
/// 2026-12-20: `b` is Jump to Album on Now, `r` repeat/retry, `h` vim left;
/// `o` was bound nowhere.
let listenReturnKey: KeyPress = .char("o")

func listenReturnKeyApplies(_ key: KeyPress, scene: SceneID, capturing: Bool) -> Bool {
    guard !capturing, key == listenReturnKey else { return false }
    return scene == .nowPlaying || scene == .speakers
}

/// Which listen op a global key means while a session holds; nil for a global
/// that is not transport (it routes as usual, and the coordinator refuses
/// anything that would reach MusicTUI's paused player).
enum ListenGlobalOp: Equatable { case toggle, next, previous }

func listenGlobalOp(_ action: GlobalAction) -> ListenGlobalOp? {
    switch action {
    case .playPause: return .toggle
    case .next: return .next
    case .prev: return .previous
    default: return nil
    }
}

/// The action-runner label for a listen op: the same superseding labels the
/// shipped keys use, so a late "hasn't started" from an earlier play stays
/// quiet after them.
func listenGlobalLabel(_ op: ListenGlobalOp) -> String {
    switch op {
    case .toggle: return "Play/pause"
    case .next: return "Skip"
    case .previous: return "Back"
    }
}

/// Runs one global transport op on the listen engine.
func performListenGlobal(_ op: ListenGlobalOp, listen: ListenSessionController) throws {
    switch op {
    case .toggle: try listen.togglePlayPause()
    case .next: try listen.transport(.next)
    case .previous: try listen.transport(.previous)
    }
}

/// What the shell says after `recover`: nothing when the session stands or
/// there is none.
func listenRecoveryLine(_ outcome: ListenRecovery?) -> String? {
    switch outcome {
    case .ended(let line)?, .unreachable(let line)?: return line
    case .resumed?, .inFlight?, .none?, nil: return nil
    }
}

/// At most one recovery waits on the action queue at a time: the poller asks
/// once a second while Companion answers for another session.
final class ListenRecoveryScheduler {
    private let lock = NSLock()
    private var pending = false

    /// `enqueue` puts the work on the action queue; `recover` runs there.
    func schedule(enqueue: (@escaping () -> Void) -> Void, recover: @escaping () -> Void) {
        lock.lock()
        guard !pending else { lock.unlock(); return }
        pending = true
        lock.unlock()
        enqueue { [self] in
            recover()
            lock.lock(); pending = false; lock.unlock()
        }
    }

    var isPending: Bool { lock.lock(); defer { lock.unlock() }; return pending }
}
