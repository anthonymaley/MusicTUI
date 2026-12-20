// tools/music/Sources/TUI/AddConsentPrompt.swift
//
// The consent prompt (Option B plan §1.1, Phase 1: [A] and [Esc] only), and
// the partial-arrival choice that follows an add (D-B1).
//
// When a Discover or search play on a MusicTUI output (AirPlay, this Mac, or
// the Mac DAC route) would add songs that are not in the library, nothing is
// added until the person says so here:
//
//   'Kid A' isn't in your library.
//     [A]   Add 12 songs (they stay) and play lossless on SSL 2+   · 3 already yours
//     [Esc] Cancel
//
// The counts are `LibraryMembership`'s, never a title or artist match: only
// songs confirmed absent count toward "Add N"; owned-but-unresolved, ambiguous
// and unreadable songs show as "N can't be checked" and are never added. When
// nothing can be proven absent the prompt offers only [Esc] and names
// `music add`. No product pitch: the iPhone/iPad line belongs to the Output
// tab and onboarding.
//
// This file is the ONLY place a consent is minted for the prompt's [A]
// (`LibraryAddConsent.fromConsentPrompt`; `LibraryAddConsentScanTests` pins
// it). The consent is bound to exactly the request's ids and to the routing
// fence at the moment A was pressed.
//
// The prompt is the shell's, not a scene's: a Discover play has already moved
// to Now Playing when the membership read answers, so the prompt draws over
// whichever tab is showing and takes every key until it is answered.
//
// A prompt answers only once it has been seen (review B1). It arrives from the
// action queue at any moment, including while the person is typing into the
// search or Virtual DJ box, so every presentation gets a new generation and
// the shell reports which generation it painted. Until the generation on
// screen is the one showing, no key answers it: an 'a' typed for the search
// box can never approve a prompt that arrived, or replaced another, after the
// last paint. The shell also discards keys already waiting when a new prompt
// is first painted (`discardTypeAhead`), so keys typed before the prompt could
// be seen are not read as answers to it either.
import Foundation

// MARK: - What the prompt says

/// What the consent prompt is about.
struct AddConsentPrompt: Equatable {
    let request: LibraryAddConsentRequest
    /// What the Output tab calls the output: "Kitchen + Office", "SSL 2+".
    let outputName: String
    /// The Mac DAC route: the Output tab already says "lossless to your DAC"
    /// for it. AirPlay and this Mac's own output say only "play on".
    let lossless: Bool

    /// Nothing is provably absent: only [Esc], and a hint naming `music add`.
    var canAdd: Bool { request.addCount > 0 }
}

/// The hint when nothing can be checked.
let addItYourselfHint = "To add songs yourself: music search, then music add N."

/// Text from outside MusicTUI (a title, a speaker name) made safe to print:
/// escape sequences and control characters removed, line breaks and tabs as
/// spaces, so a title can never move the cursor or restyle the screen.
func terminalSafeLine(_ raw: String) -> String {
    let flat = raw.replacingOccurrences(of: "\r\n", with: " ")
        .replacingOccurrences(of: "\r", with: " ")
        .replacingOccurrences(of: "\n", with: " ")
    return sanitizeLyricsText(flat)
}

/// The prompt's lines, top to bottom.
func addConsentPromptLines(_ prompt: AddConsentPrompt) -> [String] {
    let r = prompt.request
    let title = terminalSafeLine(r.title)
    let output = terminalSafeLine(prompt.outputName)
    var extras: [String] = []
    if r.alreadyOwned > 0 { extras.append("\(r.alreadyOwned) already yours") }
    if r.cantCheck > 0 { extras.append("\(r.cantCheck) can't be checked") }
    let tail = extras.isEmpty ? "" : "   \u{00B7} " + extras.joined(separator: " \u{00B7} ")
    guard prompt.canAdd else {
        return ["MusicTUI can't check whether '\(title)' is in your library." + tail,
                "  [Esc] Cancel",
                addItYourselfHint]
    }
    let songs = r.addCount == 1 ? "Add 1 song (it stays)" : "Add \(r.addCount) songs (they stay)"
    let play = prompt.lossless ? "play lossless on \(output)" : "play on \(output)"
    return ["'\(title)' isn't in your library.",
            "  [A]   \(songs) and \(play)" + tail,
            "  [Esc] Cancel"]
}

