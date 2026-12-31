// tools/music/Sources/TUI/Shell/NativePlaylistJump.swift
//
// Safe track jumping inside Music.app's native `current playlist`.
//
// Why this exists:
// On macOS 26 Music.app, `play track N of playlist "X"` collapses `current
// playlist` to `Music`/`Library` (docs/platform-notes.md). For Discover
// playlists (Apple's subscription copy watched by `DiscoverCopyWatcher`) and
// Discover/temp containers (`__discover__ <uuid> — <title>`, `__album__ ...`),
// collapsing `current playlist` causes `DiscoverCopyWatcher` to see `.foreign`
// and delete the temporary playlist/album right while the user is listening —
// and passing a cleaned display title or looking up a non-library track falls
// through to `playLibraryTrack` ("not found in the library").
//
// Stepping while paused (`pause` -> `next track` / `previous track` repeated,
// polling each landing against `current playlist` and `index of current track`
// -> `play` -> confirm playing) keeps `current playlist` intact throughout,
// adds zero tracks to the library, guards every mutating AppleScript against
// external takeovers immediately before sending its transport verb, enforces an
// overall monotonic deadline (clamping each blocking call to the remaining
// budget) + superseding-action cancellation, and keeps `DiscoverCopyWatcher`
// seeing `.inOurCopy` on every tick.
import Foundation

/// Live snapshot of Music.app's `current playlist` and target track before a
/// native Up Next jump.
struct NativePlaylistState: Equatable {
    let playerState: String        // lowercased, e.g. "playing", "paused", "stopped", ""
    let shuffleEnabled: Bool?      // nil when unreadable
    let playlistID: String         // uppercase persistent ID of current playlist, or ""
    let playlistName: String       // trimmed name of current playlist, or ""
    let currentIndex: Int?         // 1-based index of current track in current playlist
    let currentTrackID: String     // uppercase persistent ID of current track, or ""
    let totalTracks: Int           // count of tracks of current playlist (0 if unreadable)
    let targetTitle: String        // name of track `targetIndex` of current playlist
    let targetArtist: String       // artist of track `targetIndex` of current playlist
    let targetTrackID: String      // uppercase persistent ID of track `targetIndex`, or ""
}

/// Lightweight poll during a pause-settle, step-landing, or play-confirmation wait.
struct NativePlaylistStepPoll: Equatable {
    let playerState: String        // lowercased
    let playlistID: String         // uppercase, or ""
    let playlistName: String       // trimmed, or ""
    let currentIndex: Int?         // 1-based index in current playlist
    let currentTrackID: String     // uppercase, or ""
}

/// Result of one guarded mutating AppleScript command (`pause`, `next track`,
/// `previous track`, `play`, `restartAndPlay`).
enum NativePlaylistCommandOutcome: Equatable {
    case ok
    case foreign       // current playlist changed before command ran
    case shuffleOn     // shuffle was enabled or unreadable before sequential step
    case wrongState    // player state did not match precondition
    case wrongTrack    // current track index or persistent ID did not match precondition
    case failed        // transport/seek errored or output was unreadable
}

/// Classification of one landing poll tick while paused.
enum NativePlaylistLanding: Equatable {
    case landed
    case notYet
    case foreign
    case wrongState
    case wrongTrack
}

/// Classification of one final playback-confirmation poll tick after `play`.
enum NativePlaylistPlayConfirm: Equatable {
    case confirmed
    case notYet
    case foreign
    case wrongTrack
}

/// Where a cancelled jump stopped, so `ActionRunner` knows whether to preserve
/// inherited pause ownership, claim a new temporary pause, or relinquish pause
/// ownership because replacement playback already started.
enum NativeJumpCancelPhase: Equatable {
    case beforeMutation
    case pausedMidJump
    case afterPlayIssued
}

/// Outcome of `jumpInNativeCurrentPlaylist`.
enum NativePlaylistJumpResult: Equatable {
    case jumped
    case cancelled(NativeJumpCancelPhase)
    case notInCurrentPlaylist
    case refused(String)
}

/// Precondition passed into every guarded mutating AppleScript command so an
/// external Music.app takeover or shuffle toggle between polls never mutates
/// the wrong playlist or track.
struct NativePlaylistCommandGuard: Equatable {
    let playlistID: String         // uppercase expected current playlist ID, or ""
    let playlistName: String       // expected current playlist name (fallback when ID empty)
    let expectedIndex: Int         // expected 1-based current track index before mutation
    let expectedTrackID: String    // uppercase expected current track persistent ID, or ""
}

// MARK: - AppleScript builders (bodies run inside `tell application "Music"`)

let nativePlaylistJumpOKToken = "ok"
let nativePlaylistJumpForeignToken = "foreign"
let nativePlaylistJumpShuffleToken = "shuffle"
let nativePlaylistJumpWrongStateToken = "wrongstate"
let nativePlaylistJumpWrongTrackToken = "wrongtrack"
let nativePlaylistJumpFailedToken = "failed"

