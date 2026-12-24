// tools/music/Sources/TUI/AddConsentPrompt.swift
//
// The consent prompt (Option B plan §1.1, with Phase 2's [Enter], §2.3), and
// the partial-arrival choice that follows an add (D-B1).
//
// When a Discover or search play on a MusicTUI output (AirPlay, this Mac, or
// the Mac DAC route) would add songs that are not in the library, nothing is
// added until the person says so here:
//
//   'Kid A' isn't in your library.
//     [Enter] Listen on this Mac without adding   · AAC · pauses AirPlay / DAC rate-switch
//     [A]     Add 12 songs (they stay) and play lossless on SSL 2+   · 3 already yours
//     [Esc]   Cancel
//
// [Enter] shows only when MusicTUI Companion on this Mac advertises
// `output.listen_mac` (which it does only while its licence is serving);
// otherwise the dialog is Phase 1's, unchanged. The catalogue DJ never asks
// here (D-B3).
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
// be seen are not read as answers to it either, and the prompt stays unarmed
// until that backlog is gone, however long it is (`PromptArming`, review
// round 2 B1).
//
// The box reserves its rows for the choice first ([A] with what it adds and
// where it plays, [Esc]; the arrival prompt's [Enter], [C], [Esc]) and gives
// the title what is left. When the terminal is too small for the choice
// itself, the box says so and offers only [Esc]: [A] and [Enter] never answer
// a frame on which their line was cut.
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
    /// Phase 2's [Enter]: Companion advertised `output.listen_mac`.
    var listenOnMac: Bool = false

    /// Nothing is provably absent: only [Esc], and a hint naming `music add`.
    var canAdd: Bool { request.addCount > 0 }
}

/// The hint when nothing can be checked.
let addItYourselfHint = "To add songs yourself: music search, then music add N."

/// [Enter]'s words (§2.3): what it does, then what it costs.
let listenOnMacPromptChoice = "Listen on this Mac without adding   \u{00B7} AAC \u{00B7} pauses AirPlay / DAC rate-switch"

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
    let listen = "  [Enter] " + listenOnMacPromptChoice
    guard prompt.canAdd else {
        guard prompt.listenOnMac else {
            return ["MusicTUI can't check whether '\(title)' is in your library." + tail,
                    "  [Esc] Cancel",
                    addItYourselfHint]
        }
        return ["MusicTUI can't check whether '\(title)' is in your library." + tail,
                listen,
                "  [Esc]   Cancel",
                addItYourselfHint]
    }
    let songs = r.addCount == 1 ? "Add 1 song (it stays)" : "Add \(r.addCount) songs (they stay)"
    let play = prompt.lossless ? "play lossless on \(output)" : "play on \(output)"
    guard prompt.listenOnMac else {
        return ["'\(title)' isn't in your library.",
                "  [A]   \(songs) and \(play)" + tail,
                "  [Esc] Cancel"]
    }
    return ["'\(title)' isn't in your library.",
            listen,
            "  [A]     \(songs) and \(play)" + tail,
            "  [Esc]   Cancel"]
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
    /// [Enter]: listen on this Mac without adding. No consent: nothing is
    /// added.
    case listen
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
/// next frame, so a dismissed or smaller prompt leaves nothing behind), the
/// generation it shows, and whether every line of the choice is whole on
/// screen (`choiceWhole`: false on a terminal too small for it, and then [A]
/// and [Enter] do not answer). Empty, with nil rows and generation, when no
/// prompt shows.
struct AddConsentPromptPaint: Equatable {
    let ansi: String
    let rows: ClosedRange<Int>?
    let generation: UInt64?
    let choiceWhole: Bool

    static let none = AddConsentPromptPaint(ansi: "", rows: nil, generation: nil, choiceWhole: false)
}

