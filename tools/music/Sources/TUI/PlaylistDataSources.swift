import CryptoKit
import Foundation

/// Outcome of local Music.app embedded-artwork extraction for a single playlist.
/// Distinguishes confirmed absence from transient AppleScript/timeout errors so
/// transient failures can retry with bounded backoff while confirmed absence is
/// cached for the rail epoch.
enum PlaylistCoverResult: Equatable {
    case found(id: String, url: String)
    case missing
    case transientFailure
}

/// Private per-session temporary directory (`0o700`) for extracted local playlist
/// covers. Owned by the session (never shared across concurrent processes, never
/// predictable `/tmp` paths) and swept on deinit.
final class PlaylistArtworkSessionDir {
    let path: String

    init?() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("music-pl-art-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            self.path = dir.path
        } catch {
            return nil
        }
    }

    func freshFilePath() -> String {
        URL(fileURLWithPath: path).appendingPathComponent("\(UUID().uuidString).dat").path
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }
}

/// The three AppleScript-backed closures the playlist browser/scene needs,
/// plus shared caches captured inside them. Built once per browse session.
struct PlaylistDataSources {
    let onMeta: ([Int]) -> [Int: (Int, Int, Bool, String)]
    let onPreview: (Int) -> [String]?
    let onTracks: (Int) -> PlaylistPreview?
    /// One-shot REST map of lowercased-trimmed playlist name → (REST id, artwork
    /// URL), for real hero covers. nil when the user isn't signed in / no dev
    /// token — the scene keeps gradients, exactly today's token-less behavior.
    /// Name matching is heuristic (same class as albumArtistSet); built-in smart
    /// playlists aren't API-visible and simply never match.
    let onArtworkMap: (() -> [String: (id: String, url: String)])?
    /// Local Music.app embedded-artwork fallback for a single playlist name
    /// (first track with artwork, extracted off-main to a private session temp file).
    /// Nil in Bridge mode and tests that do not exercise local extraction.
    var onPlaylistCover: ((String) -> PlaylistCoverResult)? = nil

    /// C2: what a Bridge-mode `PlaylistsScene` is built with — there are no
    /// Music.app names to drive these closures, and Bridge mode never calls
    /// any of them (rule 13: no AppleScript on a Bridge path).
    static let empty = PlaylistDataSources(onMeta: { _ in [:] }, onPreview: { _ in nil },
                                           onTracks: { _ in nil }, onArtworkMap: nil)
}

/// One playlist's rail metadata, persisted between launches so the browser paints
/// instantly instead of waiting on per-playlist AppleScript (`count of tracks`,
/// `duration` — slow for large playlists). Keyed by playlist name.
struct CachedPlaylistMeta: Codable {
    let count: Int
    let durationSec: Int
    let isSmart: Bool
    let specialKind: String
}

/// On-disk cache of playlist rail metadata, at `path` (`defaultPath` is
/// `~/.config/music/playlist-meta.json`, same dir as ResultCache). Best-effort:
/// any read/write failure is silent and the browser falls back to a live
/// (background) fetch.
///
/// An injectable VALUE (C0), not the static enum this was before: a test
/// builds one over a temporary path so `PlaylistsScene` never touches the
/// real file, the same way `ResultCache` is injected for `LibraryScene`.
struct PlaylistMetaCache {
    let path: String

    /// The real one: ~/.config/music/playlist-meta.json, exactly as today.
    init(path: String = PlaylistMetaCache.defaultPath) {
        self.path = path
    }

    static var defaultPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.config/music/playlist-meta.json"
    }

    func load() -> [String: CachedPlaylistMeta] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let dict = try? JSONDecoder().decode([String: CachedPlaylistMeta].self, from: data)
        else { return [:] }
        return dict
    }

    func save(_ dict: [String: CachedPlaylistMeta]) {
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(dict) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
    }
}