/// Read Music.app's live `current playlist`, current track position, shuffle
/// flag, and target track metadata in one Apple Event. Every read is inside its
/// own `try` so an idle/non-library/paused track never throws an unhandled
/// `-1728`. Fields are separated by ASCII 30 (`\u{1E}`).
func nativePlaylistReadScript(targetIndex: Int) -> String {
    let targetBlock: String
    if targetIndex >= 1 {
        targetBlock = """
        try
            set cp to current playlist
            set t to track \(targetIndex) of cp
            set tName to name of t
            if tName is not missing value then set targetTitle to tName as text
            try
                set tArtist to artist of t
                if tArtist is not missing value then set targetArtist to tArtist as text
            end try
            try
                set tID to persistent ID of t
                if tID is not missing value then set targetTrackID to tID as text
            end try
        end try
        """
    } else {
        targetBlock = ""
    }
    return """
    set rs to (ASCII character 30)
    set stateText to ""
    try
        set stateText to (player state as text)
    end try
    set shuffleText to ""
    try
        set shuffleText to (shuffle enabled as text)
    end try
    set cpID to ""
    try
        set cpID to (persistent ID of current playlist) as text
    end try
    set cpName to ""
    try
        set cpName to (name of current playlist) as text
    end try
    set curIdxText to ""
    try
        set curIdxText to (index of current track) as text
    end try
    set curTrackID to ""
    try
        set curTrackID to (persistent ID of current track) as text
    end try
    set totalText to ""
    try
        set totalText to (count of tracks of current playlist) as text
    end try
    set targetTitle to ""
    set targetArtist to ""
    set targetTrackID to ""
    \(targetBlock)
    return stateText & rs & shuffleText & rs & cpID & rs & cpName & rs & curIdxText & rs & curTrackID & rs & totalText & rs & targetTitle & rs & targetArtist & rs & targetTrackID
    """
}

/// Lightweight poll during pause settle, per-step landing, and final play
/// confirmation. Five ASCII-30 fields: state, playlist ID, playlist name,
/// current track index, current track ID.
func nativePlaylistStepPollScript() -> String {
    """
    set rs to (ASCII character 30)
    set stateText to ""
    try
        set stateText to (player state as text)
    end try
    set cpID to ""
    try
        set cpID to (persistent ID of current playlist) as text
    end try
    set cpName to ""
    try
        set cpName to (name of current playlist) as text
    end try
    set curIdxText to ""
    try
        set curIdxText to (index of current track) as text
    end try
    set curTrackID to ""
    try
        set curTrackID to (persistent ID of current track) as text
    end try
    return stateText & rs & cpID & rs & cpName & rs & curIdxText & rs & curTrackID
    """
}

/// Shared AppleScript guard evaluated immediately before every mutating
/// transport command inside Music.app. Returns a refusal token without running
/// the transport command if the playlist, player state, shuffle mode, or track
/// identity no longer matches.
private func nativePlaylistGuardPreamble(
    _ guardSpec: NativePlaylistCommandGuard,
    requirePaused: Bool,
    requireShuffleOff: Bool
) -> String {
    let escPID = escapeAppleScriptString(guardSpec.playlistID.uppercased())
    let escName = escapeAppleScriptString(guardSpec.playlistName)
    let escTID = escapeAppleScriptString(guardSpec.expectedTrackID.uppercased())
    let stateCheck = requirePaused
        ? """
        if stateText is not "paused" then return "\(nativePlaylistJumpWrongStateToken)"
        """
        : """
        if stateText is "" or stateText is "stopped" then return "\(nativePlaylistJumpWrongStateToken)"
        """
    let shuffleCheck = requireShuffleOff
        ? """
        set shuffleText to ""
        try
            set shuffleText to (shuffle enabled as text)
        end try
        if shuffleText is not "false" then return "\(nativePlaylistJumpShuffleToken)"
        """
        : ""
    return """
    set expectedPID to "\(escPID)"
    set expectedName to "\(escName)"
    set expectedIdx to \(guardSpec.expectedIndex)
    set expectedTrackID to "\(escTID)"
    set stateText to ""
    try
        set stateText to (player state as text)
    end try
    set cpID to ""
    try
        set cpID to (persistent ID of current playlist) as text
    end try
    set cpName to ""
    try
        set cpName to (name of current playlist) as text
    end try
    if expectedPID is not "" then
        if cpID is "" or cpID is "missing value" or cpID is not expectedPID then return "\(nativePlaylistJumpForeignToken)"
    else if expectedName is not "" then
        if cpName is "" or cpName is "missing value" or cpName is not expectedName then return "\(nativePlaylistJumpForeignToken)"
    else
        return "\(nativePlaylistJumpForeignToken)"
    end if
    \(stateCheck)
    \(shuffleCheck)
    set curIdx to 0
    try
        set curIdx to (index of current track) as integer
    end try
    set curTrackID to ""
    try
        set curTrackID to (persistent ID of current track) as text
    end try
    if curIdx > 0 then
        if curIdx is not expectedIdx then return "\(nativePlaylistJumpWrongTrackToken)"
        if expectedTrackID is not "" and curTrackID is not "" and curTrackID is not "missing value" and curTrackID is not expectedTrackID then return "\(nativePlaylistJumpWrongTrackToken)"
    else if expectedTrackID is not "" then
        if curTrackID is "" or curTrackID is "missing value" or curTrackID is not expectedTrackID then return "\(nativePlaylistJumpWrongTrackToken)"
    else
        return "\(nativePlaylistJumpWrongTrackToken)"
    end if
    """
}

