// tools/music/Sources/Commands/DiscoverLeftoverCleanup.swift
//
// Old Discover playlists that no record explains (Option B, Phase 3; Anthony,
// 2026-12-23). Earlier versions played Discover through temporary playlists
// named `__discover__ <uuid> — <title>` and swept every playlist whose NAME
// began that way, at launch and exit. A name proves nothing about who made a
// playlist, so MusicTUI no longer deletes by it. What its journal proves is
// finished by `DiscoverLegacyRecovery`; whatever else carries the name is
// listed here, by `music playlist cleanup`, and deleted only on his yes.
//
// The yes covers exactly the playlists listed: the delete names each by its
// persistent ID and its name, never by the prefix. Without a person at a
// terminal nothing is asked and nothing is deleted.
import Foundation

/// One playlist whose name starts with `discoverPlaylistPrefix`.
struct DiscoverLeftover: Equatable {
    let persistentID: String      // 16 upper-case hex digits
    let songs: Int
    let isCurrent: Bool           // playing or paused in Music now
    let name: String
}

/// Reads the player as the album sweeps do: an unrecognised state, or an
/// in-use one whose playlist cannot be read, answers "deferred".
private let discoverLeftoverCurrentPreamble: String = {
    let inUse = albumInUsePlayerStates.map { "playerStateText is \"\($0)\"" }.joined(separator: " or ")
    return """
    set keepID to ""
    set playerStateText to "\(unreadablePlayerStateFallback)"
    try
        set playerStateText to player state as text
    end try
    if not (\(inUse) or playerStateText is "stopped") then return "deferred"
    if \(inUse) then
        try
            set keepID to persistent ID of current playlist
        on error
            return "deferred"
        end try
    end if
    """
}()

/// READ-ONLY. "ok", then one `id<US>songs<US>current<US>name` line per plain
/// playlist (never a folder, never a smart one). A row that cannot be read
/// fails the whole script: a partial list is never shown as the full one.
func discoverLeftoverListScript() -> String {
    """
    \(discoverLeftoverCurrentPreamble)
    set sep to character id 31
    set out to "ok"
    repeat with pp in (every user playlist whose name starts with "\(discoverPlaylistPrefix)")
        if (class of pp is user playlist) and (smart of pp is false) then
            set pid to persistent ID of pp
            set isCurrent to "0"
            if pid is keepID then set isCurrent to "1"
            set out to out & linefeed & pid & sep & (count of tracks of pp) & sep & isCurrent & sep & (name of pp)
        end if
    end repeat
    return out
    """
}

enum DiscoverLeftoverRead: Equatable {
    case found([DiscoverLeftover])
    case deferred
    case unreadable
}

