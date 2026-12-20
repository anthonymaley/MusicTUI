// tools/music/Tests/MusicTests/ErrorCardTests.swift
import XCTest
@testable import music

/// Readable errors: an error too long for the footer line is a wrapped,
/// bordered card that Esc dismisses; everything else is the one-line toast.
final class ErrorCardTests: XCTestCase {

    private let longError = "Couldn't play \u{201C}Andromeda (feat. DRAM)\u{201D}: MusicKit said the item is not "
        + "available in your storefront, and the Companion could not find another version of it in your library."

    private func toast(_ text: String, error: Bool = true) -> StatusToast {
        StatusToast(text: text, isError: error, expiresAt: Date().addingTimeInterval(3))
    }

    /// Plain text written at each screen row.
    private func rows(_ out: String) -> [Int: String] {
        var result: [Int: String] = [:]
        var row: Int? = nil
        for (i, part) in out.components(separatedBy: "\u{1B}[").enumerated() {
            var text = part
            if i > 0, let m = part.range(of: "^[0-9;?]*[A-Za-z]", options: .regularExpression) {
                let code = String(part[m])
                if code.hasSuffix("H") { row = Int(code.dropLast().split(separator: ";").first ?? "") }
                text = String(part[m.upperBound...])
            }
            if let r = row, !text.isEmpty { result[r, default: ""] += text }
        }
        return result
    }

    // MARK: - Short messages stay one line

    func testAShortErrorStaysAOneLineToastAtNarrowAndWideWidths() {
        for width in [40, 120] {
            let frame = shellLayout(width: width, height: 30)
            let r = renderShellToast(toast("Play failed."), frame: frame)
            XCTAssertNil(r.card, "width \(width)")
            XCTAssertNil(r.rows)
            XCTAssertEqual(rows(r.ansi), [frame.footerY: "Play failed."], "width \(width)")
        }
    }

    func testALongNonErrorStatusIsStillCutToTheFooterLine() {
        let frame = shellLayout(width: 40, height: 30)
        let r = renderShellToast(toast(longError, error: false), frame: frame)
        XCTAssertNil(r.card)
        let shown = rows(r.ansi)
        XCTAssertEqual(shown.keys.sorted(), [frame.footerY])
        XCTAssertEqual(shown[frame.footerY], truncFooterText(longError, to: shellFooterWidth(frame)))
    }

    func testAnErrorThatExactlyFitsTheFooterIsNotACard() {
        let frame = shellLayout(width: 40, height: 30)
        let text = String(repeating: "x", count: shellFooterWidth(frame))
        XCTAssertNil(renderShellToast(toast(text), frame: frame).card)
        XCTAssertNotNil(renderShellToast(toast(text + "y"), frame: frame).card)
    }

    // MARK: - Long errors wrap into a card

    func testALongErrorWrapsIntoABorderedCardAt40Columns() {
        let frame = shellLayout(width: 40, height: 30)
        let r = renderShellToast(toast(longError), frame: frame)
        XCTAssertEqual(r.card?.text, longError)
        guard let span = r.rows else { return XCTFail("no card rows") }
        XCTAssertEqual(span.upperBound, frame.footerY, "the card does not end on the footer row")
        XCTAssertLessThanOrEqual(span.count, errorCardMaxRows)
        let shown = rows(r.ansi)
        let boxW = shellFooterWidth(frame)
        let top = shown[span.lowerBound] ?? ""
        XCTAssertTrue(top.hasPrefix("\u{256D}\u{2500} Error \u{2500}"), top)
        XCTAssertTrue(top.hasSuffix("\u{256E}"), top)
        let bottom = shown[span.upperBound] ?? ""
        XCTAssertTrue(bottom.hasPrefix("\u{2570}") && bottom.hasSuffix("\u{256F}"), bottom)
        XCTAssertTrue(bottom.contains("Esc dismiss"), bottom)
        for row in span {
            XCTAssertEqual(terminalDisplayWidth(shown[row] ?? ""), boxW, "row \(row) is not the card's width: \(shown[row] ?? "")")
        }
        // The body lines between the borders.
        let body = (span.lowerBound + 1)..<span.upperBound
        XCTAssertGreaterThan(body.count, 1, "a long error did not wrap")
        for row in body {
            let line = shown[row] ?? ""
            XCTAssertTrue(line.hasPrefix("\u{2502} ") && line.hasSuffix(" \u{2502}"), line)
        }
    }