/// The one prompt on screen, owned by the shell. A play on the action queue
/// presents; the shell draws it over the active tab and hands it every key
/// until it is answered. The answer's handler runs on the shell's thread, so
/// it must hand any work back to the action queue.
///
/// No key answers a prompt until the shell has painted it (`markPainted` with
/// the generation `render` returned, which the shell reports only once the
/// keys typed before it are gone, `PromptArming`): until then every key is
/// taken and does nothing (review B1). [A] and [Enter] also need that paint to
/// have shown the choice whole.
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
    /// Whether that paint showed every line of the choice whole.
    private var paintedChoiceWhole = false

    init() {}

    var isShowing: Bool { lock.lock(); defer { lock.unlock() }; return shown != nil }

    /// Whether the prompt showing has been painted, so its keys answer it.
    var isArmed: Bool {
        lock.lock(); defer { lock.unlock() }
        return shown != nil && paintedGeneration == generation
    }

    /// Whether [A] or [Enter] would answer now: painted, with the choice's
    /// lines whole on screen.
    var isChoiceArmed: Bool {
        lock.lock(); defer { lock.unlock() }
        return shown != nil && paintedGeneration == generation && paintedChoiceWhole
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
    /// frame is flushed, and once the keys typed before it are gone).
    /// `choiceWhole` is that paint's: a frame whose choice was cut arms only
    /// [Esc] (and Check again). A paint of an older generation arms nothing.
    func markPainted(_ generation: UInt64, choiceWhole: Bool) {
        lock.lock(); defer { lock.unlock() }
        paintedGeneration = generation
        paintedChoiceWhole = choiceWhole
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
                // Never on a frame that cut the line saying what A adds,
                // that it stays, and where it plays.
                guard prompt.canAdd, paintedChoiceWhole else { break }
                // The person's yes, for exactly this request, under the
                // routing fence as it stands now.
                let consent = LibraryAddConsent.fromConsentPrompt(prompt.request, fence: fence())
                answer = { handler(.add(consent)) }
            case .enter:
                // Only when offered, and never on a frame that cut its line.
                guard prompt.listenOnMac, paintedChoiceWhole else { break }
                answer = { handler(.listen) }
            case .escape:
                answer = { handler(.cancel) }
            default:
                break
            }
        case .arrival(_, let handler):
            switch key {
            case .enter, .char("p"), .char("P"):
                guard paintedChoiceWhole else { break }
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
        return AddConsentPromptPaint(ansi: box.ansi, rows: box.rows, generation: gen, choiceWhole: box.choiceWhole)
    }
}

/// What one `discardTypeAhead` pass found.
struct TypeAheadDrain: Equatable {
    /// Ctrl-C was among the dropped keys: it still quits.
    var sawCtrlC: Bool
    /// Nothing was left waiting: the pass ended on idle reads, not on its
    /// limit.
    var complete: Bool
}

/// One step of a type-ahead drain: no byte was waiting (`.empty`), or bytes
/// were consumed, producing a key or nothing (an ignored escape sequence or a
/// mouse release, `.consumed(nil)`). Review round 3, B1: only `.empty` is
/// evidence that the buffer is exhausted.
enum DrainStep: Equatable {
    case empty
    case consumed(KeyPress?)
}

/// Reads and drops keys already waiting, at most `limit` reads in one pass.
/// The shell runs it once a new prompt is on screen: a key typed before then
/// was meant for the tab underneath, never for the prompt. The pass is
/// complete only when `read` reports `.empty`, `emptyReads` times in a row: a
/// consumed sequence that produced no key is NOT idleness, however many come
/// in a row (three ignored escapes then 'a' must not arm the prompt with the
/// 'a' still queued). A pass that reaches `limit` is not complete, and the
/// prompt stays unarmed until a later pass is (`PromptArming`).
func discardTypeAhead(limit: Int = 256, emptyReads: Int = 2, read: () -> DrainStep) -> TypeAheadDrain {
    var sawCtrlC = false
    var reads = 0
    var empties = 0
    while reads < limit, empties < emptyReads {
        reads += 1
        switch read() {
        case .empty:
            empties += 1
        case .consumed(let key):
            empties = 0
            if key == .ctrlC { sawCtrlC = true }
        }
    }
    return TypeAheadDrain(sawCtrlC: sawCtrlC, complete: empties >= emptyReads)
}

/// When the prompt on screen may take its keys (review round 2, B1). The shell
/// reports each frame's paint (`painted`) and calls `step` once per loop pass,
/// after any paint and before it reads a key. A newly painted generation is
/// armed only once every key already waiting has been dropped: one bounded
/// pass per loop pass, so a backlog longer than one pass (a long paste, a held
/// key) keeps the prompt unarmed until it is gone rather than arming it with
/// keys still queued. Keys the shell reads in between go to the prompt, which
/// takes them and, unarmed, does nothing with them.
struct PromptArming {
    /// The prompt generation on screen as of the last frame, and whether that
    /// frame showed its choice whole. nil when the frame showed no prompt.
    private var onScreen: (generation: UInt64, choiceWhole: Bool)?
    /// The generation whose waiting keys have all been dropped.
    private var drained: UInt64?

    init() {}

    /// The frame just flushed carried `paint`.
    mutating func painted(_ paint: AddConsentPromptPaint) {
        onScreen = paint.generation.map { ($0, paint.choiceWhole) }
    }

