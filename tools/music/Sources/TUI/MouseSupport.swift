// tools/music/Sources/TUI/MouseSupport.swift
// Optional SGR 1006 terminal mouse support: parser, config/opt-out resolution,
// CLI launch decision, and shared layout/hit-testing geometry for tabs, lists,
// and the Now Playing progress bar.
import Foundation

/// Parsed terminal mouse gestures MusicTUI responds to.
/// Button releases, pointer motion/drag, right/middle/auxiliary buttons,
/// horizontal wheel, and modifier-held events are ignored at the parser layer.
enum MouseEventKind: Equatable {
    case leftClick
    case scrollUp
    case scrollDown
}

/// One parsed SGR 1006 mouse event in 1-based terminal coordinates (`col`, `row`),
/// matching ANSI cursor positioning (`ESC[row;colH`).
struct MouseEvent: Equatable {
    let kind: MouseEventKind
    let col: Int
    let row: Int
}

/// Maximum coordinate accepted from a terminal mouse sequence. Keeps arithmetic
/// safe from overflow while easily accommodating ultra-wide/tall terminals.
let maxMouseCoordinate = 10_000

/// Parse the payload following `ESC [ <` in an SGR 1006 mouse sequence
/// (`"<Cb>;<Cx>;<Cy>M"` for press/wheel, `"<Cb>;<Cx>;<Cy>m"` for release).
///
/// Pure and fail-closed: uses an exact allowlist of `Cb` (`0` unmodified left
/// press, `64` scroll up, `65` scroll down) so releases (`m`), motion (`32+`),
/// modifier bits (`4`/`8`/`16`), auxiliary buttons (`128+`, `192+`, `256+`),
/// horizontal wheel (`66`/`67`), out-of-range coordinates, and malformed
/// framing all return `nil`.
func parseSGRMousePayload(_ raw: String) -> MouseEvent? {
    guard let terminator = raw.last, terminator == "M" || terminator == "m" else { return nil }
    if terminator == "m" { return nil }

    let body = raw.dropLast()
    let parts = body.split(separator: ";", omittingEmptySubsequences: false)
    guard parts.count == 3 else { return nil }

    func parseUnsignedASCIIInt(_ slice: Substring) -> Int? {
        guard !slice.isEmpty, slice.count <= 6 else { return nil }
        var value = 0
        for scalar in slice.unicodeScalars {
            guard scalar.value >= 0x30 && scalar.value <= 0x39 else { return nil }
            value = value * 10 + Int(scalar.value - 0x30)
        }
        return value
    }

    guard let cb = parseUnsignedASCIIInt(parts[0]),
          let col = parseUnsignedASCIIInt(parts[1]),
          let row = parseUnsignedASCIIInt(parts[2]),
          col >= 1, col <= maxMouseCoordinate,
          row >= 1, row <= maxMouseCoordinate else {
        return nil
    }

    switch cb {
    case 0:  return MouseEvent(kind: .leftClick, col: col, row: row)
    case 64: return MouseEvent(kind: .scrollUp, col: col, row: row)
    case 65: return MouseEvent(kind: .scrollDown, col: col, row: row)
    default: return nil
    }
}

// MARK: - TUI Config & Opt-Out Resolution

/// User TUI preferences read from `~/.config/music/tui.json`.
/// Missing or malformed files degrade gracefully to defaults (`mouse: true`).
struct TUIConfig: Equatable {
    var mouse: Bool = true

    static let `default` = TUIConfig(mouse: true)

    private struct Raw: Decodable {
        let mouse: Bool?
    }

    static func parse(data: Data) -> TUIConfig? {
        guard let decoded = try? JSONDecoder().decode(Raw.self, from: data) else { return nil }
        return TUIConfig(mouse: decoded.mouse ?? true)
    }
}

/// Bounded, symlink-safe disk reader for `~/.config/music/tui.json`.
struct TUIConfigStore {
    let path: String

    static let maxBytes = 16 * 1024

    static var defaultPath: String {
        NSHomeDirectory() + "/.config/music/tui.json"
    }