    func testAWrappedCardKeepsEveryWordWhenItFits() {
        let frame = shellLayout(width: 120, height: 40)
        let text = longError   // ~175 cells: two lines inside a 116-cell card
        guard let layout = errorCardLayout(text: text, frame: frame) else { return XCTFail("no card") }
        XCTAssertGreaterThanOrEqual(layout.lines.count, 2)
        XCTAssertLessThanOrEqual(layout.lines.count, errorCardMaxRows - 2)
        XCTAssertEqual(layout.lines.joined(separator: " "), text, "words were lost in the wrap")
        XCTAssertFalse(layout.lines.last?.hasSuffix("\u{2026}") ?? true)
    }

    func testAnErrorTooLongForTheCardEndsInAnEllipsisAndIsCapped() {
        let frame = shellLayout(width: 40, height: 30)
        let text = Array(repeating: longError, count: 5).joined(separator: " ")
        guard let layout = errorCardLayout(text: text, frame: frame) else { return XCTFail("no card") }
        XCTAssertEqual(layout.bottom - layout.top + 1, errorCardMaxRows)
        XCTAssertTrue(layout.lines.last?.hasSuffix("\u{2026}") ?? false, "\(layout.lines)")
        for line in layout.lines { XCTAssertLessThanOrEqual(terminalDisplayWidth(line), layout.width - 4) }
    }

    func testAtASmallHeightTheCardTakesNoMoreThanHalfTheRows() {
        // Height 12: tabs hidden, body from row 3 to the footer at 12 (10 rows).
        let frame = shellLayout(width: 40, height: 12)
        guard let layout = errorCardLayout(text: longError, frame: frame) else { return XCTFail("no card") }
        let rows = layout.bottom - layout.top + 1
        XCTAssertLessThanOrEqual(rows, (frame.footerY - frame.bodyY + 1) / 2)
        XCTAssertGreaterThanOrEqual(layout.top, frame.bodyY)
        XCTAssertTrue(layout.lines.last?.hasSuffix("\u{2026}") ?? false)
    }

    func testWhereNoCardFitsTheErrorFallsBackToTheOneLineToast() {
        for frame in [shellLayout(width: 40, height: 6), shellLayout(width: 11, height: 30)] {
            let r = renderShellToast(toast(longError), frame: frame)
            XCTAssertNil(r.card, "\(frame.width)x\(frame.height)")
            XCTAssertEqual(rows(r.ansi).keys.sorted(), [frame.footerY])
            XCTAssertFalse(toastShowsAsCard(toast(longError), frame: frame))
        }
    }

    func testALongWordIsSplitAcrossLinesNotLost() {
        let word = String(repeating: "a", count: 25)
        XCTAssertEqual(wrapPlainText("id \(word) end", width: 10), ["id", "aaaaaaaaaa", "aaaaaaaaaa", "aaaaa end"])
        XCTAssertEqual(wrapPlainText("", width: 10), [])
        XCTAssertEqual(wrapPlainText("one two", width: 0), [])
    }

    // MARK: - Esc

    func testEscDismissesOnlyWhileACardIsShowing() {
        let shown = toast(longError)
        XCTAssertTrue(shellEscDismissesCard(key: .escape, cardShowing: shown))
        XCTAssertFalse(shellEscDismissesCard(key: .escape, cardShowing: nil),
                       "with no card Esc must keep its old meaning")
        XCTAssertFalse(shellEscDismissesCard(key: .char("q"), cardShowing: shown))
        XCTAssertFalse(shellEscDismissesCard(key: .enter, cardShowing: shown))
    }