/// Parse one `onMeta` result line: "idx|count|durationSeconds|smart|specialKind".
func parsePlaylistMetaLine(_ line: Substring) -> (index: Int, count: Int, durationSec: Int, isSmart: Bool, specialKind: String)? {
    let f = line.split(separator: "|", maxSplits: 4).map(String.init)
    guard f.count == 5, let idx = Int(f[0]) else { return nil }
    let count = Int(f[1]) ?? 0
    let dur = Int(Double(f[2]) ?? 0)
    let smart = f[3].trimmingCharacters(in: .whitespaces) == "true"
    return (idx, count, dur, smart, f[4].trimmingCharacters(in: .whitespaces))
}

func parsePlaylistMetaLine(_ line: String) -> (index: Int, count: Int, durationSec: Int, isSmart: Bool, specialKind: String)? {
    parsePlaylistMetaLine(Substring(line))
}

/// Parse the `onTracks` result: "totalCount|line\nline\n...".
func parsePlaylistTracksResult(_ result: String) -> (count: Int, lines: [String]) {
    let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
    let parts = trimmed.split(separator: "|", maxSplits: 1)
    let count = Int(parts.first ?? "0") ?? 0
    let lines = parts.count > 1
        ? String(parts[1]).components(separatedBy: "\n").filter { !$0.isEmpty }
        : []
    return (count, lines)
}

/// Fetch the user's playlist names (one instant AppleScript call).
/// Delete leftover "__queue__ …" temp playlists from prior sessions, sparing the one
/// currently playing — deleting the playing playlist reverts Music to the library.
/// Safe to run off-main at startup. Called once, from the shell's launch path.
///
/// Legacy cleanup, deliberately left on the old SPARE RULE: nothing in Sources/
/// creates a `__queue__ ` playlist any more, so this collects containers from
/// versions that did. The paused-container leak fixed in `discoverSweepScript`
/// below is not worth porting here, because no path feeds this prefix.
///
/// §20.12: the ENUMERATION is another matter and is now fixed. This was still a
/// `delete pp` while iterating the collection it mutated, so a launch carrying
/// several legacy orphans collected roughly half of them per run. §20.11's
/// commit called the Discover sweep "the last carrier" of that defect; that was
/// wrong, and this is why — it was the last carrier among CURRENTLY GENERATED
/// containers. Spare rule unchanged, enumeration corrected.
/// The legacy `__queue__` sweep script, extracted so it can be EXECUTED in a
/// test rather than only read. It was inline, which is why the §20 defect
/// survived here after both other sweeps were corrected.
func legacyQueueSweepScript() -> String {
    """
        set keepName to ""
        try
            set keepName to name of current playlist
        end try
        set eligibleNames to {}
        repeat with pp in (every user playlist)
            try
                set nm to name of pp
                if (nm starts with "__queue__ ") and (nm is not keepName) and (eligibleNames does not contain nm) then
                    set end of eligibleNames to nm
                end if
            end try
        end repeat
        repeat with nm in eligibleNames
            try
                delete (every user playlist whose name is nm)
            end try
        end repeat
"""
}

func sweepQueuePlaylists(backend: AppleScriptBackend) {
    _ = try? backend.runMusicBlocking(legacyQueueSweepScript())
}

/// Player states in which the current playlist is NOT in use and may be swept.
///
/// Music's `player state` has five values (sdef, read 2026-08-31): stopped,
/// playing, paused, fast forwarding, rewinding. Naming the two idle ones rather
/// than the three active ones is what makes a scrub safe, and it puts any state
/// Apple adds later on the spare side by construction.
let sweepablePlayerStates = ["paused", "stopped"]

/// Substituted when `player state` cannot be read, so an unreadable state
/// spares rather than sweeps. Must not itself be a sweepable state; a test
/// pins that.
let unreadablePlayerStateFallback = "playing"

