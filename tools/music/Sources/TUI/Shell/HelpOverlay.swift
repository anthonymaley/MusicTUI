// tools/music/Sources/TUI/Shell/HelpOverlay.swift
import Foundation

/// One keybinding row displayed inside the in-app `?` help modal.
struct HelpEntry: Equatable {
    let key: String
    let action: String
}

/// A titled group of keybindings (active tab keys, then global keys).
struct HelpSection: Equatable {
    let title: String
    let entries: [HelpEntry]
}

/// Outcome of feeding a keypress to an open help overlay.
enum HelpOverlayAction: Equatable {
    case none
    case redraw
    case dismiss
    case quit
}

/// Pure modal state for the shell's `?` keybinding cheatsheet.
struct HelpOverlayState: Equatable {
    var isOpen: Bool = false
    var scrollOffset: Int = 0

    mutating func open() {
        isOpen = true
        scrollOffset = 0
    }

    mutating func close() {
        isOpen = false
        scrollOffset = 0
    }

    /// Handle one keypress while the overlay is open.
    /// `Ctrl-C` always quits; `Esc`, `?`, and `q` dismiss; navigation keys scroll.
    mutating func handle(_ key: KeyPress, maxScroll: Int, pageStep: Int = 8) -> HelpOverlayAction {
        let limit = max(0, maxScroll)
        let step = max(1, pageStep)
        scrollOffset = min(max(0, scrollOffset), limit)

        switch key {
        case .ctrlC:
            return .quit
        case .escape, .char("?"), .char("q"):
            close()
            return .dismiss
        case .up, .char("k"):
            guard scrollOffset > 0 else { return .none }
            scrollOffset -= 1
            return .redraw
        case .down, .char("j"):
            guard scrollOffset < limit else { return .none }
            scrollOffset += 1
            return .redraw
        case .pageUp, .char("\u{15}"): // Ctrl-U
            let next = max(0, scrollOffset - step)
            guard next != scrollOffset else { return .none }
            scrollOffset = next
            return .redraw
        case .pageDown, .char("\u{04}"): // Ctrl-D
            let next = min(limit, scrollOffset + step)
            guard next != scrollOffset else { return .none }
            scrollOffset = next
            return .redraw
        case .home, .char("g"):
            guard scrollOffset != 0 else { return .none }
            scrollOffset = 0
            return .redraw
        case .end, .char("G"):
            guard scrollOffset != limit else { return .none }
            scrollOffset = limit
            return .redraw
        case .mouse(let event):
            switch event.kind {
            case .scrollUp:
                guard scrollOffset > 0 else { return .none }
                scrollOffset -= 1
                return .redraw
            case .scrollDown:
                guard scrollOffset < limit else { return .none }
                scrollOffset += 1
                return .redraw
            case .leftClick:
                return .none
            }
        default:
            return .none
        }
    }
}

/// Result of routing a key through the shell's help-overlay layer.
enum ShellHelpStep: Equatable {
    /// Overlay was closed and the key is not `?` (or scene is capturing): fall through to normal routing.
    case passthrough
    /// Overlay opened (`?` outside a capturing scene): invalidate Kitty art placements and repaint.
    case opened
    /// Overlay dismissed (`Esc`, `?`, `q`): invalidate Kitty art placements and repaint.
    case dismissed
    /// Overlay stayed open and scrolled (or swallowed a key).
    case handled(needsRender: Bool)
    /// `Ctrl-C` while overlay was open: exit cleanly through the shell's normal return path.
    case quit
}

/// Pure coordinator step for `?` open/close/scroll routing, keeping Kitty
/// placement invalidation and scene-capture isolation directly unit-testable.
func stepHelpOverlay(_ state: inout HelpOverlayState, key: KeyPress,
                     sceneCapturing: Bool, maxScroll: Int, pageStep: Int = 8) -> ShellHelpStep {
    if state.isOpen {
        switch state.handle(key, maxScroll: maxScroll, pageStep: pageStep) {
        case .quit:    return .quit
        case .dismiss: return .dismissed
        case .redraw:  return .handled(needsRender: true)
        case .none:    return .handled(needsRender: false)
        }
    }
    guard shellRoute(for: key, sceneCapturing: sceneCapturing) == .globals,
          resolveGlobalKey(key) == .help else {
        return .passthrough
    }
    state.open()
    return .opened
}