    func testDismissTakesAwayTheCardItWasShownAndNothingNewer() {
        let store = StatusStore()
        let t0 = Date()
        store.post(longError, error: true, now: t0)
        guard let shown = store.currentEntry(now: t0) else { return XCTFail("nothing posted") }
        XCTAssertTrue(store.dismiss(id: shown.id))
        XCTAssertNil(store.current(now: t0))

        store.post(longError, error: true, now: t0)
        guard let old = store.currentEntry(now: t0) else { return XCTFail("nothing posted") }
        store.post("Something newer that the person has not seen yet.", error: true,
                   now: t0.addingTimeInterval(1))
        XCTAssertFalse(store.dismiss(id: old.id), "Esc took away a message drawn after the card")
        XCTAssertEqual(store.current(now: t0.addingTimeInterval(1))?.text,
                       "Something newer that the person has not seen yet.")
    }

    func testDismissingAnOldCardLeavesANewerMessageWithTheSameWords() {
        // Two won't-play messages with the same words are equal as values
        // (neither has an expiry), so only the post id tells them apart.
        let store = StatusStore()
        store.post(longError, error: true, untilStateChange: true)
        guard let old = store.currentEntry() else { return XCTFail("nothing posted") }
        store.post(longError, error: true, untilStateChange: true)   // newer, not yet seen
        guard let newer = store.currentEntry() else { return XCTFail("nothing posted") }
        XCTAssertEqual(old.toast, newer.toast, "the case this guards: the two are equal as values")
        XCTAssertFalse(store.dismiss(id: old.id), "Esc on the old card took away the newer message")
        XCTAssertEqual(store.currentEntry()?.id, newer.id)
        XCTAssertTrue(store.dismiss(id: newer.id))
        XCTAssertNil(store.current())
    }

    func testDismissAlsoClearsALastingWontPlayMessage() {
        let store = StatusStore()
        store.post(longError, error: true, untilStateChange: true)
        guard let shown = store.currentEntry() else { return XCTFail("nothing posted") }
        XCTAssertTrue(store.dismiss(id: shown.id))
        XCTAssertNil(store.current())
    }

    func testACardOutlivesItsTimerUntilDismissedButAOneLineToastStillExpires() {
        let frame = shellLayout(width: 40, height: 30)
        let t0 = Date()
        let store = StatusStore()
        store.post(longError, error: true, ttl: 3, now: t0)
        let later = t0.addingTimeInterval(60)
        let held = store.currentEntry(now: later, holding: { toastShowsAsCard($0, frame: frame) })
        XCTAssertEqual(held?.toast.text, longError, "the card expired before anyone could read it")
        XCTAssertTrue(store.dismiss(id: held!.id))
        XCTAssertNil(store.current(now: later, holding: { toastShowsAsCard($0, frame: frame) }))

        store.post("Play failed.", error: true, ttl: 3, now: t0)
        XCTAssertNil(store.current(now: later, holding: { toastShowsAsCard($0, frame: frame) }),
                     "a one-line toast stopped expiring")
    }

    // MARK: - The mouse on a card

    func testTheCardReportsItsOwnCellsForMouseHits() {
        let frame = shellLayout(width: 60, height: 30)
        let r = renderShellToast(toast(longError), frame: frame)
        guard let rows = r.rows, let rect = r.rect else { return XCTFail("no card") }
        XCTAssertEqual(rect, ScreenRect(rowStart: rows.lowerBound, rowEnd: rows.upperBound,
                                        colStart: 3, colEnd: 3 + shellFooterWidth(frame) - 1))
        XCTAssertNil(renderShellToast(toast("Play failed."), frame: frame).rect, "a one-line toast has no card cells")
    }