/// True when the current playlist must be spared from a temp-container sweep.
///
/// NOT the live path — the guard that runs is the AppleScript in
/// `discoverSweepScript()`. Both derive from `sweepablePlayerStates` and a test
/// pins that the generated script keys on the same literals, so the two cannot
/// drift. This mirrors `nowPlayingReadyState` (PlaybackCommands.swift), the
/// shape adopted after twin-drift produced two shipped bugs.
///
/// The asymmetry is deliberate: a spared container costs one leftover row that
/// the next sweep collects, while a wrongly swept one reverts live playback to
/// the library. So everything unrecognised spares.
func shouldSpareCurrentPlaylist(playerState: String?) -> Bool {
    guard let state = playerState else { return true }
    return !sweepablePlayerStates.contains(state)
}

/// The capture condition of `discoverSweepScript`, as a pure decision: a
/// name is captured for deletion when it carries the Discover prefix, is not
/// the kept (current, active) playlist, and is not protected by this session.
///
/// NOT the live path, and deliberately a twin of the CAPTURE CONDITION ONLY.
/// The preamble's state read and unreadable-context deferral are pinned by the
/// whole-script execution tests, which remain the authority for that
/// behaviour; mirroring them here would be a second copy of a guard, which is
/// the drift shape this repo has shipped two bugs from. A test asserts the
/// emitted script keys on the same prefix and the same escaped list.
func discoverCaptureDecision(name: String, keepName: String, protected: [String]) -> Bool {
    name.hasPrefix(discoverPlaylistPrefix) && name != keepName && !protected.contains(name)
}

/// The names this session is still bringing up, or could not confirm as its
/// own, baked into the sweep as a literal list (Discover lifecycle design
/// §3.5). An EMPTY list emits today's script byte for byte: no variable line,
/// no empty list, no extra clause. That exact form is the regression pin, so
/// a syntactically equivalent empty-list form would break it on purpose.
private func discoverProtectedNamesPreamble(_ names: [String]) -> String {
    guard !names.isEmpty else { return "" }
    let list = names.map { "\"\(escapeAppleScriptString($0))\"" }.joined(separator: ", ")
    return "set protectedNames to {\(list)}\n"
}

private func discoverProtectedNamesClause(_ names: [String]) -> String {
    names.isEmpty ? "" : " and (protectedNames does not contain nm)"
}