/// Build the normal (non-toast, non-modal) shell footer line for `maxWidth` columns.
///
/// - When the active scene is capturing raw text input (filter, search, URL
///   entry, DJ box), globals, `? Help`, and `q Quit` are suppressed because
///   those keys type literally; only the scene's own hint plus `Ctrl-C Quit`
///   is shown.
/// - Otherwise, `? Help  q Quit` is reserved at the right edge before
///   truncating the variable middle (`scene.footerHint` and playback globals)
///   so help and quit remain discoverable even on 80-column terminals.
func buildShellFooter(tabCount: Int, sceneHint: String, globals: String,
                      sceneCapturing: Bool, maxWidth: Int) -> String {
    guard maxWidth > 0 else { return "" }
    if sceneCapturing {
        let tail = "Ctrl-C Quit"
        let trimmed = sceneHint.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return clipHelpText(tail, to: maxWidth) }
        return joinFooterPreservingTail(lead: trimmed, separator: "   ", tail: tail, maxWidth: maxWidth)
    }

    let tail = "? Help  q Quit"
    var leadParts = ["1-\(tabCount) Tabs"]
    let trimmedHint = sceneHint.trimmingCharacters(in: .whitespaces)
    if !trimmedHint.isEmpty { leadParts.append(trimmedHint) }
    let trimmedGlobals = globals.trimmingCharacters(in: .whitespaces)
    if !trimmedGlobals.isEmpty { leadParts.append(trimmedGlobals) }
    let lead = leadParts.joined(separator: "   ")
    return joinFooterPreservingTail(lead: lead, separator: "  ", tail: tail, maxWidth: maxWidth)
}

/// Render the footer ANSI segment while Help is open, giving pending status
/// toasts precedence so async errors or licence notices never expire unseen.
func renderHelpFooterANSI(toast: StatusToast?, canScroll: Bool, maxWidth: Int) -> String {
    if let t = toast {
        let color = t.isError ? ANSICode.red : ANSICode.amber
        return "\(color)\(truncFooterText(t.text, to: maxWidth))\(ANSICode.reset)"
    }
    let helpFooter = buildHelpFooter(canScroll: canScroll, maxWidth: maxWidth)
    return "\(ANSICode.dim)\(helpFooter)\(ANSICode.reset)"
}
func buildHelpFooter(canScroll: Bool, maxWidth: Int) -> String {
    let text = canScroll
        ? "Esc / ? / q Close   \u{2191}\u{2193} Scroll   Ctrl-C Quit"
        : "Esc / ? / q Close   Ctrl-C Quit"
    return clipHelpText(text, to: maxWidth)
}

private func joinFooterPreservingTail(lead: String, separator: String, tail: String, maxWidth: Int) -> String {
    let full = lead + separator + tail
    if full.count <= maxWidth { return full }
    if tail.count >= maxWidth { return clipHelpText(tail, to: maxWidth) }
    let leadBudget = maxWidth - tail.count - separator.count
    guard leadBudget >= 2 else { return tail }
    return clipHelpText(lead, to: leadBudget) + separator + tail
}

/// Strict single-cell truncation that never overflows even for `maxWidth <= 1`
/// (unlike `truncText`, which returns the full string when `maxWidth <= 1`).
func clipHelpText(_ s: String, to maxWidth: Int) -> String {
    guard maxWidth > 0 else { return "" }
    if s.count <= maxWidth { return s }
    if maxWidth == 1 { return String(s.prefix(1)) }
    return String(s.prefix(maxWidth - 1)) + "\u{2026}"
}

/// The Return key's help line, on Now (MusicTUI output) and Output (Option
/// B §2.2): listening on this Mac happens only from the MusicTUI output.
let listenReturnHelpAction = "Back to your output after listening on this Mac (MusicTUI stays paused)"

/// Display title for the active scene shown in the help overlay header.
func helpSceneTitle(for scene: SceneID) -> String {
    switch scene {
    case .nowPlaying: return "Now"
    case .discover:   return "Discover"
    case .library:    return "Library"
    case .playlists:  return "Playlists"
    case .radio:      return "Radio"
    case .speakers:   return "Output"
    case .search:     return "Search"
    case .queue:      return "Queue"
    }
}