/// Guarded `pause` before stepping.
func nativePlaylistGuardedPauseScript(_ guardSpec: NativePlaylistCommandGuard) -> String {
    """
    \(nativePlaylistGuardPreamble(guardSpec, requirePaused: false, requireShuffleOff: false))
    pause
    return "\(nativePlaylistJumpOKToken)"
    """
}

/// Guarded `next track` / `previous track` while paused with shuffle verified off.
func nativePlaylistGuardedStepScript(forward: Bool, guardSpec: NativePlaylistCommandGuard) -> String {
    let verb = forward ? "next track" : "previous track"
    return """
    \(nativePlaylistGuardPreamble(guardSpec, requirePaused: true, requireShuffleOff: true))
    \(verb)
    return "\(nativePlaylistJumpOKToken)"
    """
}

/// Guarded final `play` while paused on the verified target track.
func nativePlaylistGuardedPlayScript(_ guardSpec: NativePlaylistCommandGuard) -> String {
    """
    \(nativePlaylistGuardPreamble(guardSpec, requirePaused: true, requireShuffleOff: false))
    play
    return "\(nativePlaylistJumpOKToken)"
    """
}

/// Guarded same-track restart: checks playlist + track identity, seeks to 0
/// (failing honestly if seeking fails), then calls `play`.
func nativePlaylistGuardedRestartAndPlayScript(_ guardSpec: NativePlaylistCommandGuard) -> String {
    """
    \(nativePlaylistGuardPreamble(guardSpec, requirePaused: false, requireShuffleOff: false))
    try
        set player position to 0
    on error
        return "\(nativePlaylistJumpFailedToken)"
    end try
    play
    return "\(nativePlaylistJumpOKToken)"
    """
}

// MARK: - Pure parsers

private func normalizeAppleScriptOptionalID(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty || trimmed.lowercased() == "missing value" { return "" }
    return trimmed.uppercased()
}

private func normalizeAppleScriptOptionalName(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespaces)
    if trimmed.isEmpty || trimmed.lowercased() == "missing value" { return "" }
    return trimmed
}

private func parseAppleScriptBool(_ raw: String) -> Bool? {
    switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "true": return true
    case "false": return false
    default: return nil
    }
}

/// Parse one guarded command script's single-token answer.
func parseNativePlaylistCommandOutcome(_ output: String?) -> NativePlaylistCommandOutcome {
    guard let token = output?.trimmingCharacters(in: .whitespacesAndNewlines) else {
        return .failed
    }
    switch token {
    case nativePlaylistJumpOKToken: return .ok
    case nativePlaylistJumpForeignToken: return .foreign
    case nativePlaylistJumpShuffleToken: return .shuffleOn
    case nativePlaylistJumpWrongStateToken: return .wrongState
    case nativePlaylistJumpWrongTrackToken: return .wrongTrack
    default: return .failed
    }
}