    /// Drops waiting keys until none are left, then arms the prompt on screen.
    /// Returns true when Ctrl-C was among the dropped keys: the shell quits.
    mutating func step(_ center: AddConsentPromptCenter, limit: Int = 256,
                       read: () -> DrainStep) -> Bool {
        guard let shown = onScreen else { return false }
        if drained != shown.generation {
            let drain = discardTypeAhead(limit: limit, read: read)
            if drain.sawCtrlC { return true }
            guard drain.complete else { return false }
            drained = shown.generation
        }
        center.markPainted(shown.generation, choiceWhole: shown.choiceWhole)
        return false
    }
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

/// Said in place of a choice the terminal is too small to show whole.
let promptTooSmallLine = "Make the window larger to answer."

/// `rows` kept to at most `count`, the last one kept cut to `width` cells and
/// ending in "…" when any were dropped. Zero rows when `count` is zero.
private func cutPromptRows(_ rows: [String], to count: Int, width: Int) -> [String] {
    guard rows.count > count else { return rows }
    guard count > 0 else { return [] }
    var last = rows[count - 1]
    while terminalDisplayWidth(last) + 1 > width, !last.isEmpty { last.removeLast() }
    return Array(rows.prefix(count - 1)) + [last + "\u{2026}"]
}

/// A bordered box, centred in the body, holding `lines` wrapped to fit, the
/// rows it covers, and whether the choice is whole on screen.
///
/// The first line is the title; every line after it is the choice (the key
/// lines, with what [A] adds, that it stays and where it plays). The choice's
/// rows are reserved first and are never cut, together with at least ONE
/// title row (review round 3, I3: [A] never arms without the row naming what
/// it adds); the title gets the rows left over, its last one cut with "…"
/// when they run out (review round 2, B1). At a normal size nothing is cut.
///
/// When the body is too short or too narrow for the whole choice, the box
/// shows only `promptTooSmallLine` and [Esc], and `choiceWhole` is false: the
/// center then never takes [A] or [Enter] for that frame.
func renderPromptBox(_ lines: [String], frame: ShellFrame)
    -> (ansi: String, rows: ClosedRange<Int>, choiceWhole: Bool) {
    let maxInner = max(10, frame.width - 8)
    let textWidth = maxInner - 2
    let maxBodyLines = max(1, frame.bodyHeight - 2)
    let titleRows = promptBoxLines(Array(lines.prefix(1)), maxText: textWidth)
    let choiceRows = promptBoxLines(Array(lines.dropFirst()), maxText: textWidth)
    /// The box's inner width for `body`, and whether the box with it is all
    /// on screen: inside the body's rows and the terminal's columns, with no
    /// row wider than the box.
    func fit(_ body: [String]) -> (inner: Int, onScreen: Bool) {
        let inner = min(maxInner, (body.map(terminalDisplayWidth).max() ?? 0) + 2)
        let onScreen = inner + 2 <= frame.width && body.count + 2 <= frame.bodyHeight
            && !body.contains(where: { terminalDisplayWidth($0) > inner - 2 })
        return (inner, onScreen)
    }
    var body: [String] = []
    var boldRows = 0
    var choiceWhole = false
    // At least one title row is reserved beside the choice (review round 3,
    // I3): [A] never arms without the row that says WHAT it adds.
    let titleNeeded = titleRows.isEmpty ? 0 : 1
    if choiceRows.count + titleNeeded <= maxBodyLines {
        let title = cutPromptRows(titleRows, to: maxBodyLines - choiceRows.count, width: textWidth)
        body = title + choiceRows
        boldRows = title.count
        choiceWhole = fit(body).onScreen
    }
    if !choiceWhole {
        // Too small for the choice: say so, and keep [Esc] above all.
        let esc = promptBoxLines(["  [Esc] Cancel"], maxText: textWidth)
        let note = promptBoxLines([promptTooSmallLine], maxText: textWidth)
        let escShown = cutPromptRows(esc, to: maxBodyLines, width: textWidth)
        let noteShown = cutPromptRows(note, to: maxBodyLines - escShown.count, width: textWidth)
        body = noteShown + escShown
        boldRows = noteShown.count
    }
    let inner = fit(body).inner
    let height = body.count + 2
    let top = frame.bodyY + max(0, (frame.bodyHeight - height) / 2)
    let left = max(1, (frame.width - inner - 2) / 2 + 1)
    // The title (or the too-small note) is bold, however many rows it wraps to.
    let firstRows = boldRows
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
    return (out, top...(top + height - 1), choiceWhole)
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