/// Context-sensitive keybinding sections for the active scene and effective output.
///
/// Reflects the real routing contract per output mode:
/// - Companion outputs (`.source`, `.networkSource`) omit `z` (collection
///   shuffle) and `+`/`-` (volume), matching `shellFooterGlobals`.
/// - Queue jump on Companion (`QueueJump.swift`) is only advertised for
///   `.source`, not `.networkSource`.
/// - Output-tab speaker volume is only advertised when `!mode.usesSource`.
func helpSections(for scene: SceneID, mode: PlaybackMode) -> [HelpSection] {
    let sceneSection = HelpSection(
        title: "\(helpSceneTitle(for: scene)) Tab",
        entries: helpSceneEntries(for: scene, mode: mode)
    )
    var globalEntries: [HelpEntry] = [
        HelpEntry(key: "1-6", action: "Jump to Now / Discover / Library / Playlists / Radio / Output"),
        HelpEntry(key: "Tab / Shift-Tab", action: "Cycle tabs forward / backward"),
        HelpEntry(key: "Space", action: "Play / pause"),
        HelpEntry(key: "< / >", action: "Previous / next track"),
    ]
    if !mode.usesSource {
        globalEntries.append(HelpEntry(key: "z", action: "Shuffle-play current context"))
        globalEntries.append(HelpEntry(key: "+ / -", action: "Master volume \u{00B1}5"))
    }
    globalEntries.append(HelpEntry(key: "T", action: "Cycle color theme (saved to theme.json)"))
    globalEntries.append(HelpEntry(key: "Mouse", action: "Click tabs/rows/progress, scroll lists (--no-mouse to disable)"))
    globalEntries.append(HelpEntry(key: "?", action: "Toggle this keybindings help"))
    globalEntries.append(HelpEntry(key: "q", action: "Quit (outside text input)"))
    globalEntries.append(HelpEntry(key: "Ctrl-C", action: "Quit cleanly from anywhere"))

    return [
        sceneSection,
        HelpSection(title: "Global Keys", entries: globalEntries),
    ]
}

