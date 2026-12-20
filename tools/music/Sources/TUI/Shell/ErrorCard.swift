// tools/music/Sources/TUI/Shell/ErrorCard.swift
import Foundation

// MARK: - Readable errors
//
// An error toast borrows the footer line, and a long one used to be cut to
// that line's width, so the part that said why (a MusicKit reason, an output
// name) was the part that vanished. An error that does not fit the footer now
// shows as a bordered card above it, wrapped, and stays until Esc dismisses it
// or a newer message replaces it. A message that fits, and every non-error
// status, is the one-line toast exactly as before.
//
// One component for every tab: the shell draws the card after the active
// scene, so Now, Discover, Search, Output and the rest all get it.
//
// The card is dismissed by its post id (`StatusStore.dismiss(id:)`), never by
// its words, so Esc on an old card cannot take away a newer message that says
// the same thing. A mouse click inside the card dismisses it, and nothing the
// mouse does inside it reaches the tab underneath. The text is made safe to
// print first (`terminalSafeLine`): an error can quote a title or a reply.

/// Most rows the card may take, borders included.
let errorCardMaxRows = 6

/// Whether `toast` shows as a card rather than in the footer line of
/// `footerWidth` cells: an error whose text does not fit there.
func toastNeedsErrorCard(_ toast: StatusToast, footerWidth: Int) -> Bool {
    toast.isError && terminalDisplayWidth(terminalSafeLine(toast.text)) > footerWidth
}

/// The footer width the shell gives a toast in `frame` (the footer starts at
/// column 3 and leaves the last two columns free).
func shellFooterWidth(_ frame: ShellFrame) -> Int { max(1, frame.width - 4) }

/// Word-wraps plain (non-ANSI) text to lines of at most `width` display
/// cells, breaking at spaces. A word wider than a whole line is split across
/// lines rather than cut, so an identifier in an error survives whole.
func wrapPlainText(_ text: String, width: Int) -> [String] {
    guard width > 0 else { return [] }
    var lines: [String] = []
    var current = ""
    var currentWidth = 0
    func flush() { lines.append(current); current = ""; currentWidth = 0 }
    let words = text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).map(String.init)
    for word in words {
        let w = terminalDisplayWidth(word)
        if currentWidth > 0 && currentWidth + 1 + w <= width {
            current += " " + word
            currentWidth += 1 + w
            continue
        }
        if currentWidth > 0 { flush() }
        if w <= width {
            current = word
            currentWidth = w
            continue
        }
        // A word longer than a line: split it by display cells.
        for ch in word {
            let cw = graphemeDisplayWidth(ch)
            if currentWidth + cw > width { flush() }
            current.append(ch)
            currentWidth += cw
        }
    }
    if currentWidth > 0 { flush() }
    return lines
}

/// A box border row of `width` cells with `label` set into it after the
/// corner (`╭─ Label ───╮`). The label is clipped with an ellipsis when the
/// border is too short for it, and dropped when not even two cells of it fit,
/// so the border is always exactly `width` cells and both corners survive.
/// `left` and `right` are single-cell corners.
func labelledBorder(width: Int, label: String, left: String, right: String) -> String {
    guard width >= 2 else { return String(repeating: "\u{2500}", count: max(0, width)) }
    let run = width - 2
    // "─ " + label + " " + at least one "─".
    let room = run - 4
    guard !label.isEmpty, room >= 2 else {
        return left + String(repeating: "\u{2500}", count: run) + right
    }
    let shown = clipToDisplayWidth(label, maxCells: room)
    let used = 2 + terminalDisplayWidth(shown) + 1
    return left + "\u{2500} " + shown + " " + String(repeating: "\u{2500}", count: run - used) + right
}

/// Where the card goes and what it says, for one frame.
struct ErrorCardLayout: Equatable {
    /// First screen row (the top border).
    let top: Int
    /// Last screen row (the bottom border, on the footer row).
    let bottom: Int
    let col: Int
    /// Box width in cells, borders included.
    let width: Int
    /// The wrapped lines shown; the last ends in "…" when the text was cut.
    let lines: [String]
}

/// The card for `text` in `frame`, or nil when there is no room for one (the
/// caller then shows the one-line toast as before). The card sits at the
/// bottom of the screen, its bottom border on the footer row, and takes at
/// most `errorCardMaxRows` rows and never more than half of the rows from the
/// body's top to the footer, so most of what the person was acting on stays
/// in view.
func errorCardLayout(text: String, frame: ShellFrame) -> ErrorCardLayout? {
    let width = shellFooterWidth(frame)
    let inner = width - 4
    guard inner >= 8 else { return nil }
    let available = frame.footerY - frame.bodyY + 1
    let maxRows = min(errorCardMaxRows, available / 2)
    let maxLines = maxRows - 2
    guard maxLines >= 1 else { return nil }
    var lines = wrapPlainText(text, width: inner)
    guard !lines.isEmpty else { return nil }
    if lines.count > maxLines {
        // The last line shown ends in "…", so a cut card never reads as whole.
        var last = lines[maxLines - 1]
        while terminalDisplayWidth(last) + 1 > inner, !last.isEmpty { last.removeLast() }
        lines = Array(lines.prefix(maxLines - 1)) + [last + "\u{2026}"]
    }
    let rows = lines.count + 2
    return ErrorCardLayout(top: frame.footerY - rows + 1, bottom: frame.footerY, col: 3,
                           width: width, lines: lines)
}

