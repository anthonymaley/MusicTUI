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
        guard let shown = store.current(now: t0) else { return XCTFail("nothing posted") }
        XCTAssertTrue(store.dismiss(shown))
        XCTAssertNil(store.current(now: t0))

        store.post(longError, error: true, now: t0)
        guard let old = store.current(now: t0) else { return XCTFail("nothing posted") }
        store.post("Something newer that the person has not seen yet.", error: true,
                   now: t0.addingTimeInterval(1))
        XCTAssertFalse(store.dismiss(old), "Esc took away a message drawn after the card")
        XCTAssertEqual(store.current(now: t0.addingTimeInterval(1))?.text,
                       "Something newer that the person has not seen yet.")
    }

    func testDismissAlsoClearsALastingWontPlayMessage() {
        let store = StatusStore()
        store.post(longError, error: true, untilStateChange: true)
        guard let shown = store.current() else { return XCTFail("nothing posted") }
        XCTAssertTrue(store.dismiss(shown))
        XCTAssertNil(store.current())
    }

    func testACardOutlivesItsTimerUntilDismissedButAOneLineToastStillExpires() {
        let frame = shellLayout(width: 40, height: 30)
        let t0 = Date()
        let store = StatusStore()
        store.post(longError, error: true, ttl: 3, now: t0)
        let later = t0.addingTimeInterval(60)
        let held = store.current(now: later, holding: { toastShowsAsCard($0, frame: frame) })
        XCTAssertEqual(held?.text, longError, "the card expired before anyone could read it")
        XCTAssertTrue(store.dismiss(held!))
        XCTAssertNil(store.current(now: later, holding: { toastShowsAsCard($0, frame: frame) }))

        store.post("Play failed.", error: true, ttl: 3, now: t0)
        XCTAssertNil(store.current(now: later, holding: { toastShowsAsCard($0, frame: frame) }),
                     "a one-line toast stopped expiring")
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