/// The partial-arrival choice (D-B1): some songs are in the library, the rest
/// have not appeared by the deadline.
struct ArrivalPrompt: Equatable {
    let title: String
    let available: Int
    let total: Int
}

func arrivalPromptLines(_ prompt: ArrivalPrompt) -> [String] {
    ["'\(terminalSafeLine(prompt.title))': \(prompt.available) of \(prompt.total) songs are in your library so far.",
     "  [Enter] Play available (\(prompt.available)/\(prompt.total))",
     "  [C]     Check again",
     "  [Esc]   Cancel"]
}

/// The person's answer to the consent prompt.
enum AddConsentChoice: Equatable {
    /// [A]: the consent, minted here for exactly the request.
    case add(LibraryAddConsent)
    case cancel
}

/// The person's answer to the partial-arrival choice.
enum ArrivalChoice: Equatable {
    case playAvailable, checkAgain, cancel
}

/// Said when the person cancels: nothing was added and nothing played.
let addConsentCancelledLine = "Cancelled. Nothing was added and nothing played."
/// Said when the person cancels the partial-arrival choice.
func arrivalCancelledLine(_ title: String) -> String {
    "Nothing played. The songs of '\(terminalSafeLine(title))' that were added stay in your library."
}

// MARK: - The shell's prompt

/// One paint of the prompt: what to print, the rows it covers (cleared on the
/// next frame, so a dismissed or smaller prompt leaves nothing behind), and
/// the generation it shows. Empty, with nil rows and generation, when no
/// prompt shows.
struct AddConsentPromptPaint: Equatable {
    let ansi: String
    let rows: ClosedRange<Int>?
    let generation: UInt64?

    static let none = AddConsentPromptPaint(ansi: "", rows: nil, generation: nil)
}

/// The one prompt on screen, owned by the shell. A play on the action queue
/// presents; the shell draws it over the active tab and hands it every key
/// until it is answered. The answer's handler runs on the shell's thread, so
/// it must hand any work back to the action queue.
///
/// No key answers a prompt until the shell has painted it (`markPainted` with
/// the generation `render` returned): until then every key is taken and does
/// nothing (review B1).
final class AddConsentPromptCenter {
    private enum Shown {
        case consent(AddConsentPrompt, fence: () -> LibraryAddFence?, (AddConsentChoice) -> Void)
        case arrival(ArrivalPrompt, (ArrivalChoice) -> Void)
    }

    private let lock = NSLock()
    private var shown: Shown?
    private var changed = false
    /// Moves on every presentation, replacement and answer.
    private var generation: UInt64 = 0
    /// The generation the shell last reported on screen.
    private var paintedGeneration: UInt64?

    init() {}

    var isShowing: Bool { lock.lock(); defer { lock.unlock() }; return shown != nil }

    /// Whether the prompt showing has been painted, so its keys answer it.
    var isArmed: Bool {
        lock.lock(); defer { lock.unlock() }
        return shown != nil && paintedGeneration == generation
    }

    /// The lines on screen now (for tests and the renderer).
    var lines: [String]? {
        lock.lock(); defer { lock.unlock() }
        return Self.lines(shown)
    }

    private static func lines(_ shown: Shown?) -> [String]? {
        switch shown {
        case .consent(let p, _, _)?: return addConsentPromptLines(p)
        case .arrival(let p, _)?: return arrivalPromptLines(p)
        case nil: return nil
        }
    }