/// The Discover container sweep, as text. Pure, so it can be pinned by tests.
/// Run at TUI launch and exit by `DiscoverLifecycleCoordinator`, sparing the
/// current playlist only while playback is actually active — playing,
/// scrubbing, or in a state we could not read. A paused or stopped container
/// is collected, which is the whole point: `current playlist` outlives a
/// pause, so the old spare-the-current rule never released one.
///
/// Containers only, by design: this script never says `track` or `song` and
/// never can reach a library row — it enumerates `every user playlist` and
/// `delete`s whichever ones it named, nothing else. See DiscoverPlay.swift's
/// module doc for why a sweep that could reach a track is unsafe: Apple
/// exposes no authorship for a library row, so any such cleanup risks deleting
/// music the user added themselves. The songs a Discover play adds stay,
/// permanently — only the container it created is ever removed, and only by
/// the name this app gave it. A test pins that invariant.
///
/// `current playlist` outlives both a pause and a Music.app restart (measured
/// 2026-08-31), so reading it unconditionally — as this script used to — spared
/// a paused container permanently and leaked one row per paused Discover play.
/// The state guard is what scopes "in use" to actual playback.
///
/// Deleting the current playlist while PAUSED is safe, measured 2026-08-31 over
/// a hand-built container: player state stayed `paused`, the current track and
/// player position both survived byte-identical, play resumed that same track,
/// and the source library rows were untouched. What it does cost is context —
/// `current playlist` reverts to the library, so what follows the paused track
/// is library order rather than the rest of the container.
/// §20.12: an ACTIVE state with an unreadable context now defers.
///
/// The state read falls back to `playing`, which fails toward sparing — but the
/// identity needed to spare with was then read in a bare `try`. If
/// `name of current playlist` threw, `keepName` stayed empty and the sweep
/// captured and deleted EVERY Discover container, including the one playing.
/// Measured in the harness: `state: "playing"`, unreadable context, both
/// containers gone. The state was recognised; the identity was not, and the
/// documented asymmetry above says a wrongly swept container reverts live
/// playback to the library. The album cleanup already deferred here; this did
/// not. Paused is untouched: it is sweepable and never needs a readable
/// context, so only a NON-sweepable state with an unreadable one defers.
///
/// §20.11: snapshot, then delete — the same correction the album sweeps got.
///
/// This loop used to `delete pp` while enumerating `every user playlist`, the
/// live collection the deletion mutated, so one pass collected roughly HALF the
/// matching containers (measured 2026-09-02 on a real library: four stale
/// containers, one run, two removed). It converged over repeated runs, which is
/// exactly why it never presented as a symptom — the TUI sweeps at both launch
/// and exit, so a leftover was usually collected on a later pass.
///
/// It was deliberately held back from the album wave to keep that correction
/// narrow, and because the Discover lifecycle has its own **deliberately
/// different sparing rule**: `sweepablePlayerStates` means a PAUSED container
/// is collected here, where the album cleanup spares it. That rule is untouched
/// — only the enumeration is fixed. `keepName` is still set solely in a
/// non-sweepable state, so the paused-collect behaviour is preserved, and the
/// nine tests pinning the sparing truth table still hold.
///
/// Discover lifecycle design §3.5: `protectedNames` are this session's own
/// in-flight or unconfirmed containers, which the exit sweep must never
/// collect whatever state Music reports. They are excluded in the capture
/// condition, alongside `keepName`; an empty list emits the pre-existing
/// script unchanged, byte for byte.
func discoverSweepScript(protectedNames: [String] = []) -> String {
    let activeGuard = sweepablePlayerStates
        .map { "playerStateText is not \"\($0)\"" }
        .joined(separator: " and ")
    let protectedPreamble = discoverProtectedNamesPreamble(protectedNames)
    let protectedClause = discoverProtectedNamesClause(protectedNames)
    return """
        \(protectedPreamble)set keepName to ""
        set contextReadable to true
        set playerStateText to "\(unreadablePlayerStateFallback)"
        try
            set playerStateText to player state as text
        end try
        if \(activeGuard) then
            set contextReadable to false
            try
                set keepName to name of current playlist
                set contextReadable to true
            end try
        end if
        if not contextReadable then return
        set eligibleNames to {}
        repeat with pp in (every user playlist)
            try
                set nm to name of pp
                if (nm starts with "\(discoverPlaylistPrefix)") and (nm is not keepName)\(protectedClause) and (eligibleNames does not contain nm) then
                    set end of eligibleNames to nm
                end if
            end try
        end repeat
        repeat with nm in eligibleNames
            try
                delete (every user playlist whose name is nm)
            end try
        end repeat
        """
}

/// The `__temp__` prefix. Within this module it is the single owner of that
/// string: EMITTED by the two creation sites (`DiscoveryCommands.swift`,
/// `PlaylistCommands.swift`), MATCHED by the display sites below, and, since
/// 2026-09-06, MATCHED by the user-invoked cleanup sweep
/// (`playlistCleanupScript()` in `PlaylistCommands.swift`), which is a delete
/// path. The automatic stale sweep matches `albumPlaylistPrefix` alone and
/// never this. Outside the module, the hand-run live gate
/// `scripts/verify-album-sweep.sh` reads this constant and `albumPlaylistPrefix`
/// from source for its preflight filter, so it follows a value change here
/// rather than carrying its own copy.
///
/// "Manual" names the lifecycle: these containers are created only on the
/// user's own commands (`music playlist temp`, the shuffled `discover`
/// selection) and collected only by `music playlist cleanup`, never by an
/// automatic sweep. The `__discover__ ` and `__album__ ` kinds are the
/// automatically swept ones. (Renamed from `tempPlaylistCreationPrefix` on
/// 2026-09-06, when the cleanup sweep started reading it: a name that said
/// "creation" invited a maintainer hunting for delete ownership to dismiss it.)
///
/// **What a value change still costs:** containers that earlier versions
/// created under the old literal stop matching and are never collected, unless
/// the old literal is kept in the cleanup prefix list as legacy cleanup, the
/// way `__queue__ ` is kept in `tempPlaylistPrefixes`. Treat a value change as
/// a delete-path change, not a rename.
let manualTempPlaylistPrefix = "__temp__"