/// The ANSI for a card: a red border labelled "Error", the wrapped text, and
/// "Esc dismiss" in the bottom border. Every row it covers is cleared first.
func renderErrorCard(_ card: ErrorCardLayout) -> String {
    let edge = ANSICode.red
    let reset = ANSICode.reset
    let inner = card.width - 4
    var out = ""
    for row in card.top...card.bottom {
        out += ANSICode.moveTo(row: row, col: 1) + ANSICode.clearLine
    }
    out += ANSICode.moveTo(row: card.top, col: card.col)
        + "\(edge)\(labelledBorder(width: card.width, label: "Error", left: "\u{256D}", right: "\u{256E}"))\(reset)"
    for (i, text) in card.lines.enumerated() {
        let pad = String(repeating: " ", count: max(0, inner - terminalDisplayWidth(text)))
        out += ANSICode.moveTo(row: card.top + 1 + i, col: card.col)
            + "\(edge)\u{2502}\(reset) \(ANSICode.brightWhite)\(text)\(reset)\(pad) \(edge)\u{2502}\(reset)"
    }
    // The bottom border carries the dismiss key, right-aligned.
    let hint = " Esc dismiss "
    let run = card.width - 2
    let bottom: String
    if run >= terminalDisplayWidth(hint) + 2 {
        let lead = run - terminalDisplayWidth(hint) - 1
        bottom = "\(edge)\u{2570}\(String(repeating: "\u{2500}", count: lead))\(reset)\(ANSICode.dim)\(hint)\(reset)"
            + "\(edge)\u{2500}\u{256F}\(reset)"
    } else {
        bottom = "\(edge)\u{2570}\(String(repeating: "\u{2500}", count: run))\u{256F}\(reset)"
    }
    out += ANSICode.moveTo(row: card.bottom, col: card.col) + bottom
    return out
}

/// Whether `toast` shows as a card in `frame` (it needs one, and there is room).
func toastShowsAsCard(_ toast: StatusToast, frame: ShellFrame) -> Bool {
    toastNeedsErrorCard(toast, footerWidth: shellFooterWidth(frame))
        && errorCardLayout(text: terminalSafeLine(toast.text), frame: frame) != nil
}

/// What the shell draws for a toast in the footer band: the card when the
/// toast needs one and the frame has room, otherwise the one-line toast as
/// before. `card` is the toast the card shows (nil for a one-line toast), and
/// `rows` the rows it covers, for clearing once it goes.
struct ShellToastRender: Equatable {
    let ansi: String
    let card: StatusToast?
    let rows: ClosedRange<Int>?
    /// The card's own cells (its border included), for mouse hits; nil for a
    /// one-line toast.
    var rect: ScreenRect? = nil
}

func renderShellToast(_ toast: StatusToast, frame: ShellFrame) -> ShellToastRender {
    let footerW = shellFooterWidth(frame)
    let text = terminalSafeLine(toast.text)
    if toastNeedsErrorCard(toast, footerWidth: footerW),
       let layout = errorCardLayout(text: text, frame: frame) {
        return ShellToastRender(ansi: renderErrorCard(layout), card: toast, rows: layout.top...layout.bottom,
                                rect: ScreenRect(rowStart: layout.top, rowEnd: layout.bottom,
                                                 colStart: layout.col, colEnd: layout.col + layout.width - 1))
    }
    let color = toast.isError ? ANSICode.red : ANSICode.amber
    let ansi = ANSICode.moveTo(row: frame.footerY, col: 3) + ANSICode.clearLine
        + "\(color)\(truncFooterText(text, to: footerW))\(ANSICode.reset)"
    return ShellToastRender(ansi: ansi, card: nil, rows: nil)
}

/// What a mouse event does while a card is on screen.
enum ErrorCardMouse: Equatable {
    /// Not on the card: the event goes where it always went.
    case notOnCard
    /// On the card but not a click (the wheel): taken, nothing happens.
    case swallow
    /// A click on the card: it goes, as Esc would take it.
    case dismiss
}

/// A click inside the card dismisses it; anything else inside it is taken so
/// it never acts on the rows the card hides. Outside the card, or with no
/// card, the event is not the card's.
func errorCardMouse(_ event: MouseEvent, cardRect: ScreenRect?) -> ErrorCardMouse {
    guard let rect = cardRect, rect.contains(col: event.col, row: event.row) else { return .notOnCard }
    return event.kind == .leftClick ? .dismiss : .swallow
}

/// Esc goes to the card first: while one is on screen it dismisses the card
/// and nothing else sees the key. With no card, Esc keeps whatever it meant
/// before (a scene's back, leaving a search, closing a menu).
func shellEscDismissesCard(key: KeyPress, cardShowing: StatusToast?) -> Bool {
    key == .escape && cardShowing != nil
}
