// tools/music/Sources/TUI/Shell/PlaybackContext.swift
import Foundation

/// The current playback context: the name of what's playing (playlist or album)
/// and a window of its tracks around the current one, with the current marked.
struct ContextQueue {
    let name: String
    let currentIndex: Int
    let total: Int
    let tracks: [TrackListEntry]   // index = real position in the current playlist
    let playlistID: String?        // uppercase persistent ID of current playlist, when readable
    /// Normalized identity of Music's main library for this read. Nil means the
    /// identity read was unavailable, so the legacy name fallback is still needed.
    let mainLibraryPlaylistID: String?

    init(name: String, currentIndex: Int, total: Int, tracks: [TrackListEntry], playlistID: String? = nil,
         mainLibraryPlaylistID: String? = nil) {
        self.name = name
        self.currentIndex = currentIndex
        self.total = total
        self.tracks = tracks
        self.playlistID = playlistID
        self.mainLibraryPlaylistID = normalizedMainLibraryPersistentID(mainLibraryPlaylistID)
    }

    var isMainLibrary: Bool {
        isMainLibraryContext(playlistID: playlistID, mainLibraryPlaylistID: mainLibraryPlaylistID)
    }

    var isLibrary: Bool {
        isLibraryContext(name: name, playlistID: playlistID,
                         mainLibraryPlaylistID: mainLibraryPlaylistID)
    }
}