/// A `__temp__` container's name: the prefix, the second it was made, and a
/// short unique tail.
///
/// **The second alone collided.** Both creators named by
/// `Int(Date().timeIntervalSince1970)`, so two invocations inside one second
/// produced the same name (`music temp` twice, or a `similar`/`suggest` shuffle
/// beside one). §20's deduplicated snapshot and exact-name deletion had already
/// closed the dangerous half — a collision could no longer leave an
/// uncollectable orphan — but two different sets still shared one identity, so
/// cleanup of either took both.
///
/// The timestamp stays FIRST and readable: it is what a person scanning their
/// sidebar reads, and nothing parses it. Cleanup matches on the prefix, so the
/// tail costs it nothing. Pure.
func manualTempPlaylistName(now: Date = Date(), uuid: String = UUID().uuidString) -> String {
    manualTempPlaylistPrefix + "\(Int(now.timeIntervalSince1970))-" + uuid.prefix(8).lowercased()
}

/// Now Playing's stable label for a `__temp__` container. Anthony, 2026-09-03:
/// do not expose `__temp__<timestamp>` and do not reduce it to a meaningless
/// timestamp. The raw name is kept everywhere identity and cleanup need it.
let temporaryPlaylistLabel = "Temporary playlist"

/// Temp playlists this app creates and later sweeps. Hidden from the Playlists
/// rail and stripped from Now Playing, so the user never sees the plumbing.
/// A list rather than a constant: a third temp kind should be a one-line change,
/// not a third copy of the same two call sites.
let tempPlaylistPrefixes = ["__queue__ ", discoverPlaylistPrefix, albumPlaylistPrefix,
                            manualTempPlaylistPrefix]

func isTempPlaylistName(_ name: String) -> Bool {
    tempPlaylistPrefixes.contains { name.hasPrefix($0) }
}

/// Parse the rail-names script output: one `U<US>persistentID<US>name` (user
/// playlist) or `S<US>persistentID<US>name` (subscription playlist) line per
/// playlist. Pure, tested. Filters obsolete temp playlists (queue, Discover,
/// ...) so they don't clutter the rail.
///
/// `persistentIDs` runs parallel to `names`, one per kept row, upper-cased: the
/// identity `m` records for that row (`MarkedItem.playlist`). It fails closed:
/// an ID that is not sixteen hex digits is nil, never guessed, and the row
/// stays on the rail for every other consumer but cannot be marked. A line in
/// the old two-field `U<US>name` shape keeps its name with no ID.
func parseRailPlaylistNames(_ raw: String)
    -> (names: [String], subscription: Set<String>, persistentIDs: [String?]) {
    var names: [String] = []
    var subscription: Set<String> = []
    var ids: [String?] = []
    for line in raw.components(separatedBy: "\n") {
        let parts = line.split(separator: asFieldSep, maxSplits: 2, omittingEmptySubsequences: false)
            .map(String.init)
        guard parts.count >= 2 else { continue }
        let name = parts[parts.count - 1].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !isTempPlaylistName(name) else { continue }
        var id: String? = nil
        if parts.count == 3 {
            let field = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if isPersistentIDText(field) { id = field.uppercased() }
        }
        names.append(name)
        ids.append(id)
        if parts[0].trimmingCharacters(in: .whitespaces) == "S" { subscription.insert(name) }
    }
    return (names, subscription, ids)
}