/// Parse `nativePlaylistReadScript`'s 10 ASCII-30 fields.
func parseNativePlaylistState(_ output: String?) -> NativePlaylistState? {
    guard let output else { return nil }
    let fields = output.components(separatedBy: "\u{1E}")
    guard fields.count == 10 else { return nil }
    let state = fields[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let shuffle = parseAppleScriptBool(fields[1])
    let cpID = normalizeAppleScriptOptionalID(fields[2])
    let cpName = normalizeAppleScriptOptionalName(fields[3])
    let curIdx = Int(fields[4].trimmingCharacters(in: .whitespacesAndNewlines))
    let curTrackID = normalizeAppleScriptOptionalID(fields[5])
    let total = max(0, Int(fields[6].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0)
    let targetTitle = fields[7]
    let targetArtist = fields[8]
    let targetTrackID = normalizeAppleScriptOptionalID(fields[9])
    return NativePlaylistState(
        playerState: state,
        shuffleEnabled: shuffle,
        playlistID: cpID,
        playlistName: cpName,
        currentIndex: curIdx,
        currentTrackID: curTrackID,
        totalTracks: total,
        targetTitle: targetTitle,
        targetArtist: targetArtist,
        targetTrackID: targetTrackID
    )
}

/// Parse `nativePlaylistStepPollScript`'s 5 ASCII-30 fields.
func parseNativePlaylistStepPoll(_ output: String?) -> NativePlaylistStepPoll? {
    guard let output else { return nil }
    let fields = output.components(separatedBy: "\u{1E}")
    guard fields.count == 5 else { return nil }
    return NativePlaylistStepPoll(
        playerState: fields[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
        playlistID: normalizeAppleScriptOptionalID(fields[1]),
        playlistName: normalizeAppleScriptOptionalName(fields[2]),
        currentIndex: Int(fields[3].trimmingCharacters(in: .whitespacesAndNewlines)),
        currentTrackID: normalizeAppleScriptOptionalID(fields[4])
    )
}

// MARK: - Pure landing & playback-confirmation classifiers

/// Classify one poll tick while waiting for pause to settle (`settling == true`)
/// or for a single `next track` / `previous track` step to land (`settling == false`).
func classifyNativePlaylistLanding(
    poll: NativePlaylistStepPoll?,
    expectedPlaylistID: String,
    expectedPlaylistName: String,
    expectedIndex: Int,
    previousIndex: Int,
    expectedTrackID: String,
    previousTrackID: String,
    settling: Bool
) -> NativePlaylistLanding {
    guard let poll else { return .notYet }

    // 1. Detect playlist change immediately so we never step or resume a foreign playlist.
    if !expectedPlaylistID.isEmpty {
        if !poll.playlistID.isEmpty && poll.playlistID != expectedPlaylistID {
            return .foreign
        }
    } else if !expectedPlaylistName.isEmpty {
        if !poll.playlistName.isEmpty && poll.playlistName != expectedPlaylistName {
            return .foreign
        }
    }

    // 2. Require paused state (settling allows transient non-paused ticks until pause takes effect).
    if poll.playerState.isEmpty { return .notYet }
    if poll.playerState != "paused" {
        return settling ? .notYet : .wrongState
    }

    // 3. Require positive confirmation that we are still inside the expected playlist.
    if !expectedPlaylistID.isEmpty {
        guard poll.playlistID == expectedPlaylistID else { return .notYet }
    } else if !expectedPlaylistName.isEmpty {
        guard poll.playlistName == expectedPlaylistName else { return .notYet }
    } else {
        return .notYet
    }

    // 4. Verify track landing by 1-based playlist index (cross-checked with track ID
    //    when available). Fall back to persistent ID ONLY when index is unreadable
    //    AND (settling OR both previousTrackID and expectedTrackID are known and
    //    distinct) so adjacent duplicate tracks or an unreadable previous ID can
    //    never falsely land before moving.
    if let idx = poll.currentIndex {
        if idx == expectedIndex {
            if !expectedTrackID.isEmpty && !poll.currentTrackID.isEmpty && poll.currentTrackID != expectedTrackID {
                return .wrongTrack
            }
            return .landed
        }
        if idx == previousIndex { return .notYet }
        return .wrongTrack
    }
    if !expectedTrackID.isEmpty && !poll.currentTrackID.isEmpty {
        if !settling && (previousTrackID.isEmpty || expectedTrackID == previousTrackID) {
            return .notYet
        }
        if poll.currentTrackID == expectedTrackID { return .landed }
        if !previousTrackID.isEmpty && poll.currentTrackID == previousTrackID { return .notYet }
        return .wrongTrack
    }
    return .notYet
}

/// Classify one poll tick after `play` / `restartAndPlay` to confirm Music.app
/// actually transitioned to `playing` on the target track in the expected playlist
/// (and did not silently remain paused or switch tracks).
func classifyNativePlaylistPlayConfirm(
    poll: NativePlaylistStepPoll?,
    expectedPlaylistID: String,
    expectedPlaylistName: String,
    targetIndex: Int,
    targetTrackID: String
) -> NativePlaylistPlayConfirm {
    guard let poll else { return .notYet }

    if !expectedPlaylistID.isEmpty {
        if !poll.playlistID.isEmpty && poll.playlistID != expectedPlaylistID {
            return .foreign
        }
        guard poll.playlistID == expectedPlaylistID else { return .notYet }
    } else if !expectedPlaylistName.isEmpty {
        if !poll.playlistName.isEmpty && poll.playlistName != expectedPlaylistName {
            return .foreign
        }
        guard poll.playlistName == expectedPlaylistName else { return .notYet }
    } else {
        return .notYet
    }

    if let idx = poll.currentIndex {
        if idx != targetIndex { return .wrongTrack }
        if !targetTrackID.isEmpty && !poll.currentTrackID.isEmpty && poll.currentTrackID != targetTrackID {
            return .wrongTrack
        }
    } else if !targetTrackID.isEmpty && !poll.currentTrackID.isEmpty {
        if poll.currentTrackID != targetTrackID { return .wrongTrack }
    } else {
        return .notYet
    }

    if poll.playerState == nowPlayingReadyState {
        return .confirmed
    }
    return .notYet
}

// MARK: - Injectable seams & jump coordinator

struct NativePlaylistJumpSeams {
    var readState: (_ targetIndex: Int, _ timeout: TimeInterval) -> NativePlaylistState?
    var pollStep: (_ timeout: TimeInterval) -> NativePlaylistStepPoll?
    var readMainLibraryID: () -> String? = { nil }
    var pause: (_ guardSpec: NativePlaylistCommandGuard, _ timeout: TimeInterval) -> NativePlaylistCommandOutcome
    var nextTrack: (_ guardSpec: NativePlaylistCommandGuard, _ timeout: TimeInterval) -> NativePlaylistCommandOutcome
    var previousTrack: (_ guardSpec: NativePlaylistCommandGuard, _ timeout: TimeInterval) -> NativePlaylistCommandOutcome
    var play: (_ guardSpec: NativePlaylistCommandGuard, _ timeout: TimeInterval) -> NativePlaylistCommandOutcome
    var restartAndPlay: (_ guardSpec: NativePlaylistCommandGuard, _ timeout: TimeInterval) -> NativePlaylistCommandOutcome
    /// Monotonic clock in seconds (production: `ProcessInfo.processInfo.systemUptime`).
    var now: () -> TimeInterval
    var sleep: (TimeInterval) -> Void
    var onProgress: (String) -> Void
    var isCancelled: () -> Bool = { false }
    var perCallTimeout: TimeInterval = DiscoverCopyTiming.scriptTimeout
    var pauseSettleBound: TimeInterval = 2.0
    var landingBound: TimeInterval = 2.0
    var confirmBound: TimeInterval = 1.5
    var totalJumpBound: TimeInterval = 12.0
    var pollCadence: TimeInterval = 0.08

    static func live(backend: AppleScriptBackend,
                     perCallTimeout: TimeInterval = DiscoverCopyTiming.scriptTimeout,
                     onProgress: @escaping (String) -> Void = { _ in },
                     isCancelled: @escaping () -> Bool = { false }) -> NativePlaylistJumpSeams {
        let run: (String, TimeInterval) -> String? = { script, timeout in
            let bounded = max(0.05, min(perCallTimeout, timeout))
            return try? backend.runMusicBlocking(script, timeout: bounded)
        }
        var cachedMainLibraryID: String?
        let readMainLibraryID: () -> String? = {
            if let cachedMainLibraryID { return cachedMainLibraryID }
            let id = normalizedMainLibraryPersistentID(run(mainLibraryPlaylistIDScript(), perCallTimeout))
            cachedMainLibraryID = id
            return id
        }
        return NativePlaylistJumpSeams(
            readState: { targetIndex, timeout in
                parseNativePlaylistState(run(nativePlaylistReadScript(targetIndex: targetIndex), timeout))
            },
            pollStep: { timeout in
                parseNativePlaylistStepPoll(run(nativePlaylistStepPollScript(), timeout))
            },
            readMainLibraryID: readMainLibraryID,
            pause: { guardSpec, timeout in
                parseNativePlaylistCommandOutcome(run(nativePlaylistGuardedPauseScript(guardSpec), timeout))
            },
            nextTrack: { guardSpec, timeout in
                parseNativePlaylistCommandOutcome(run(nativePlaylistGuardedStepScript(forward: true, guardSpec: guardSpec), timeout))
            },
            previousTrack: { guardSpec, timeout in
                parseNativePlaylistCommandOutcome(run(nativePlaylistGuardedStepScript(forward: false, guardSpec: guardSpec), timeout))
            },
            play: { guardSpec, timeout in
                parseNativePlaylistCommandOutcome(run(nativePlaylistGuardedPlayScript(guardSpec), timeout))
            },
            restartAndPlay: { guardSpec, timeout in
                parseNativePlaylistCommandOutcome(run(nativePlaylistGuardedRestartAndPlayScript(guardSpec), timeout))
            },
            now: { ProcessInfo.processInfo.systemUptime },
            sleep: { Thread.sleep(forTimeInterval: $0) },
            onProgress: onProgress,
            isCancelled: isCancelled,
            perCallTimeout: perCallTimeout
        )
    }
}

let nativePlaylistLoadedStates: Set<String> = [
    "playing", "paused", "fast forwarding", "rewinding"
]

/// Jump to `targetIndex` inside Music.app's native `current playlist` without
/// collapsing `current playlist` to `Library` or adding anything to the library.
///
/// Identity binding (B1):
/// - When `expectedPlaylistID` (captured from the displayed Up Next snapshot) is
///   non-empty, `state.playlistID` MUST equal it. Being a watched Discover copy
///   never substitutes for matching the displayed playlist.
/// - Only when `expectedPlaylistID` is genuinely absent does matching fall back
///   to exact non-library `state.playlistName == expectedRawContext`.
///
/// Transport safety (B2, I1, I2, I3):
/// - Every mutating AppleScript checks playlist, player state, track position,
///   and (for steps) shuffle state immediately before issuing its command.
/// - Final `play` / `restartAndPlay` is confirmed to enter `playing` on the
///   target track before reporting `.jumped`.
/// - One overall monotonic `totalJumpBound` covers the entire jump (starting
///   at `startedAt`, before any initial read), clamping every blocking call's
///   timeout to the remaining budget and rejecting polls that return after the
///   deadline.
func jumpInNativeCurrentPlaylist(
    initialState: NativePlaylistState? = nil,
    startedAt: TimeInterval? = nil,
    expectedPlaylistID: String? = nil,
    expectedRawContext: String,
    displayContext: String,
    targetIndex: Int,
    expectedTitle: String,
    expectedArtist: String,
    seams: NativePlaylistJumpSeams
) -> NativePlaylistJumpResult {
    let contextLabel = displayContext.isEmpty ? cleanContextName(expectedRawContext) : displayContext
    let isTemp = isTempPlaylistName(expectedRawContext)
    let normalizedExpectedPID = expectedPlaylistID?
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .uppercased() ?? ""
    let startTime = startedAt ?? seams.now()
    let overallDeadline = startTime + seams.totalJumpBound

    func remainingBudget(cappedBy bound: TimeInterval? = nil) -> TimeInterval {
        let rem = overallDeadline - seams.now()
        guard rem > 0 else { return 0 }
        let capped = bound.map { min(rem, $0) } ?? rem
        return min(capped, seams.perCallTimeout)
    }

    if seams.isCancelled() { return .cancelled(.beforeMutation) }

    let state: NativePlaylistState
    if let initialState {
        state = initialState
    } else {
        let budget = remainingBudget()
        guard budget > 0 else {
            return .refused("Timed out jumping to '\(expectedTitle)' in '\(contextLabel)'.")
        }
        let read = seams.readState(targetIndex, budget)
        if seams.isCancelled() { return .cancelled(.beforeMutation) }
        guard let read else {
            return isTemp
                ? .refused("Couldn't jump to '\(expectedTitle)' in '\(contextLabel)'.")
                : .notInCurrentPlaylist
        }
        state = read
    }

    let mainLibraryID = normalizedMainLibraryPersistentID(seams.readMainLibraryID())
    let cpIsLibrary = state.playlistName.isEmpty
        || isLibraryContext(name: state.playlistName, playlistID: state.playlistID,
                            mainLibraryPlaylistID: mainLibraryID)
    let contextMatches: Bool
    if !normalizedExpectedPID.isEmpty {
        contextMatches = !state.playlistID.isEmpty && state.playlistID == normalizedExpectedPID
    } else {
        contextMatches = !expectedRawContext.isEmpty && !cpIsLibrary && state.playlistName == expectedRawContext
    }
    guard contextMatches else {
        return isTemp
            ? .refused("'\(contextLabel)' is no longer playing.")
            : .notInCurrentPlaylist
    }

    guard nativePlaylistLoadedStates.contains(state.playerState),
          let curIdx = state.currentIndex,
          curIdx >= 1,
          state.totalTracks >= 1,
          curIdx <= state.totalTracks else {
        return .refused("Couldn't jump to '\(expectedTitle)' in '\(contextLabel)'.")
    }

    let expectedKey = trackKey(title: expectedTitle, artist: expectedArtist)
    guard targetIndex >= 1, targetIndex <= state.totalTracks,
          trackKey(title: state.targetTitle, artist: state.targetArtist) == expectedKey else {
        return .refused("Track list changed — wait a moment and try again.")
    }

    func commandFailureMessage(_ outcome: NativePlaylistCommandOutcome, paused: Bool) -> String {
        switch outcome {
        case .foreign:
            return "'\(contextLabel)' is no longer playing."
        case .shuffleOn:
            return "Turn off Shuffle (s) to jump to a track in '\(contextLabel)'."
        case .wrongState, .wrongTrack, .failed, .ok:
            if paused {
                return "Couldn't jump to '\(expectedTitle)' in '\(contextLabel)' (playback paused)."
            }
            return "Couldn't jump to '\(expectedTitle)' in '\(contextLabel)'."
        }
    }

    func confirmPlayback(targetIdx: Int, targetTID: String) -> NativePlaylistJumpResult {
        let confirmDeadline = min(overallDeadline, seams.now() + seams.confirmBound)
        while true {
            if seams.isCancelled() { return .cancelled(.afterPlayIssued) }
            let now = seams.now()
            let rem = confirmDeadline - now
            if rem <= 0 {
                return .refused("Couldn't confirm '\(expectedTitle)' started playing.")
            }
            let poll = seams.pollStep(min(rem, seams.perCallTimeout))
            let verdict = classifyNativePlaylistPlayConfirm(
                poll: poll,
                expectedPlaylistID: state.playlistID,
                expectedPlaylistName: state.playlistName,
                targetIndex: targetIdx,
                targetTrackID: targetTID
            )
            if verdict == .foreign {
                return .refused("'\(contextLabel)' is no longer playing.")
            }
            if seams.isCancelled() { return .cancelled(.afterPlayIssued) }
            if seams.now() > confirmDeadline {
                return .refused("Couldn't confirm '\(expectedTitle)' started playing.")
            }
            switch verdict {
            case .confirmed:
                return .jumped
            case .foreign:
                return .refused("'\(contextLabel)' is no longer playing.")
            case .wrongTrack:
                return .refused("Couldn't confirm '\(expectedTitle)' playing in '\(contextLabel)'.")
            case .notYet:
                let afterNow = seams.now()
                if afterNow >= confirmDeadline {
                    return .refused("Couldn't confirm '\(expectedTitle)' started playing.")
                }
                seams.sleep(min(seams.pollCadence, confirmDeadline - afterNow))
            }
        }
    }

    // Same track: guarded seek-to-0 + play, then confirm playing on target.
    if targetIndex == curIdx {
        if seams.isCancelled() { return .cancelled(.beforeMutation) }
        let budget = remainingBudget()
        guard budget > 0 else {
            return .refused("Timed out restarting '\(expectedTitle)'.")
        }
        let restartGuard = NativePlaylistCommandGuard(
            playlistID: state.playlistID,
            playlistName: state.playlistName,
            expectedIndex: curIdx,
            expectedTrackID: state.targetTrackID.isEmpty ? state.currentTrackID : state.targetTrackID
        )
        let outcome = seams.restartAndPlay(restartGuard, budget)
        guard outcome == .ok else {
            if outcome == .foreign {
                return .refused("'\(contextLabel)' is no longer playing.")
            }
            if seams.isCancelled() { return .cancelled(.beforeMutation) }
            return .refused("Couldn't restart '\(expectedTitle)'.")
        }
        return confirmPlayback(
            targetIdx: targetIndex,
            targetTID: state.targetTrackID.isEmpty ? state.currentTrackID : state.targetTrackID
        )
    }

    // Stepping sequentially requires Shuffle OFF; fail closed if on or unreadable.
    guard let shuffleEnabled = state.shuffleEnabled else {
        return .refused("Couldn't check Shuffle state for '\(contextLabel)'.")
    }
    if shuffleEnabled {
        return .refused("Turn off Shuffle (s) to jump to a track in '\(contextLabel)'.")
    }

    let distance = abs(targetIndex - curIdx)
    if distance >= 2 {
        seams.onProgress("Jumping to '\(expectedTitle)'\u{2026}")
    }

    enum WaitOutcome {
        case landed(String)
        case cancelled
        case timedOut
        case foreign
        case failed
    }

    func waitForLanding(
        bound: TimeInterval,
        expectedIndex: Int,
        previousIndex: Int,
        expectedTrackID: String,
        previousTrackID: String,
        settling: Bool
    ) -> WaitOutcome {
        let stepDeadline = min(overallDeadline, seams.now() + bound)
        while true {
            if seams.isCancelled() { return .cancelled }
            let now = seams.now()
            let rem = stepDeadline - now
            if rem <= 0 { return .timedOut }
            let poll = seams.pollStep(min(rem, seams.perCallTimeout))
            let verdict = classifyNativePlaylistLanding(
                poll: poll,
                expectedPlaylistID: state.playlistID,
                expectedPlaylistName: state.playlistName,
                expectedIndex: expectedIndex,
                previousIndex: previousIndex,
                expectedTrackID: expectedTrackID,
                previousTrackID: previousTrackID,
                settling: settling
            )
            if verdict == .foreign { return .foreign }
            if seams.isCancelled() { return .cancelled }
            if seams.now() > stepDeadline { return .timedOut }
            switch verdict {
            case .landed:
                return .landed(poll?.currentTrackID ?? "")
            case .foreign:
                return .foreign
            case .wrongState, .wrongTrack:
                return .failed
            case .notYet:
                let afterNow = seams.now()
                if afterNow >= stepDeadline { return .timedOut }
                seams.sleep(min(seams.pollCadence, stepDeadline - afterNow))
            }
        }
    }

    // Pause first if currently playing so intermediate tracks never sound.
    var previousTrackID = state.currentTrackID
    var pausedByUs = false
    let startedPaused = (state.playerState == "paused")
    if !startedPaused {
        if seams.isCancelled() { return .cancelled(.beforeMutation) }
        let budget = remainingBudget()
        guard budget > 0 else {
            return .refused("Timed out jumping to '\(expectedTitle)' in '\(contextLabel)'.")
        }
        let pauseGuard = NativePlaylistCommandGuard(
            playlistID: state.playlistID,
            playlistName: state.playlistName,
            expectedIndex: curIdx,
            expectedTrackID: state.currentTrackID
        )
        let pauseOutcome = seams.pause(pauseGuard, budget)
        guard pauseOutcome == .ok else {
            if pauseOutcome == .foreign {
                return .refused("'\(contextLabel)' is no longer playing.")
            }
            if seams.isCancelled() { return .cancelled(.beforeMutation) }
            return .refused(commandFailureMessage(pauseOutcome, paused: false))
        }
        switch waitForLanding(
            bound: seams.pauseSettleBound,
            expectedIndex: curIdx,
            previousIndex: curIdx,
            expectedTrackID: state.currentTrackID,
            previousTrackID: state.currentTrackID,
            settling: true
        ) {
        case .landed(let tid):
            pausedByUs = true
            if !tid.isEmpty { previousTrackID = tid }
        case .cancelled:
            return .cancelled(.pausedMidJump)
        case .foreign:
            return .refused("'\(contextLabel)' is no longer playing.")
        case .timedOut:
            return .refused("Timed out jumping to '\(expectedTitle)' in '\(contextLabel)'.")
        case .failed:
            return .refused("Couldn't jump to '\(expectedTitle)' in '\(contextLabel)'.")
        }
    }

    // Step one track at a time while paused, guarding every command and verifying each landing.
    let forward = targetIndex > curIdx
    var current = curIdx
    while current != targetIndex {
        let ownsPause = pausedByUs || current != curIdx
        if seams.isCancelled() { return .cancelled(ownsPause ? .pausedMidJump : .beforeMutation) }
        let budget = remainingBudget()
        guard budget > 0 else {
            let suffix = ownsPause ? " (playback paused)." : "."
            return .refused("Timed out jumping to '\(expectedTitle)' in '\(contextLabel)'\(suffix)")
        }
        let nextIdx = forward ? current + 1 : current - 1
        let stepGuard = NativePlaylistCommandGuard(
            playlistID: state.playlistID,
            playlistName: state.playlistName,
            expectedIndex: current,
            expectedTrackID: previousTrackID
        )
        let stepOutcome = forward ? seams.nextTrack(stepGuard, budget) : seams.previousTrack(stepGuard, budget)
        guard stepOutcome == .ok else {
            if stepOutcome == .foreign {
                return .refused("'\(contextLabel)' is no longer playing.")
            }
            if seams.isCancelled() {
                return .cancelled((ownsPause || startedPaused) ? .pausedMidJump : .beforeMutation)
            }
            return .refused(commandFailureMessage(stepOutcome, paused: ownsPause))
        }
        let expectedStepTrackID = (nextIdx == targetIndex) ? state.targetTrackID : ""
        switch waitForLanding(
            bound: seams.landingBound,
            expectedIndex: nextIdx,
            previousIndex: current,
            expectedTrackID: expectedStepTrackID,
            previousTrackID: previousTrackID,
            settling: false
        ) {
        case .landed(let tid):
            previousTrackID = tid
            current = nextIdx
        case .cancelled:
            return .cancelled(.pausedMidJump)
        case .foreign:
            return .refused("'\(contextLabel)' is no longer playing.")
        case .timedOut:
            let suffix = (pausedByUs || startedPaused || current != curIdx) ? " (playback paused)." : "."
            return .refused("Timed out jumping to '\(expectedTitle)' in '\(contextLabel)'\(suffix)")
        case .failed:
            let suffix = (pausedByUs || startedPaused || current != curIdx) ? " (playback paused)." : "."
            return .refused("Couldn't jump to '\(expectedTitle)' in '\(contextLabel)'\(suffix)")
        }
    }

    // Final guarded play, followed by explicit playback confirmation.
    if seams.isCancelled() { return .cancelled(.pausedMidJump) }
    let playBudget = remainingBudget()
    guard playBudget > 0 else {
        return .refused("Timed out jumping to '\(expectedTitle)' in '\(contextLabel)' (playback paused).")
    }
    let finalTrackID = state.targetTrackID.isEmpty ? previousTrackID : state.targetTrackID
    let playGuard = NativePlaylistCommandGuard(
        playlistID: state.playlistID,
        playlistName: state.playlistName,
        expectedIndex: targetIndex,
        expectedTrackID: finalTrackID
    )
    let playOutcome = seams.play(playGuard, playBudget)
    guard playOutcome == .ok else {
        if playOutcome == .foreign {
            return .refused("'\(contextLabel)' is no longer playing.")
        }
        if seams.isCancelled() { return .cancelled(.pausedMidJump) }
        return .refused(commandFailureMessage(playOutcome, paused: true))
    }
    return confirmPlayback(targetIdx: targetIndex, targetTID: finalTrackID)
}
