import Foundation
@testable import music

// Fakes shared by the discover-from-here steps (score step C0). Later steps
// name their own test types with a step-unique prefix or keep them `private`:
// a duplicate type name across files breaks the whole test target.

/// An in-memory `DiscoverRecoveryJournal`. Every call is recorded in order in
/// `events` as `"entries"` or `"update:<txn>"`; a write that
/// `failWrites` rejects is recorded too (with a `"!"` suffix) and throws
/// `.writeFailed` without changing anything. `failWrites` is asked with
/// `"update:<txn>:<resulting state>"`.
final class InMemoryDiscoverCopyJournalStore: DiscoverRecoveryJournal {
    private(set) var stored: [DiscoverCopyEntry]
    private(set) var events: [String] = []
    var failWrites: (String) -> Bool = { _ in false }

    init(entries: [DiscoverCopyEntry] = []) { self.stored = entries }

    func entries() throws -> [DiscoverCopyEntry] {
        events.append("entries")
        return stored
    }

    @discardableResult
    func update(txn: String, _ change: (inout DiscoverCopyEntry) -> Void) throws -> DiscoverCopyEntry {
        guard let index = stored.firstIndex(where: { $0.txn == txn }) else {
            events.append("update:\(txn)!")
            throw DiscoverCopyJournalError.notFound
        }
        var next = stored[index]
        change(&next)
        if failWrites("update:\(txn):\(next.state.rawValue)") {
            events.append("update:\(txn)!")
            throw DiscoverCopyJournalError.writeFailed("injected")
        }
        events.append("update:\(txn)")
        stored[index] = next
        return next
    }
}

/// The restore script's contract (amendment 3a rows 2-9) as ONE Swift call
/// over a scripted Music.app: `modes` is what the first read sees (nil =
/// unreadable), `player` the look (nil = every player read fails), and `apply`
/// performs the recorded sets on the model and returns what a read-back reads
/// (nil = unreadable). There is no hook between the look and the sets. It
/// models the generated script line for line (`DiscoverModeRestoreScriptTests`
/// walks the text and checks it answers the same), not Music.app.
func dfhModeRestoreContract(_ request: DiscoverModeRestoreRequest,
                            modes: (shuffle: Bool, songRepeat: RepeatMode)?,
                            player: DiscoverCopyPlayerRead?,
                            apply: (_ shuffle: Bool?, _ songRepeat: RepeatMode?)
                                -> (shuffle: Bool, songRepeat: RepeatMode)?) -> DiscoverModeRestoreAnswer {
    guard let modes else { return .modesUnreadable }
    // A failed state read leaves the fallback, which is not `stopped`.
    let state = player.flatMap { $0.state.isEmpty ? nil : $0.state } ?? unreadablePlayerStateFallback
    let notStopped = state != "stopped"
    let comparable: [String]?
    if case .known(let hexes) = request.ours, hexes.allSatisfy(discoverCopyHexIsWellFormed) {
        comparable = hexes
    } else {
        comparable = nil
    }
    if let hexes = comparable {
        var current = player?.playlistID ?? ""
        if current == "missing value" { current = "" }
        if notStopped && current.isEmpty { return .held(current: nil) }
        if notStopped && hexes.contains(current) { return .held(current: current) }
    } else if notStopped {
        return .held(current: nil)
    }
    if request.unlessHeChanged && (modes.shuffle || modes.songRepeat != .off) { return .changed }
    if request.shuffle != nil || request.songRepeat != nil,
       request.shuffle.map({ $0 == modes.shuffle }) ?? true,
       request.songRepeat.map({ $0 == modes.songRepeat }) ?? true {
        return .back
    }
    let after = apply(request.shuffle, request.songRepeat)
    return .set(shuffle: after?.shuffle, songRepeat: after?.songRepeat)
}