    /// Whether the prompt appeared, changed or went since the last call: the
    /// shell repaints then.
    func takeChanged() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let was = changed
        changed = false
        return was
    }

    /// Shows the consent prompt. `fence` is called when A is pressed, but the
    /// Discover caller passes a closure returning the fence it built when the
    /// prompt was RAISED (`routingForReplay`, review B3): a newer play in
    /// between makes that fence stale and the [A] replay is refused. A prompt
    /// already showing is answered Cancel first.
    func present(_ prompt: AddConsentPrompt, fence: @escaping () -> LibraryAddFence?,
                 onChoice: @escaping (AddConsentChoice) -> Void) {
        replace(with: .consent(prompt, fence: fence, onChoice))
    }

    /// Shows the partial-arrival choice.
    func present(_ prompt: ArrivalPrompt, onChoice: @escaping (ArrivalChoice) -> Void) {
        replace(with: .arrival(prompt, onChoice))
    }

    private func replace(with next: Shown) {
        lock.lock()
        let previous = shown
        shown = next
        generation &+= 1
        changed = true
        lock.unlock()
        cancel(previous)
    }

    private func cancel(_ shown: Shown?) {
        switch shown {
        case .consent(_, _, let handler)?: handler(.cancel)
        case .arrival(_, let handler)?: handler(.cancel)
        case nil: break
        }
    }

    /// The shell has put the paint of `generation` on screen (after the
    /// frame is flushed). A paint of an older generation arms nothing.
    func markPainted(_ generation: UInt64) {
        lock.lock(); defer { lock.unlock() }
        paintedGeneration = generation
    }

    /// A key while the prompt shows. Every key is taken; only the prompt's own
    /// keys do anything, and only once the prompt showing has been painted.
    /// Returns false only when nothing is showing.
    @discardableResult
    func handle(_ key: KeyPress) -> Bool {
        lock.lock()
        guard let current = shown else { lock.unlock(); return false }
        // Not yet on screen (it arrived, or replaced another, after the last
        // paint): no key can be an answer to it. Esc is held back too: it was
        // meant for whatever was on screen, and cancelling unseen would lose a
        // play he never got to answer.
        guard paintedGeneration == generation else { lock.unlock(); return true }
        var answer: (() -> Void)?
        switch current {
        case .consent(let prompt, let fence, let handler):
            switch key {
            case .char("a"), .char("A"):
                guard prompt.canAdd else { break }
                // The person's yes, for exactly this request, under the
                // routing fence as it stands now.
                let consent = LibraryAddConsent.fromConsentPrompt(prompt.request, fence: fence())
                answer = { handler(.add(consent)) }
            case .escape:
                answer = { handler(.cancel) }
            default:
                break
            }
        case .arrival(_, let handler):
            switch key {
            case .enter, .char("p"), .char("P"):
                answer = { handler(.playAvailable) }
            case .char("c"), .char("C"):
                answer = { handler(.checkAgain) }
            case .escape:
                answer = { handler(.cancel) }
            default:
                break
            }
        }
        if answer != nil {
            shown = nil
            generation &+= 1
            changed = true
        }
        lock.unlock()
        answer?()
        return true
    }

    /// The prompt as a box over the body, with the generation it shows, read
    /// together so a prompt replaced mid-frame is never marked painted.
    func render(frame: ShellFrame) -> AddConsentPromptPaint {
        lock.lock()
        let lines = Self.lines(shown)
        let gen = generation
        lock.unlock()
        guard let lines else { return .none }
        let box = renderPromptBox(lines, frame: frame)
        return AddConsentPromptPaint(ansi: box.ansi, rows: box.rows, generation: gen)
    }
}

/// Reads and drops every key already waiting, at most `limit` of them. The
/// shell calls it once a new prompt is first on screen: a key typed before
/// then was meant for the tab underneath, never for the prompt. `read` returns
/// nil both when nothing waits and when it consumed a sequence that is no key
/// (a mouse release), so the drain stops only after `idleReads` nils in a row.
/// Returns true when Ctrl-C was among the keys, which still quits.
func discardTypeAhead(limit: Int = 256, idleReads: Int = 3, read: () -> KeyPress?) -> Bool {
    var sawCtrlC = false
    var reads = 0
    var idle = 0
    while reads < limit, idle < idleReads {
        reads += 1
        guard let key = read() else { idle += 1; continue }
        idle = 0
        if key == .ctrlC { sawCtrlC = true }
    }
    return sawCtrlC
}