private func helpSceneEntries(for scene: SceneID, mode: PlaybackMode) -> [HelpEntry] {
    switch scene {
    case .nowPlaying:
        switch mode {
        case .source:
            return [
                HelpEntry(key: "\u{2191} / \u{2193}, j / k", action: "Move in Up Next, Controls (when shown), or DJ box"),
                HelpEntry(key: "\u{2190} / \u{2192}", action: "Focus control grid (when shown) / return to Up Next"),
                HelpEntry(key: "Enter", action: "Jump in supported queue / cycle control / follow lyrics / DJ"),
                HelpEntry(key: "[ / ]", action: "Seek \u{00B1}30s"),
                HelpEntry(key: "s / r", action: "Shuffle / repeat (or retry failed lyrics)"),
                HelpEntry(key: "y", action: "Toggle synchronized lyrics pane (LRCLIB)"),
                HelpEntry(key: "a / b", action: "Jump to current artist / album in Library"),
                HelpEntry(key: "n / x", action: "Next-up menu / Quiet (clear queue and pause)"),
                HelpEntry(key: "Esc", action: "Leave DJ box / close lyrics / dismiss menu"),
            ]
        case .networkSource:
            return [
                HelpEntry(key: "\u{2191} / \u{2193}, j / k", action: "Move in Up Next, Controls (when shown), or DJ box"),
                HelpEntry(key: "\u{2190} / \u{2192}", action: "Focus control grid (when shown) / return to Up Next"),
                HelpEntry(key: "Enter", action: "Cycle focused control / follow lyrics / submit DJ"),
                HelpEntry(key: "[ / ]", action: "Seek \u{00B1}30s"),
                HelpEntry(key: "s / r", action: "Shuffle / repeat (or retry failed lyrics)"),
                HelpEntry(key: "y", action: "Toggle synchronized lyrics pane (LRCLIB)"),
                HelpEntry(key: "a / b", action: "Jump to current artist / album in Library"),
                HelpEntry(key: "n / x", action: "Next-up menu / Quiet (clear queue and pause)"),
                HelpEntry(key: "Esc", action: "Leave DJ box / close lyrics / dismiss menu"),
            ]
        case .musicApp:
            return [
                HelpEntry(key: "\u{2191} / \u{2193}, j / k", action: "Move in Up Next, Controls, or into the DJ box"),
                HelpEntry(key: "PgUp / PgDn", action: "Page Up Next by 10 rows (Home / End top / bottom)"),
                HelpEntry(key: "\u{2190} / \u{2192}", action: "Focus control grid / return to Up Next or Lyrics"),
                HelpEntry(key: "Enter", action: "Play selected track / cycle control / follow lyrics / DJ"),
                HelpEntry(key: "[ / ]", action: "Seek \u{00B1}30s"),
                HelpEntry(key: "s / m", action: "Shuffle on/off / cycle order (Songs, Albums, Groupings)"),
                HelpEntry(key: "r / g", action: "Cycle repeat (or retry failed lyrics) / Genius Shuffle"),
                HelpEntry(key: "l", action: "Toggle favorite on current track"),
                HelpEntry(key: "y", action: "Toggle synchronized lyrics pane (LRCLIB)"),
                HelpEntry(key: "a / b", action: "Jump to current artist / album in Library"),
                HelpEntry(key: "n / x", action: "Next-up menu / Quiet (clear queue and pause)"),
                HelpEntry(key: "o", action: listenReturnHelpAction),
                HelpEntry(key: "Esc", action: "Leave DJ box / close lyrics / dismiss menu"),
            ]
        }
    case .discover:
        return [
            HelpEntry(key: "\u{2191} / \u{2193}, j / k", action: "Navigate rails, items, or tracks"),
            HelpEntry(key: "\u{2192}", action: "Drill into rail or album/playlist (never plays)"),
            HelpEntry(key: "\u{2190} / Esc", action: "Go back one level / close search"),
            HelpEntry(key: "Enter", action: "Play station / open album or playlist / play from track"),
            HelpEntry(key: "p", action: "Play focused album or playlist"),
            HelpEntry(key: "/", action: "Search Apple Music catalog (requires Companion data)"),
            HelpEntry(key: "r", action: "Refresh Discover feed (top level)"),
        ]
    case .library:
        return [
            HelpEntry(key: "[ / ]", action: "Switch Artists \u{00B7} Albums \u{00B7} Songs"),
            HelpEntry(key: "\u{2191} / \u{2193}, j / k", action: "Move (g / G top/bottom, Ctrl-d / Ctrl-u jump 10 rows)"),
            HelpEntry(key: "Enter", action: "Open artist/album or play song"),
            HelpEntry(key: "\u{2192}", action: "Drill into artist or album (never plays)"),
            HelpEntry(key: "\u{2190}", action: "Go back immediately (ignored while filtering)"),
            HelpEntry(key: "Esc", action: "Clear filter while editing; else clear marks, then back"),
            HelpEntry(key: "a", action: "Cycle Artist tier filter (All / 12\u{2033}\u{00B7}EP / Albums)"),
            HelpEntry(key: "p / s", action: "Play / shuffle focused item (or marked albums)"),
            HelpEntry(key: "m", action: "Mark / unmark album for combined play"),
            HelpEntry(key: "/", action: "Filter list as you type"),
        ]
    case .playlists:
        return [
            HelpEntry(key: "\u{2191} / \u{2193}, j / k", action: "Move (g / G top/bottom, Ctrl-d / Ctrl-u jump 10 rows)"),
            HelpEntry(key: "Enter", action: "Open playlist tracks / play selected track"),
            HelpEntry(key: "\u{2192}", action: "Open playlist tracks (never plays)"),
            HelpEntry(key: "\u{2190}", action: "Go back immediately (ignored while filtering)"),
            HelpEntry(key: "Esc", action: "Clear filter while editing; else clear marks, then back"),
            HelpEntry(key: "b", action: "Jump to Now Playing"),
            HelpEntry(key: "p / s", action: "Play / shuffle playlist (or marked playlists)"),
            HelpEntry(key: "m", action: "Mark / unmark playlist for combined play"),
            HelpEntry(key: "/", action: "Filter playlists as you type"),
            HelpEntry(key: "r", action: "Refresh or retry load (when offered)"),
        ]
    case .radio:
        return [
            HelpEntry(key: "[ / ]", action: "Switch Favorites \u{00B7} Live \u{00B7} Personal"),
            HelpEntry(key: "\u{2191} / \u{2193}, j / k", action: "Move selection"),
            HelpEntry(key: "Enter", action: "Play selected station"),
            HelpEntry(key: "f", action: "Favorite / unfavorite station"),
            HelpEntry(key: "/", action: "Search catalog stations"),
            HelpEntry(key: "a", action: "Add station by Apple Music share URL"),
            HelpEntry(key: "Esc", action: "Clear search or cancel input"),
        ]
    case .speakers:
        let enterAction = mode.usesSource
            ? "Switch to MusicTUI / select output / expand EQ picker"
            : "Toggle speaker / switch output / expand EQ picker"
        let lrAction = mode.usesSource
            ? "Quick-cycle EQ preset (volume is MusicTUI only)"
            : "Adjust active AirPlay speaker volume / cycle EQ preset"
        return [
            HelpEntry(key: "\u{2191} / \u{2193}, j / k", action: "Move through outputs, AirPlay speakers, and EQ"),
            HelpEntry(key: "Enter", action: enterAction),
            HelpEntry(key: "\u{2190} / \u{2192}", action: lrAction),
            HelpEntry(key: "e", action: "Toggle EQ on/off (outside confirmation prompts)"),
            HelpEntry(key: "f", action: "Forget paired Companion device"),
            HelpEntry(key: "o", action: listenReturnHelpAction),
            HelpEntry(key: "Esc", action: "Collapse EQ picker / cancel pairing"),
        ]
    case .search, .queue:
        return [
            HelpEntry(key: "\u{2191} / \u{2193}, j / k", action: "Move selection"),
            HelpEntry(key: "Enter", action: "Select / play"),
            HelpEntry(key: "Esc", action: "Go back"),
        ]
    }
}