/// Pure parse of the pollContextQueue result.
/// Format: line 1 = context name, line 2 = current index, line 3 = total,
/// line 4 = window start (optionally followed by `asFieldSep` + playlist persistent ID),
/// then "index|title|artist" rows. `mainLibraryPlaylistID` is supplied by the
/// caller so recognition uses identity rather than Music's localized name.
func parseContextQueue(_ raw: String, mainLibraryPlaylistID: String? = nil) -> ContextQueue {
    let lines = raw.components(separatedBy: "\n")
    guard lines.count >= 4 else { return ContextQueue(name: "", currentIndex: -1, total: 0, tracks: []) }
    let name = lines[0].trimmingCharacters(in: .whitespaces)
    // Mark the current track by its real playlist index (line 2), not by
    // title/artist — a library with duplicate adjacent tracks would otherwise
    // mark more than one row as current.
    let currentIndex = Int(lines[1].trimmingCharacters(in: .whitespaces)) ?? -1
    let total = Int(lines[2].trimmingCharacters(in: .whitespaces)) ?? 0
    let line4Fields = lines[3].split(separator: asFieldSep, maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
    let parsedPlaylistID: String?
    if line4Fields.count >= 2 {
        let rawID = line4Fields[1].trimmingCharacters(in: .whitespacesAndNewlines)
        parsedPlaylistID = (!rawID.isEmpty && rawID.lowercased() != "missing value") ? rawID.uppercased() : nil
    } else {
        parsedPlaylistID = nil
    }
    var tracks: [TrackListEntry] = []
    for line in lines.dropFirst(4) where !line.isEmpty {
        let f = line.split(separator: asFieldSep, maxSplits: 3).map(String.init)
        guard f.count >= 3, let idx = Int(f[0]) else { continue }
        tracks.append(TrackListEntry(
            index: idx, name: f[1], artist: f[2],
            isCurrent: idx == currentIndex,
            album: f.count >= 4 ? f[3] : nil
        ))
    }
    return ContextQueue(
        name: name, currentIndex: currentIndex, total: total, tracks: tracks,
        playlistID: parsedPlaylistID,
        mainLibraryPlaylistID: mainLibraryPlaylistID)
}

/// Fetch the current playlist's name + a window of tracks around the current
/// index (current-2 .. current+40, clamped). Returns an empty ContextQueue when
/// there is no usable playlist context (caller falls back to album tracks).
func pollContextQueue(np: NowPlayingState, backend: AppleScriptBackend = AppleScriptBackend(),
                      mainLibraryPlaylistID: String? = nil) -> ContextQueue {
    guard let raw = try? backend.runMusicBlocking("""
            try
                set cp to current playlist
                set cpName to name of cp
                set cpID to ""
                try
                    set cpID to (persistent ID of cp) as text
                end try
                set ct to current track
                set idx to index of ct
                set total to count of tracks of cp
                set startIdx to idx - 2
                if startIdx < 1 then set startIdx to 1
                set endIdx to idx + 40
                if endIdx > total then set endIdx to total
                set fs to (ASCII character 31)
                set output to cpName & linefeed & idx & linefeed & total & linefeed & startIdx & fs & cpID
                if endIdx >= startIdx then
                    set ns to name of tracks startIdx thru endIdx of cp
                    set ars to artist of tracks startIdx thru endIdx of cp
                    set als to album of tracks startIdx thru endIdx of cp
                    repeat with i from 1 to (count of ns)
                        set output to output & linefeed & (startIdx + i - 1) & fs & (item i of ns) & fs & (item i of ars) & fs & (item i of als)
                    end repeat
                end if
                return output
            end try
            return ""
        """) else { return ContextQueue(name: "", currentIndex: -1, total: 0, tracks: []) }
    return parseContextQueue(raw, mainLibraryPlaylistID: mainLibraryPlaylistID)
}

/// Extract the current track's album art and render it to ANSI lines at the
/// given size (chafa true-color if available, CoreGraphics block fallback).
/// Empty lines + nil path when no artwork is available. `path` is the
/// caller-chosen (per-album, per PlaybackPoller) temp file `extractArtwork`
/// writes to — handed back alongside the lines (one AppleScript round-trip,
/// not two) so the Now tab can also transmit the raw bytes via the kitty
/// graphics protocol.
func currentTrackArtLines(width: Int, height: Int, path: String) -> (lines: [String], path: String?) {
    guard let written = extractArtwork(to: path) else { return ([], nil) }
    return (artworkToAscii(path: written, width: width, height: height), written)
}

/// Strip internal temp-playlist prefixes so the UI shows the real source name.
///
/// `__queue__ ` names carry nothing after the prefix but the queue's own
/// display name, so stripping the prefix is the whole job
/// ("__queue__ House" -> "House").
///
/// `__discover__ ` and `__album__ ` names additionally carry a uuid before the
/// title, since there is no ledger to map the uuid back to a title:
/// "__discover__ <uuid> — <title>" or "__album__ <uuid> — <title>". After the
/// prefix, everything up to and including the FIRST occurrence of
/// `discoverPlaylistNameSeparator` is the uuid and is dropped — only the first,
/// so a title that happens to contain the same separator survives intact rather
/// than being truncated at its own separator.
///
/// A malformed or hand-edited name with no separator degrades to the
/// prefix-stripped remainder rather than an empty string — some signal beats none.
func cleanContextName(_ name: String) -> String {
    for prefix in uuidCarryingPlaylistPrefixes where name.hasPrefix(prefix) {
        let rest = String(name.dropFirst(prefix.count))
        if let range = rest.range(of: discoverPlaylistNameSeparator) {
            return String(rest[range.upperBound...])
        }
        return rest
    }
    // PRECEDENCE, load-bearing: this must precede the generic strip loop.
    // `manualTempPlaylistPrefix` is in `tempPlaylistPrefixes` so the rail
    // hides it, which means the loop below would otherwise match a `__temp__`
    // name and return the bare timestamp. Pinned by
    // `testTempLabelBranchPrecedesGenericPrefixStrip`, which fails if the two
    // are swapped rather than merely checking the output.
    if name.hasPrefix(manualTempPlaylistPrefix) { return temporaryPlaylistLabel }
    for p in tempPlaylistPrefixes where name.hasPrefix(p) {
        return String(name.dropFirst(p.count))
    }
    return name
}

/// Normalize an optional AppleScript persistent ID for identity comparisons.
func normalizedMainLibraryPersistentID(_ raw: String?) -> String? {
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
          !trimmed.isEmpty, trimmed.lowercased() != "missing value" else { return nil }
    return trimmed.uppercased()
}

/// Identity wins over the display name, which is localized by Music.app.
func isMainLibraryContext(playlistID: String?, mainLibraryPlaylistID: String?) -> Bool {
    guard let current = normalizedMainLibraryPersistentID(playlistID),
          let main = normalizedMainLibraryPersistentID(mainLibraryPlaylistID) else { return false }
    return current == main
}

/// Classify a native context without confusing a user playlist named "Library"
/// with Music's main library. Identity wins whenever the main-library ID is
/// readable. If that ID read failed, retain the legacy name fallback even when
/// the current playlist ID is readable: a transient identity failure must not
/// make the main library look like a real playlist and trigger bulk playlist
/// operations. Localized names still require the identity match.
func isLibraryContext(name: String, playlistID: String?, mainLibraryPlaylistID: String?) -> Bool {
    let mainID = normalizedMainLibraryPersistentID(mainLibraryPlaylistID)
    return isMainLibraryContext(playlistID: playlistID, mainLibraryPlaylistID: mainID)
        || (mainID == nil && isLibraryContextName(name))
}

/// Read the main library's identity once; the caller caches successful reads.
func mainLibraryPlaylistIDScript() -> String {
    """
    try
        return (persistent ID of \(mainLibraryAppleScriptReference)) as text
    end try
    return ""
    """
}

/// True when a context name is the on-device library (where autoplay lands).
func isLibraryContextName(_ name: String) -> Bool {
    let n = name.trimmingCharacters(in: .whitespaces)
    return n == "Music" || n == "Library" || n == mainLibraryQueueSource
}

/// Whether to drop the latched "Genius Shuffle active" state. Music exposes no
/// genius flag and reports `current playlist` as the library during Genius, so
/// the latch (set when we trigger Genius) clears once a real playlist or an
/// app-owned queue takes over. The grace window keeps it set through the
/// post-trigger snapshot lag, when the previous (real) context is still showing.
func geniusShouldClear(elapsedSinceTrigger: TimeInterval, hasAppQueue: Bool, contextName: String,
                       contextIsLibrary: Bool? = nil) -> Bool {
    if hasAppQueue { return true }
    let isLibrary = contextIsLibrary ?? isLibraryContextName(contextName)
    return elapsedSinceTrigger > 3 && !contextName.isEmpty && !isLibrary
}

/// Pure queue-end guard. Fires only when a real playlist's last track ended
/// naturally and playback flipped to library autoplay — not on manual library
/// browsing or mid-playlist changes.
func detectQueueEnd(prevWasRealPlaylist: Bool, prevAtLastTrack: Bool,
                    prevNaturalEnd: Bool, nowIsLibraryAutoplay: Bool) -> Bool {
    prevWasRealPlaylist && prevAtLastTrack && prevNaturalEnd && nowIsLibraryAutoplay
}

/// Where the playing track sits in a list of rows, or nil when it is not there.
///
/// Matching is `trackKey`'s, the same normalisation Now's Up Next uses, so a
/// list and the Now tab agree about what "this row is playing" means. Pure.
func indexOfPlayingRow(_ rows: [(title: String, artist: String)],
                       track: String, artist: String) -> Int? {
    guard !track.isEmpty else { return nil }
    let wanted = trackKey(title: track, artist: artist)
    return rows.firstIndex { trackKey(title: $0.title, artist: $0.artist) == wanted }
}

/// Where a playlist named like the current playback context sits in a rail of
/// playlist names, or nil. The context name is cleaned first, because Now shows
/// a container's label rather than its raw name.
///
/// **Ambiguity refuses.** Playlist names are not unique and the context carries
/// a NAME, not an identity, so two playlists called "Chill" cannot be told
/// apart here (Codex, 2026-09-22). Focusing the first of them would put the
/// cursor on a row the person did not play, and their next Enter would act on
/// it. A cursor left where it was is a smaller wrong than a cursor moved to the
/// wrong row. Pure.
func indexOfPlayingPlaylist(_ names: [String], contextName: String) -> Int? {
    let wanted = cleanContextName(contextName).lowercased()
    guard !wanted.isEmpty else { return nil }
    let matches = names.indices.filter { names[$0].lowercased() == wanted }
    return matches.count == 1 ? matches[0] : nil
}