/// Word-wraps one prompt line to `width` display cells. Runs of spaces inside
/// the line are kept (the "   · 3 already yours" gap), a break drops the run it
/// falls on, and a word wider than a line is split by cells rather than cut.
func wrapPromptText(_ text: String, width: Int) -> [String] {
    guard width > 0 else { return [text] }
    var tokens: [(gap: String, word: String)] = []
    var gap = ""
    var word = ""
    for ch in text {
        if ch == " " {
            if !word.isEmpty { tokens.append((gap, word)); gap = ""; word = "" }
            gap.append(ch)
        } else {
            word.append(ch)
        }
    }
    if !word.isEmpty { tokens.append((gap, word)) }
    var lines: [String] = []
    var current = ""
    var currentWidth = 0
    for token in tokens {
        let gapWidth = token.gap.count
        let wordWidth = terminalDisplayWidth(token.word)
        if currentWidth > 0 && currentWidth + gapWidth + wordWidth <= width {
            current += token.gap + token.word
            currentWidth += gapWidth + wordWidth
            continue
        }
        if currentWidth > 0 { lines.append(current); current = ""; currentWidth = 0 }
        if wordWidth <= width { current = token.word; currentWidth = wordWidth; continue }
        for ch in token.word {
            let cw = graphemeDisplayWidth(ch)
            if currentWidth > 0 && currentWidth + cw > width { lines.append(current); current = ""; currentWidth = 0 }
            current.append(ch)
            currentWidth += cw
        }
    }
    if currentWidth > 0 || lines.isEmpty { lines.append(current) }
    return lines
}

/// A prompt line's key column ("  [A]   ", "  [Esc] ") and the rest. The
/// rest wraps under itself, so the keys stay in one column.
private func splitPromptKey(_ line: String) -> (key: String, text: String) {
    guard let m = line.range(of: "^ *\\[[^\\]]+\\] +", options: .regularExpression) else { return ("", line) }
    return (String(line[m]), String(line[m.upperBound...]))
}

/// The gap before a line's counts ("   · 3 already yours").
private let promptCountsGap = "   \u{00B7} "

/// `text` wrapped to `width`, its counts tail kept whole where it fits: on
/// the last line when there is room, otherwise starting a line of its own, so
/// "· 3" never ends one line with "already yours" on the next.
private func wrapPromptTextKeepingCounts(_ text: String, width: Int) -> [String] {
    guard let gap = text.range(of: promptCountsGap) else { return wrapPromptText(text, width: width) }
    var lines = wrapPromptText(String(text[..<gap.lowerBound]), width: width)
    let counts = "\u{00B7} " + String(text[gap.upperBound...])
    if let last = lines.last, !last.isEmpty,
       terminalDisplayWidth(last) + 3 + terminalDisplayWidth(counts) <= width {
        lines[lines.count - 1] = last + "   " + counts
    } else {
        lines += wrapPromptText(counts, width: width)
    }
    return lines
}

/// The prompt's lines as they fit in a box of at most `maxText` text cells:
/// each wrapped by display width, continuation lines indented under the text.
func promptBoxLines(_ lines: [String], maxText: Int) -> [String] {
    var out: [String] = []
    for line in lines {
        let (key, text) = splitPromptKey(line)
        let keyWidth = terminalDisplayWidth(key)
        guard keyWidth < maxText / 2 else {
            out += wrapPromptTextKeepingCounts(line, width: maxText)
            continue
        }
        let wrapped = wrapPromptTextKeepingCounts(text, width: maxText - keyWidth)
        let indent = String(repeating: " ", count: keyWidth)
        for (i, part) in wrapped.enumerated() { out.append((i == 0 ? key : indent) + part) }
    }
    return out
}