/// Outcome of one read of the rail's playlist names on the MusicTUI
/// (AppleScript) path. A failed read is its own case, never an empty list:
/// `[]` means one thing, a successful read of a library with no playlists
/// (the same rule `LibraryReadResult` holds for the Library tab).
/// `persistentIDs` runs parallel to `names` (`parseRailPlaylistNames`); a row
/// past its end, or nil, has no ID and cannot be marked.
enum MusicAppPlaylistNamesRead: Equatable {
    case success(names: [String], subscription: Set<String>, persistentIDs: [String?] = [])
    case failure
}

/// The Playlists rail's read on the MusicTUI data path. Apple-curated
/// playlists added to the library are class `subscription playlist`, NOT
/// `user playlist` — `every user playlist` silently omits them (they only
/// ever appeared in the rail via manual duplicates) — so both classes are
/// read; downstream code resolves `playlist "name"` generically, which covers
/// both.
///
/// Bulk, per class: one count, one get of every persistent ID, one of every
/// name, then the IDs once more, never a per-row Apple Event (the loop indexes
/// lists already in memory). The count guards an empty class, so no property
/// get is ever sent to zero elements. Both columns are coerced to lists,
/// because one playlist can answer a bare value.
///
/// The rail needs only names; the IDs are an addition for `m`. So the first ID
/// get sits in a `try`: if it fails, or its count is not the class's, that
/// class's rows come back as the two-field `U<US>name` / `S<US>name` shape,
/// which the parser reads as nil IDs (browsable, not markable). The name get
/// is NOT in a `try`, and a names count that is not the class's is an error:
/// the script fails only when the NAMES cannot be read. The pairing is checked,
/// not assumed: after the name get the IDs are read again and compared as
/// lists `considering case`; a re-read that differs (a rename that reorders,
/// a delete plus a create, any same-count change that persists across the
/// gets) or fails drops that class's IDs for this refresh, never the rail.
/// It detects a change that persists across the reads, not one undone between
/// them (A->B->A); `m` still plays by ID, so
/// such a miss can only show a wrong name. It only reads.
let railPlaylistNamesScript = """
    set fs to (ASCII character 31)
    set output to ""
    set uTotal to count of user playlists
    if uTotal > 0 then
        set uIDs to {}
        try
            set uIDs to persistent ID of every user playlist
            set uIDs to uIDs as list
        on error
            set uIDs to {}
        end try
        set uNames to name of every user playlist
        set uNames to uNames as list
        if (count of uNames) is not uTotal then error "rail names: the playlists changed during the read" number 1004
        set uPaired to ((count of uIDs) is uTotal)
        if uPaired then
            try
                set uIDsAgain to persistent ID of every user playlist
                set uIDsAgain to uIDsAgain as list
                considering case
                    set uPaired to (uIDsAgain is uIDs)
                end considering
            on error
                set uPaired to false
            end try
        end if
        repeat with i from 1 to uTotal
            if output is not "" then set output to output & linefeed
            if uPaired then
                set output to output & "U" & fs & (item i of uIDs) & fs & (item i of uNames)
            else
                set output to output & "U" & fs & (item i of uNames)
            end if
        end repeat
    end if
    set sTotal to count of subscription playlists
    if sTotal > 0 then
        set sIDs to {}
        try
            set sIDs to persistent ID of every subscription playlist
            set sIDs to sIDs as list
        on error
            set sIDs to {}
        end try
        set sNames to name of every subscription playlist
        set sNames to sNames as list
        if (count of sNames) is not sTotal then error "rail names: the playlists changed during the read" number 1004
        set sPaired to ((count of sIDs) is sTotal)
        if sPaired then
            try
                set sIDsAgain to persistent ID of every subscription playlist
                set sIDsAgain to sIDsAgain as list
                considering case
                    set sPaired to (sIDsAgain is sIDs)
                end considering
            on error
                set sPaired to false
            end try
        end if
        repeat with i from 1 to sTotal
            if output is not "" then set output to output & linefeed
            if sPaired then
                set output to output & "S" & fs & (item i of sIDs) & fs & (item i of sNames)
            else
                set output to output & "S" & fs & (item i of sNames)
            end if
        end repeat
    end if
    return output
    """