/// Any row that is not exactly the shape above makes the whole read unreadable.
func parseDiscoverLeftovers(_ raw: String?) -> DiscoverLeftoverRead {
    guard var text = raw else { return .unreadable }
    while text.hasSuffix("\n") || text.hasSuffix("\r") { text.removeLast() }
    if text == "deferred" { return .deferred }
    var lines = text.components(separatedBy: "\n")
    guard lines.removeFirst() == "ok" else { return .unreadable }
    var found: [DiscoverLeftover] = []
    for line in lines {
        let f = line.split(separator: asFieldSep, maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
        guard f.count == 4, discoverCopyHexIsWellFormed(f[0]), let songs = strictCountField(Substring(f[1])),
              f[2] == "0" || f[2] == "1" else { return .unreadable }
        // AppleScript compares without case; the prefix is exact.
        guard f[3].hasPrefix(discoverPlaylistPrefix) else { continue }
        found.append(DiscoverLeftover(persistentID: f[0], songs: songs, isCurrent: f[2] == "1", name: f[3]))
    }
    return .found(found)
}

/// Deletes exactly `items`, each found by persistent ID AND name, sparing the
/// one that is playing or paused by now. Answers "deferred", "unknown" (a read
/// or a delete failed) or `<deleted>:<still there>`, both measured.
func discoverLeftoverDeleteScript(_ items: [DiscoverLeftover]) -> String {
    let blocks = items.filter { discoverCopyHexIsWellFormed($0.persistentID) }.map { item in
        let which = "(every user playlist whose persistent ID is \"\(item.persistentID)\" "
            + "and name is \"\(escapeAppleScriptString(item.name))\")"
        return """
        try
            if (count of \(which)) is 1 then
                if keepID is not "\(item.persistentID)" then delete \(which)
                if (count of \(which)) is 0 then
                    set goneCount to goneCount + 1
                else
                    set leftCount to leftCount + 1
                end if
            end if
        on error
            set hadError to true
        end try
        """
    }
    return """
    \(discoverLeftoverCurrentPreamble)
    set goneCount to 0
    set leftCount to 0
    set hadError to false
    \(blocks.joined(separator: "\n"))
    if hadError then return "unknown"
    return (goneCount as text) & ":" & (leftCount as text)
    """
}

/// The `__discover__` half of `music playlist cleanup`. Silent when there is
/// nothing of the kind. Playlists MusicTUI's own unfinished records name are
/// left to the recovery that can prove them.
struct DiscoverLeftoverCleanup {
    /// One script inside `tell application "Music"`; nil when it failed.
    var run: (String) -> String?
    var journalEntries: () throws -> [DiscoverCopyEntry]
    /// A person at the keyboard who can see the list.
    var interactive: Bool
    var ask: (_ prompt: String) -> String?
    var say: (String) -> Void

    func callAsFunction() {
        let all: [DiscoverLeftover]
        switch parseDiscoverLeftovers(run(discoverLeftoverListScript())) {
        case .found(let found): all = found
        case .deferred:
            return say("Didn't check for old Discover playlists: something is playing and couldn't be identified.")
        case .unreadable:
            return say("Couldn't check for old Discover playlists. Nothing was deleted.")
        }
        guard !all.isEmpty else { return }

        guard let entries = try? journalEntries() else {
            return say("Found \(playlists(all.count, "old Discover playlist")), but MusicTUI's records couldn't be read, "
                       + "so nothing was deleted.")
        }
        let open = entries.filter { $0.state != .closed }
        let tracked = all.filter { item in
            open.contains { $0.containerName == item.name || $0.hex?.uppercased() == item.persistentID }
        }
        let current = all.filter { $0.isCurrent && !tracked.contains($0) }
        let offered = all.filter { !tracked.contains($0) && !current.contains($0) }
        if !tracked.isEmpty {
            say("Left alone: \(playlists(tracked.count, "Discover playlist")) still in MusicTUI's records.")
        }
        if !current.isEmpty { say("Left alone: a Discover playlist that is playing or paused.") }
        guard !offered.isEmpty else { return }

        say("\(playlists(offered.count, "playlist")) named like the temporary ones older versions made for Discover:")
        for item in offered {
            say("  \(terminalSafeLine(item.name)) (\(item.songs) \(item.songs == 1 ? "song" : "songs"))")
        }
        guard interactive else {
            return say("Nothing was deleted. Run `music playlist cleanup` in a terminal to choose.")
        }
        let answer = ask("Delete \(offered.count == 1 ? "it" : "all \(offered.count)")? "
                         + "Songs in your library stay there. [y/N] ") ?? ""
        guard ["y", "yes"].contains(answer.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else {
            return say("Kept. Nothing was deleted.")
        }
        say(Self.result(run(discoverLeftoverDeleteScript(offered)), asked: offered.count))
    }

    static func result(_ raw: String?, asked: Int) -> String {
        let unknown = "Couldn't tell which were deleted. Run `music playlist cleanup` again to see what is left."
        let text = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if text == "deferred" {
            return "Something is playing and couldn't be identified, so nothing was deleted. Try again after it stops."
        }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let gone = strictCountField(parts[0]), let left = strictCountField(parts[1]),
              gone + left <= asked else { return unknown }
        var line = "Deleted \(playlists(gone, "playlist"))."
        if left > 0 { line += " \(left) still there." }
        let missing = asked - gone - left
        if missing > 0 { line += " \(missing) had already gone or changed name." }
        return line
    }
}

private func playlists(_ count: Int, _ noun: String) -> String { "\(count) \(noun)\(count == 1 ? "" : "s")" }