    static let live = TUIConfigStore(path: defaultPath)

    func load() -> TUIConfig {
        let url = URL(fileURLWithPath: path)
        switch SafePrivateFile.readBounded(url, maxBytes: Self.maxBytes, requirePrivateMode: false) {
        case .contents(let data, _):
            return TUIConfig.parse(data: data) ?? .default
        case .missing, .failed:
            return .default
        }
    }
}

/// Resolve whether terminal mouse reporting should be enabled for this session.
///
/// Precedence (strictest opt-out wins):
/// 1. CLI `--no-mouse`
/// 2. `MUSICTUI_NO_MOUSE` env var (`1`, `true`, `yes` — case-insensitive)
/// 3. `~/.config/music/tui.json` (`{"mouse": false}`)
/// 4. Default: enabled (`true`)
func resolveMouseEnabled(cliNoMouse: Bool, env: [String: String], config: TUIConfig) -> Bool {
    if cliNoMouse { return false }
    if let raw = env["MUSICTUI_NO_MOUSE"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
       raw == "1" || raw == "true" || raw == "yes" {
        return false
    }
    return config.mouse
}

/// Pure decision for `Now.run()` once ArgumentParser has validated `Now`'s
/// options (`--json`, `--no-mouse`): launch the interactive TUI shell on a TTY
/// unless `--json` was requested.
func shouldLaunchTUI(json: Bool, isTTY: Bool) -> Bool {
    isTTY && !json
}

// MARK: - Shell Mouse Routing & Hit Testing

/// Pure shell-level dispatch decision for a parsed mouse event (after Help modal).
enum ShellMouseDecision: Equatable {
    case ignore
    case deferForResize
    case switchTab(SceneID)
    case forwardToScene(MouseEvent)
}

func decideShellMouseAction(
    event: MouseEvent,
    mouseEnabled: Bool,
    terminalResized: Bool,
    sceneCapturing: Bool,
    activeScene: SceneID,
    tabs: [(id: SceneID, title: String)],
    frame: ShellFrame
) -> ShellMouseDecision {
    guard mouseEnabled else { return .ignore }
    if terminalResized { return .deferForResize }
    guard !sceneCapturing else { return .ignore }
    if event.kind == .leftClick,
       let tabID = hitTestTab(col: event.col, row: event.row, tabs: tabs, frame: frame) {
        return tabID == activeScene ? .ignore : .switchTab(tabID)
    }
    return .forwardToScene(event)
}

/// 1-based inclusive screen rectangle (used for wheel-pane containment checks).
struct ScreenRect: Equatable {
    let rowStart: Int
    let rowEnd: Int
    let colStart: Int
    let colEnd: Int

    func contains(col: Int, row: Int) -> Bool {
        rowStart <= rowEnd && colStart <= colEnd
            && row >= rowStart && row <= rowEnd
            && col >= colStart && col <= colEnd
    }
}

/// 1-based inclusive column range for one tab in the top tab strip.
struct TabHitRange: Equatable {
    let id: SceneID
    let row: Int
    let startCol: Int
    let endCol: Int
}

/// One rendered + clickable segment of the top tab strip, strictly clipped to
/// `frame.width` so rendering never wraps and hit-testing always matches screen cells.
struct TabStripSegment: Equatable {
    let id: SceneID
    let text: String
    let row: Int
    let startCol: Int
    let endCol: Int
    let trailingSeparator: String
}

/// Single-source-of-truth tab label helper shared by rendering and hit-testing.
func tabStripLabel(index: Int, title: String, style: TabStyle) -> String {
    switch style {
    case .full:   return title
    case .digits: return "\(index + 1)"
    case .hidden: return ""
    }
}

/// Shared width-budgeted layout for `renderTabStrip` and `tabHitRanges`.
/// Never emits or registers cells past `frame.width`.
func layoutTabStrip(tabs: [(id: SceneID, title: String)], frame: ShellFrame) -> [TabStripSegment] {
    guard frame.tabStyle != .hidden, frame.tabsY > 0, frame.width >= 6 else { return [] }
    let separator = frame.tabStyle == .digits ? "\u{00B7}" : "   "
    // `renderTabStrip` starts at col 3 and prints "♫  " (3 cells) before tab 0.
    var col = 6
    var segments: [TabStripSegment] = []
    for (i, tab) in tabs.enumerated() {
        let label = tabStripLabel(index: i, title: tab.title, style: frame.tabStyle)
        guard !label.isEmpty else { continue }
        let remaining = frame.width - col + 1
        guard remaining > 0 else { break }
        let shown = label.count <= remaining ? label : String(label.prefix(remaining))
        let startCol = col
        let endCol = col + shown.count - 1
        col = endCol + 1

        var trailing = ""
        if i < tabs.count - 1 {
            let sepRemaining = frame.width - col + 1
            if sepRemaining >= separator.count {
                trailing = separator
                col += separator.count
            } else {
                // No room for another tab after a clipped separator.
                segments.append(TabStripSegment(id: tab.id, text: shown, row: frame.tabsY,
                                                startCol: startCol, endCol: endCol,
                                                trailingSeparator: ""))
                break
            }
        }
        segments.append(TabStripSegment(id: tab.id, text: shown, row: frame.tabsY,
                                        startCol: startCol, endCol: endCol,
                                        trailingSeparator: trailing))
    }
    return segments
}

/// Compute exact 1-based clickable column ranges for `renderTabStrip`.
func tabHitRanges(tabs: [(id: SceneID, title: String)], frame: ShellFrame) -> [TabHitRange] {
    layoutTabStrip(tabs: tabs, frame: frame).map {
        TabHitRange(id: $0.id, row: $0.row, startCol: $0.startCol, endCol: $0.endCol)
    }
}

func hitTestTab(col: Int, row: Int, tabs: [(id: SceneID, title: String)], frame: ShellFrame) -> SceneID? {
    for range in tabHitRanges(tabs: tabs, frame: frame) {
        if row == range.row && col >= range.startCol && col <= range.endCol {
            return range.id
        }
    }
    return nil
}

/// 1-based inclusive column range for one Library sub-view tab (`Artists · Albums · Songs`).
struct SubViewHitRange: Equatable {
    let subView: LibrarySubView
    let row: Int
    let startCol: Int
    let endCol: Int
}

/// One rendered + clickable segment of the Library sub-view header, clipped to `maxCol`.
struct SubViewHeaderSegment: Equatable {
    let subView: LibrarySubView
    let text: String
    let row: Int
    let startCol: Int
    let endCol: Int
    let trailingSeparator: String
}

func librarySubViewLabel(_ subView: LibrarySubView) -> String {
    switch subView {
    case .albums:  return "Albums"
    case .artists: return "Artists"
    case .songs:   return "Songs"
    }
}

/// Shared width-budgeted layout for `LibraryScene.subViewHeader` and hit-testing.
func layoutLibrarySubViewHeader(row: Int, startCol: Int, maxCol: Int) -> [SubViewHeaderSegment] {
    guard row >= 1, startCol >= 1, startCol <= maxCol else { return [] }
    let separator = "  \u{00B7}  "
    var col = startCol
    var segments: [SubViewHeaderSegment] = []
    let all = LibrarySubView.allCases
    for (i, sub) in all.enumerated() {
        let label = librarySubViewLabel(sub)
        let remaining = maxCol - col + 1
        guard remaining > 0 else { break }
        let shown = label.count <= remaining ? label : String(label.prefix(remaining))
        let segStart = col
        let segEnd = col + shown.count - 1
        col = segEnd + 1

        var trailing = ""
        if i < all.count - 1 {
            let sepRemaining = maxCol - col + 1
            if sepRemaining >= separator.count {
                trailing = separator
                col += separator.count
            } else {
                segments.append(SubViewHeaderSegment(subView: sub, text: shown, row: row,
                                                     startCol: segStart, endCol: segEnd,
                                                     trailingSeparator: ""))
                break
            }
        }
        segments.append(SubViewHeaderSegment(subView: sub, text: shown, row: row,
                                             startCol: segStart, endCol: segEnd,
                                             trailingSeparator: trailing))
    }
    return segments
}

/// Compute exact 1-based clickable column ranges matching `LibraryScene.subViewHeader()`.
func librarySubViewHitRanges(row: Int, startCol: Int, maxCol: Int) -> [SubViewHitRange] {
    layoutLibrarySubViewHeader(row: row, startCol: startCol, maxCol: maxCol).map {
        SubViewHitRange(subView: $0.subView, row: $0.row, startCol: $0.startCol, endCol: $0.endCol)
    }
}

func hitTestSubView(col: Int, row: Int, ranges: [SubViewHitRange]) -> LibrarySubView? {
    for range in ranges {
        if row == range.row && col >= range.startCol && col <= range.endCol {
            return range.subView
        }
    }
    return nil
}

/// Clickable vertical list region recorded by a scene during its most recent render.
struct ListHitRegion: Equatable {
    let rowStart: Int
    let rowEnd: Int
    let colStart: Int
    let colEnd: Int
    let scrollOffset: Int
    let itemCount: Int

    func contains(col: Int, row: Int) -> Bool {
        rowStart <= rowEnd && colStart <= colEnd
            && row >= rowStart && row <= rowEnd
            && col >= colStart && col <= colEnd
    }

    /// Map a 1-based click `(col, row)` to a 0-based visible list index, or `nil`
    /// if outside the painted rows or past `itemCount`.
    func hitIndex(col: Int, row: Int) -> Int? {
        guard itemCount > 0, contains(col: col, row: row) else { return nil }
        let idx = scrollOffset + (row - rowStart)
        guard idx >= 0, idx < itemCount else { return nil }
        return idx
    }
}

/// Clickable progress-bar geometry + recording provenance recorded by
/// `NowPlayingScene` during render (populated only when duration and position
/// are both known). Binding `stamp`, track/artist/album/duration, and Companion
/// persistent ID / queue token / queue index prevents a queued click-to-seek
/// from seeking a newly switched output or a different recording (including a
/// same-metadata recording with a different duration or persistent ID).
struct ProgressBarHit: Equatable {
    let row: Int
    let startCol: Int
    let endCol: Int
    let duration: Int
    let stampEpoch: Int
    let stampDataEpoch: Int
    let track: String
    let artist: String
    let album: String
    let bridgePersistentID: String?
    let bridgeQueueToken: String?
    let bridgeQueueIndex: Int?

    var stamp: (epoch: Int, dataEpoch: Int) { (stampEpoch, stampDataEpoch) }
}

/// Convert a click on `hit` into a target seek position in seconds, clamped to
/// `0 ... max(0, duration - 1)` so clicking the right edge never seeks past the
/// track end (which Companion refuses and Music.app immediately skips on).
func progressBarSeekTargetSeconds(col: Int, row: Int, hit: ProgressBarHit) -> Double? {
    guard hit.duration > 0,
          hit.startCol <= hit.endCol,
          row == hit.row,
          col >= hit.startCol, col <= hit.endCol else { return nil }
    let span = hit.endCol - hit.startCol
    let ratio = span > 0 ? Double(col - hit.startCol) / Double(span) : 0.0
    let maxSeek = max(0.0, Double(hit.duration - 1))
    let target = (ratio * Double(hit.duration)).rounded()
    return min(maxSeek, max(0.0, target))
}

/// Validate a live Companion `SourceStatus` against the painted `ProgressBarHit`
/// before issuing `slice.seek`. Rejects non-playing/non-paused status, metadata
/// drift, persistent ID / queue token / queue index mismatch, and duration drift
/// (>1s, catching same-metadata recordings of different lengths).
func companionStatusMatchesSeekTarget(_ live: SourceStatus, hit: ProgressBarHit) -> Bool {
    guard live.playback == "playing" || live.playback == "paused" else { return false }
    guard live.title == hit.track, live.artist == hit.artist else { return false }
    if let expectedPID = hit.bridgePersistentID, live.persistentID != expectedPID { return false }
    if let expectedToken = hit.bridgeQueueToken, live.queueToken != expectedToken { return false }
    if let expectedIndex = hit.bridgeQueueIndex, live.queueIndex != expectedIndex { return false }
    if let liveDuration = live.durationSeconds, abs(liveDuration - Double(hit.duration)) > 1.0 {
        return false
    }
    return true
}

/// Build the recording-identity-fenced Music.app AppleScript for click-to-seek.
/// Verifies playback is playing/paused and live track name, artist, album, and
/// duration (±1s) still match the painted recording before setting `player position`.
func absoluteSeekMusicAppScript(targetSeconds: Int, expectedTrack: String,
                                expectedArtist: String, expectedAlbum: String,
                                expectedDuration: Int) -> String {
    let clamped = max(0, targetSeconds)
    let escTrack = escapeAppleScriptString(expectedTrack)
    let escArtist = escapeAppleScriptString(expectedArtist)
    let escAlbum = escapeAppleScriptString(expectedAlbum)
    let minDur = max(0, expectedDuration - 1)
    let maxDur = expectedDuration + 1
    return """
    if (player state is playing) or (player state is paused) then
        if (name of current track is "\(escTrack)") and (artist of current track is "\(escArtist)") and (album of current track is "\(escAlbum)") then
            set d to duration of current track
            if d >= \(minDur) and d <= \(maxDur) then
                set player position to \(clamped)
            end if
        end if
    end if
    """
}

// MARK: - Terminal Cell-Width Clipping

/// Locale-independent terminal column width estimate for a single Swift
/// `Character` (extended grapheme cluster): East Asian Wide/Fullwidth/CJK and
/// Emoji clusters occupy 2 cells; combining-only clusters occupy 0; standard
/// glyphs occupy 1.
func terminalCellWidth(of ch: Character) -> Int {
    let scalars = ch.unicodeScalars
    guard let first = scalars.first else { return 0 }
    if scalars.count == 1 {
        let v = first.value
        // ASCII fast path
        if v >= 0x20 && v < 0x7F { return 1 }
        if v < 0x20 || v == 0x7F { return 0 }
    }
    for s in scalars {
        if s.properties.isEmojiPresentation || s.value == 0xFE0F { return 2 }
        if isEastAsianWideScalar(s.value) { return 2 }
    }
    if scalars.allSatisfy({ $0.properties.generalCategory == .nonspacingMark
        || $0.properties.generalCategory == .enclosingMark
        || $0.properties.generalCategory == .format }) {
        return 0
    }
    return 1
}

private func isEastAsianWideScalar(_ v: UInt32) -> Bool {
    switch v {
    case 0x1100...0x115F, 0x2329...0x232A, 0x2E80...0x303E, 0x3040...0xA4CF,
         0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE10...0xFE19, 0xFE30...0xFE6F,
         0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x20000...0x3FFFD:
        return true
    default:
        return false
    }
}

/// Clip `text` so its rendered terminal cell width never exceeds `maxColumns`.
/// Appends a 1-cell ellipsis (`…`) when truncated and `maxColumns >= 2`.
func clipToDisplayColumns(_ text: String, maxColumns: Int) -> String {
    guard maxColumns > 0 else { return "" }
    var totalWidth = 0
    for ch in text { totalWidth += terminalCellWidth(of: ch) }
    if totalWidth <= maxColumns { return text }
    if maxColumns == 1 {
        for ch in text {
            let w = terminalCellWidth(of: ch)
            if w <= 1 { return String(ch) }
            break
        }
        return "\u{2026}"
    }
    let budget = maxColumns - 1 // reserve 1 cell for "…"
    var used = 0
    var out = ""
    for ch in text {
        let w = terminalCellWidth(of: ch)
        if used + w > budget { break }
        out.append(ch)
        used += w
    }
    return out + "\u{2026}"
}