func fetchUserPlaylistNames(backend: AppleScriptBackend) -> MusicAppPlaylistNamesRead {
    guard let result = try? backend.runMusicBlocking(railPlaylistNamesScript) else { return .failure }
    let parsed = parseRailPlaylistNames(result)
    return .success(names: parsed.names, subscription: parsed.subscription, persistentIDs: parsed.persistentIDs)
}

/// Build the three data-source closures over a fixed `names` list. Each closure
/// owns its own cache. Bulk `tracks 1 thru n` fetches (never per-element) per the
/// performance lesson in docs/playbook.md.
func makePlaylistDataSources(backend: AppleScriptBackend, names: [String], artworkAPI: RESTAPIBackend? = nil) -> PlaylistDataSources {
    var trackCache: [Int: PlaylistPreview] = [:]
    var previewCacheLight: [Int: [String]] = [:]

    let onTracks: (Int) -> PlaylistPreview? = { idx in
        if let cached = trackCache[idx] { return cached }
        guard idx >= 0, idx < names.count else { return nil }
        let plName = names[idx]
        let escapedPlName = escapeAppleScriptString(plName)
        guard let trackResult = try? backend.runMusicBlocking("""
                set n to count of tracks of playlist "\(escapedPlName)"
                set output to ""
                if n > 0 then
                    set ns to name of tracks 1 thru n of playlist "\(escapedPlName)"
                    set ars to artist of tracks 1 thru n of playlist "\(escapedPlName)"
                    repeat with i from 1 to n
                        if output is not "" then set output to output & linefeed
                        set output to output & (item i of ns) & " — " & (item i of ars)
                    end repeat
                end if
                return (n as text) & "|" & output
            """) else { return nil }
        let parsed = parsePlaylistTracksResult(trackResult)
        let preview = PlaylistPreview(name: plName, trackCount: parsed.count, tracks: parsed.lines)
        trackCache[idx] = preview
        return preview
    }

    let onMeta: ([Int]) -> [Int: (Int, Int, Bool, String)] = { indices in
        guard !indices.isEmpty else { return [:] }
        var clauses = ""
        for idx in indices where idx >= 0 && idx < names.count {
            let esc = escapeAppleScriptString(names[idx])
            // Each playlist is independent: a failure (resolution or any property)
            // must not abort the whole batch, and each property degrades to a default
            // rather than throwing. Otherwise one bad entry blanks 8 rows.
            clauses += """
            try
                set p to playlist "\(esc)"
                set c to 0
                try
                    set c to count of tracks of p
                end try
                set d to 0
                try
                    set d to duration of p
                end try
                set sm to false
                try
                    set sm to smart of p
                end try
                set sk to "none"
                try
                    set sk to (special kind of p as text)
                end try
                set output to output & "\(idx)|" & c & "|" & d & "|" & sm & "|" & sk & linefeed
            end try

            """
        }
        guard let result = try? backend.runMusicBlocking("""
                set output to ""
                \(clauses)
                return output
            """) else { return [:] }
        var out: [Int: (Int, Int, Bool, String)] = [:]
        for line in result.split(separator: "\n") {
            if let p = parsePlaylistMetaLine(line) {
                out[p.index] = (p.count, p.durationSec, p.isSmart, p.specialKind)
            }
        }
        return out
    }

    let onPreview: (Int) -> [String]? = { idx in
        if let c = previewCacheLight[idx] { return c }
        guard idx >= 0, idx < names.count else { return nil }
        let esc = escapeAppleScriptString(names[idx])
        guard let res = try? backend.runMusicBlocking("""
                set total to count of tracks of playlist "\(esc)"
                set n to total
                if n > 40 then set n to 40
                set output to ""
                if n > 0 then
                    set ns to name of tracks 1 thru n of playlist "\(esc)"
                    set ars to artist of tracks 1 thru n of playlist "\(esc)"
                    repeat with i from 1 to n
                        if output is not "" then set output to output & linefeed
                        set output to output & (item i of ns) & " \u{2014} " & (item i of ars)
                    end repeat
                end if
                return output
            """) else { return nil }
        let lines = res.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\n").map(String.init)
        previewCacheLight[idx] = lines
        return lines
    }

    return PlaylistDataSources(
        onMeta: onMeta, onPreview: onPreview, onTracks: onTracks,
        onArtworkMap: artworkAPI.map { api in
            {
                let playlists = (try? syncRun { try await api.libraryPlaylists() }) ?? []
                var map: [String: (id: String, url: String)] = [:]
                for p in playlists {
                    guard let u = p.artworkURL else { continue }
                    map[p.name.lowercased().trimmingCharacters(in: .whitespaces)] = (p.id, u)
                }
                return map
            }
        },
        onPlaylistCover: {
            let sessionDir = PlaylistArtworkSessionDir()
            return { playlistName in
                guard let sessionDir else { return .transientFailure }
                let path = sessionDir.freshFilePath()
                return extractPlaylistArtwork(backend: backend, playlistName: playlistName, to: path)
            }
        }()
    )
}

