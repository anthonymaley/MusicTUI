// tools/music/Sources/TUI/Shell/Router.swift
import Foundation

enum SceneID: Equatable {
    case nowPlaying, playlists, speakers, search, library, queue, radio, discover
}

/// Navigation state for the shell: a back stack of scene ids. Top-level tab
/// switches reset the stack; drill-downs push; back pops (never past root).
final class Router {
    private(set) var stack: [SceneID]

    init(root: SceneID) { stack = [root] }

    /// Called synchronously, on the caller's thread, with the scene about to be
    /// left, BEFORE the stack changes: a DJ play revoked here can never claim
    /// admission after the visible active scene has moved (Codex ef18ba04). Not called when the switch
    /// lands on the scene already active, or a pop at the root changes nothing.
    var onDeparture: ((SceneID) -> Void)?

    var active: SceneID { stack.last! }

    func switchTo(_ id: SceneID) {
        let left = active
        if left != id { onDeparture?(left) }
        stack = [id]
    }

    func push(_ id: SceneID) {
        let left = active
        if left != id { onDeparture?(left) }
        stack.append(id)
    }

    /// Push `id`, unwinding the top entry instead of stacking when `id` is already
    /// directly underneath (scoped to Library playback returning to Now, so repeated
    /// `Now -> Library -> play -> Now` cycles stay bounded while a `Now -> Library`
    /// quick jump always retains `Now` as its immediate Back destination).
    func pushUnwindingIfUnderneath(_ id: SceneID) {
        let left = active
        if left != id, stack.count >= 2, stack[stack.count - 2] == id {
            onDeparture?(left)
            stack.removeLast()
            return
        }
        push(id)
    }

    func pop() {
        guard stack.count > 1 else { return }
        let left = active
        if left != stack[stack.count - 2] { onDeparture?(left) }
        stack.removeLast()
    }
}

/// Wires a router's departures to the scenes' `resignedActive()`, so a scene
/// hears it left at the moment of the key that left, not on the next loop pass.
func connectDepartures(of router: Router, to scene: @escaping (SceneID) -> Scene?) {
    router.onDeparture = { scene($0)?.resignedActive() }
}