    func testAClickInsideTheCardDismissesItAndNothingInsideReachesTheTabBeneath() {
        let frame = shellLayout(width: 60, height: 30)
        let rect = renderShellToast(toast(longError), frame: frame).rect!
        let inside = [(rect.colStart, rect.rowStart), (rect.colEnd, rect.rowEnd),
                      ((rect.colStart + rect.colEnd) / 2, (rect.rowStart + rect.rowEnd) / 2)]
        for (col, row) in inside {
            XCTAssertEqual(errorCardMouse(MouseEvent(kind: .leftClick, col: col, row: row), cardRect: rect), .dismiss)
            XCTAssertEqual(errorCardMouse(MouseEvent(kind: .scrollUp, col: col, row: row), cardRect: rect), .swallow)
            XCTAssertEqual(errorCardMouse(MouseEvent(kind: .scrollDown, col: col, row: row), cardRect: rect), .swallow)
        }
        for (col, row) in [(rect.colStart, rect.rowStart - 1), (rect.colStart - 1, rect.rowEnd),
                           (rect.colEnd + 1, rect.rowStart)] {
            XCTAssertEqual(errorCardMouse(MouseEvent(kind: .leftClick, col: col, row: row), cardRect: rect), .notOnCard,
                           "a click beside the card was taken: \(col),\(row)")
        }
        XCTAssertEqual(errorCardMouse(MouseEvent(kind: .leftClick, col: 10, row: 28), cardRect: nil), .notOnCard)
    }

    // MARK: - Text from outside

    func testControlSequencesInAnErrorNeverReachTheTerminal() {
        let hostile = longError + " \u{1B}]0;pwned\u{07}\u{1B}[2J\u{1B}[31mred\nnext\u{9B}1m"
        for frame in [shellLayout(width: 60, height: 30), shellLayout(width: 40, height: 6)] {
            let r = renderShellToast(toast(hostile), frame: frame)
            let printed = r.ansi.replacingOccurrences(of: "\u{1B}\\[[0-9;]*[A-Za-z]", with: "", options: .regularExpression)
            for bad in ["pwned", "\u{1B}", "\u{07}", "\u{9B}", "\n"] {
                XCTAssertFalse(printed.contains(bad), "\(bad.debugDescription) printed at \(frame.width)x\(frame.height)")
            }
            XCTAssertFalse(r.ansi.contains("\u{1B}[2J"), "a clear-screen from the error text was printed")
        }
        XCTAssertEqual(r(shortHostile: "Play failed.\u{1B}[2J"), "Play failed.")
    }

    private func r(shortHostile text: String) -> String? {
        let frame = shellLayout(width: 60, height: 30)
        return rows(renderShellToast(toast(text), frame: frame).ansi)[frame.footerY]
    }

    // MARK: - Labelled border

    func testALabelledBorderIsAlwaysItsWidthAndKeepsBothCorners() {
        for width in 2...40 {
            let b = labelledBorder(width: width, label: "Virtual DJ", left: "\u{256D}", right: "\u{256E}")
            XCTAssertEqual(terminalDisplayWidth(b), width, "width \(width): \(b)")
            XCTAssertTrue(b.hasPrefix("\u{256D}") && b.hasSuffix("\u{256E}"), "width \(width): \(b)")
        }
        XCTAssertEqual(labelledBorder(width: 20, label: "Virtual DJ", left: "\u{256D}", right: "\u{256E}"),
                       "\u{256D}\u{2500} Virtual DJ \u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{256E}")
        // Too short for the whole label: cut with an ellipsis, never past the corner.
        XCTAssertEqual(labelledBorder(width: 12, label: "Virtual DJ", left: "\u{256D}", right: "\u{256E}"),
                       "\u{256D}\u{2500} Virtu\u{2026} \u{2500}\u{256E}")
    }
}