/// AppleScript that extracts the first available embedded artwork from the
/// first 5 tracks of a Music.app playlist into `path`, returning `"OK"` on
/// success, `"NONE"` on confirmed absence (empty playlist or checked tracks
/// with zero artworks and zero inspection/IO errors), or `"ERR"` if playlist
/// lookup, artwork inspection, or file I/O failed so callers can retry rather
/// than permanently negative-caching transient errors.
func playlistArtworkScript(playlistName: String, path: String) -> String {
    let escName = escapeAppleScriptString(playlistName)
    let escPath = escapeAppleScriptString(path)
    return """
    try
        set p to playlist "\(escName)"
        set n to count of tracks of p
    on error
        return "ERR"
    end try
    if n > 5 then set n to 5
    set hadErr to false
    repeat with i from 1 to n
        try
            set t to track i of p
            set artworks_ to artworks of t
            if (count of artworks_) > 0 then
                set artData to raw data of item 1 of artworks_
                set fileRef to open for access POSIX file "\(escPath)" with write permission
                try
                    set eof of fileRef to 0
                    write artData to fileRef
                    close access fileRef
                    return "OK"
                on error
                    set hadErr to true
                    try
                        close access fileRef
                    end try
                end try
            end if
        on error
            set hadErr to true
        end try
    end repeat
    if hadErr then return "ERR"
    return "NONE"
    """
}

/// Local embedded-artwork extraction for a Music.app playlist. Uses a short
/// decorative timeout (5 s) and derives the `ArtworkStore` cache key from the
/// extracted image bytes (SHA-256 prefix) so updated playlist artwork never
/// serves stale cached bytes.
func extractPlaylistArtwork(backend: AppleScriptBackend, playlistName: String, to path: String,
                            timeout: TimeInterval = 5.0) -> PlaylistCoverResult {
    guard !playlistName.isEmpty else { return .missing }
    let raw: String
    do {
        raw = try backend.runMusicBlocking(playlistArtworkScript(playlistName: playlistName, path: path),
                                           timeout: timeout)
    } catch {
        try? FileManager.default.removeItem(atPath: path)
        return .transientFailure
    }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed == "NONE" {
        try? FileManager.default.removeItem(atPath: path)
        return .missing
    }
    guard trimmed == "OK",
          let bytes = try? Data(contentsOf: URL(fileURLWithPath: path)),
          !bytes.isEmpty else {
        try? FileManager.default.removeItem(atPath: path)
        return .transientFailure
    }
    let digest = SHA256.hash(data: bytes).prefix(8).map { String(format: "%02x", $0) }.joined()
    let coverKey = libraryEmbeddedCoverKey(albumID: "pl-\(digest)")
    return .found(id: coverKey, url: URL(fileURLWithPath: path).absoluteString)
}