/// Flattened display rows inside the modal body.
enum HelpLine: Equatable {
    case section(String)
    case entry(key: String, action: String)
    case blank
}

func buildHelpLines(for scene: SceneID, mode: PlaybackMode) -> [HelpLine] {
    let sections = helpSections(for: scene, mode: mode)
    var lines: [HelpLine] = []
    for (idx, section) in sections.enumerated() {
        if idx > 0 { lines.append(.blank) }
        lines.append(.section(section.title))
        for entry in section.entries {
            lines.append(.entry(key: entry.key, action: entry.action))
        }
    }
    return lines
}

/// Render the centered `?` keybindings modal into the shell body region.
/// Clears every body row first so no underlying scene text bleeds through.
/// Returns the ANSI string and the maximum valid scroll offset for this frame.
func renderHelpOverlay(frame: ShellFrame, scene: SceneID, mode: PlaybackMode,
                       scrollOffset: Int) -> (ansi: String, maxScroll: Int) {
    var out = ""
    let bodyBottom = frame.bodyY + frame.bodyHeight
    for r in frame.bodyY..<bodyBottom {
        out += ANSICode.moveTo(row: r, col: 1) + ANSICode.clearLine
    }
    guard frame.bodyHeight > 0, frame.width > 0 else { return (out, 0) }

    let lines = buildHelpLines(for: scene, mode: mode)

    // Very short or very narrow terminals skip the decorative border so every
    // available row carries real keybinding content without wrapping.
    let useBorder = frame.bodyHeight >= 5 && frame.width >= 30
    if !useBorder {
        let startCol = frame.width >= 3 ? 2 : 1
        let usableW = max(1, frame.width - (startCol - 1))
        let maxScroll = max(0, lines.count - frame.bodyHeight)
        let clampedScroll = min(max(0, scrollOffset), maxScroll)
        let visible = Array(lines.dropFirst(clampedScroll).prefix(frame.bodyHeight))
        for (i, line) in visible.enumerated() {
            let row = frame.bodyY + i
            out += ANSICode.moveTo(row: row, col: startCol)
            out += formatHelpLineMeasured(line, innerWidth: usableW).0
        }
        return (out, maxScroll)
    }

    // Centered modal width: generous on wide terminals, cleanly bounded on 80-col.
    let boxW = min(max(30, frame.width - 4), 86)
    let innerW = boxW - 4 // "│ " + content + " │"
    let boxH = min(frame.bodyHeight, lines.count + 2)
    let startCol = max(1, (frame.width - boxW) / 2 + 1)
    let startRow = frame.bodyY + max(0, (frame.bodyHeight - boxH) / 2)

    let titleText = " Keybindings \u{00B7} \(helpSceneTitle(for: scene)) "
    let clippedTitle = clipHelpText(titleText, to: max(1, boxW - 4))
    let topFill = max(0, boxW - 3 - clippedTitle.count)
    out += ANSICode.moveTo(row: startRow, col: startCol)
    out += "\(ANSICode.cyan)\u{250C}\u{2500}\(ANSICode.bold)\(clippedTitle)\(ANSICode.reset)\(ANSICode.cyan)\(String(repeating: "\u{2500}", count: topFill))\u{2510}\(ANSICode.reset)"

    let contentRows = boxH - 2
    let modalMaxScroll = max(0, lines.count - contentRows)
    let modalScroll = min(max(0, scrollOffset), modalMaxScroll)
    let modalVisible = Array(lines.dropFirst(modalScroll).prefix(contentRows))

    for i in 0..<contentRows {
        let row = startRow + 1 + i
        out += ANSICode.moveTo(row: row, col: startCol)
        out += "\(ANSICode.cyan)\u{2502}\(ANSICode.reset) "
        if i < modalVisible.count {
            let (styled, visibleLen) = formatHelpLineMeasured(modalVisible[i], innerWidth: innerW)
            let pad = max(0, innerW - visibleLen)
            out += styled + String(repeating: " ", count: pad)
        } else {
            out += String(repeating: " ", count: innerW)
        }
        out += " \(ANSICode.cyan)\u{2502}\(ANSICode.reset)"
    }

    let hintText: String
    if modalMaxScroll > 0 {
        hintText = " Esc/? Close \u{00B7} \u{2191}\u{2193} Scroll (\(modalScroll + 1)-\(min(lines.count, modalScroll + contentRows))/\(lines.count)) "
    } else {
        hintText = " Esc / ? / q Close "
    }
    let clippedHint = clipHelpText(hintText, to: max(1, boxW - 4))
    let botFill = max(0, boxW - 3 - clippedHint.count)
    out += ANSICode.moveTo(row: startRow + boxH - 1, col: startCol)
    out += "\(ANSICode.cyan)\u{2514}\u{2500}\(ANSICode.dim)\(clippedHint)\(ANSICode.reset)\(ANSICode.cyan)\(String(repeating: "\u{2500}", count: botFill))\u{2518}\(ANSICode.reset)"

    return (out, modalMaxScroll)
}