/// A bordered box, centred in the body, holding `lines` wrapped to fit (never
/// cut at a normal width), and the rows it covers. Only at a body too short
/// for every wrapped line is the last line shown cut, ending in "…".
func renderPromptBox(_ lines: [String], frame: ShellFrame) -> (ansi: String, rows: ClosedRange<Int>) {
    let maxInner = max(10, frame.width - 8)
    var body = promptBoxLines(lines, maxText: maxInner - 2)
    let maxBodyLines = max(1, frame.bodyHeight - 2)
    if body.count > maxBodyLines {
        var last = body[maxBodyLines - 1]
        while terminalDisplayWidth(last) + 1 > maxInner - 2, !last.isEmpty { last.removeLast() }
        body = Array(body.prefix(maxBodyLines - 1)) + [last + "\u{2026}"]
    }
    let inner = min(maxInner, (body.map(terminalDisplayWidth).max() ?? 0) + 2)
    let height = body.count + 2
    let top = frame.bodyY + max(0, (frame.bodyHeight - height) / 2)
    let left = max(1, (frame.width - inner - 2) / 2 + 1)
    // The first logical line (the title) is bold, however many rows it wraps to.
    let firstRows = promptBoxLines(Array(lines.prefix(1)), maxText: maxInner - 2).count
    var out = ""
    out += ANSICode.moveTo(row: top, col: left)
        + "\(ANSICode.cyan)\u{256D}\(String(repeating: "\u{2500}", count: inner))\u{256E}\(ANSICode.reset)"
    for (i, line) in body.enumerated() {
        let text = clipToDisplayWidth(line, maxCells: inner - 2)
        let pad = String(repeating: " ", count: max(0, inner - 2 - terminalDisplayWidth(text)))
        let styled = i < firstRows ? "\(ANSICode.bold)\(text)\(ANSICode.reset)" : text
        out += ANSICode.moveTo(row: top + 1 + i, col: left)
            + "\(ANSICode.cyan)\u{2502}\(ANSICode.reset) \(styled)\(pad) \(ANSICode.cyan)\u{2502}\(ANSICode.reset)"
    }
    out += ANSICode.moveTo(row: top + height - 1, col: left)
        + "\(ANSICode.cyan)\u{2570}\(String(repeating: "\u{2500}", count: inner))\u{256F}\(ANSICode.reset)"
    return (out, top...(top + height - 1))
}

/// Keeps cover art off the prompt. On a terminal with Kitty graphics an image
/// is layered over the text, so a cover would draw over the prompt's box.
///
/// While a prompt shows, the shell adds the escape that removes every image
/// placement (the image data stays) after the scene, each frame: a tiny
/// escape, and the scenes keep believing their cover is placed, so they emit
/// nothing for it and nothing is sent again. If a scene's cover changes under
/// the prompt, it places the new one and the same frame removes it. Once the
/// prompt has gone, the scenes are told their placements are gone
/// (`artPlacementsInvalidated`) before they paint, so the cover comes back on
/// that frame, exactly as after a tab switch. Block and chafa art is text, and
/// the box paints over it, so on any other terminal this does nothing.
struct PromptArtGate {
    let kittyEnabled: Bool
    /// Whether placements were removed for a prompt and not yet restored.
    private(set) var hidden = false

    init(kittyEnabled: Bool) { self.kittyEnabled = kittyEnabled }

    /// Before the scene paints. True when the scenes must place their covers
    /// again: the prompt that hid them has gone.
    mutating func beforeScene(promptShowing: Bool) -> Bool {
        guard hidden, !promptShowing else { return false }
        hidden = false
        return true
    }

    /// After the scene paints: what to add to the frame.
    mutating func afterScene(promptShowing: Bool) -> String {
        guard promptShowing, kittyEnabled else { return "" }
        hidden = true
        return kittyDeletePlacementsEscape()
    }
}