private func formatHelpLineMeasured(_ line: HelpLine, innerWidth: Int) -> (String, Int) {
    guard innerWidth > 0 else { return ("", 0) }
    switch line {
    case .blank:
        return ("", 0)
    case .section(let title):
        let clipped = clipHelpText(title.uppercased(), to: innerWidth)
        return ("\(ANSICode.bold)\(ANSICode.cyan)\(clipped)\(ANSICode.reset)", clipped.count)
    case .entry(let key, let action):
        let keyColW = min(18, max(8, innerWidth / 3))
        // Require at least 2 columns for the action column; otherwise fall back
        // to a single clipped line so narrow terminals never wrap.
        if innerWidth < keyColW + 4 {
            let joined = clipHelpText("\(key) \(action)", to: innerWidth)
            return ("\(ANSICode.brightWhite)\(joined)\(ANSICode.reset)", joined.count)
        }
        let clippedKey = clipHelpText(key, to: keyColW)
        let keyPad = String(repeating: " ", count: max(0, keyColW - clippedKey.count))
        let actionW = innerWidth - keyColW - 2
        let clippedAction = clipHelpText(action, to: actionW)
        let styled = "\(ANSICode.bold)\(ANSICode.brightWhite)\(clippedKey)\(ANSICode.reset)\(keyPad)  \(ANSICode.dim)\(clippedAction)\(ANSICode.reset)"
        return (styled, keyColW + 2 + clippedAction.count)
    }
}
