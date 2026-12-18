// tools/music/Tests/MusicTests/HelpOverlayTests.swift
import XCTest
@testable import music

private struct NoOpStationOpener: Opener {
    func open(_ url: String) throws {}
}

final class HelpOverlayTests: XCTestCase {

    // MARK: - ANSI parsing helpers

    private func stripANSI(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
    }

    /// Parses `\e[row;colH` positioned text runs from an ANSI frame and returns
    /// every (row, col, visibleText) written to the terminal.
    private func parsePositionedRuns(_ ansi: String) -> [(row: Int, col: Int, text: String)] {
        let pattern = "\u{1B}\\[(\\d+);(\\d+)H"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = ansi as NSString
        let matches = regex.matches(in: ansi, range: NSRange(location: 0, length: ns.length))
        var runs: [(Int, Int, String)] = []
        for i in 0..<matches.count {
            let m = matches[i]
            let row = Int(ns.substring(with: m.range(at: 1))) ?? 0
            let col = Int(ns.substring(with: m.range(at: 2))) ?? 0
            let start = m.range.location + m.range.length
            let end = (i + 1 < matches.count) ? matches[i + 1].range.location : ns.length
            let chunk = ns.substring(with: NSRange(location: start, length: max(0, end - start)))
            let visible = stripANSI(chunk)
            if !visible.isEmpty {
                runs.append((row, col, visible))
            }
        }
        return runs
    }

    // MARK: - Global key routing, integrated coordinator & real scene capture

    func testQuestionMarkResolvesToHelpGlobalAction() {
        XCTAssertEqual(resolveGlobalKey(.char("?")), .help)
    }

    func testStepHelpOverlayOpensAndDismissesWithArtInvalidationSignals() {
        var state = HelpOverlayState()
        XCTAssertEqual(stepHelpOverlay(&state, key: .char("a"), sceneCapturing: false, maxScroll: 5), .passthrough)
        XCTAssertFalse(state.isOpen)

        XCTAssertEqual(stepHelpOverlay(&state, key: .char("?"), sceneCapturing: false, maxScroll: 5), .opened)
        XCTAssertTrue(state.isOpen)

        // Swallowed key reports no redraw; scroll key reports redraw.
        XCTAssertEqual(stepHelpOverlay(&state, key: .space, sceneCapturing: false, maxScroll: 5), .handled(needsRender: false))
        XCTAssertEqual(stepHelpOverlay(&state, key: .down, sceneCapturing: false, maxScroll: 5), .handled(needsRender: true))
        XCTAssertEqual(state.scrollOffset, 1)

        // Dismiss returns `.dismissed` (triggering Kitty placement invalidation in Shell).
        XCTAssertEqual(stepHelpOverlay(&state, key: .escape, sceneCapturing: false, maxScroll: 5), .dismissed)
        XCTAssertFalse(state.isOpen)
        XCTAssertEqual(state.scrollOffset, 0)
    }

    func testRealRadioSceneCaptureLetsQuestionMarkThroughToSearchAndAddURL() {
        let storePath = NSTemporaryDirectory() + "stations-\(UUID().uuidString).json"
        let modePath = NSTemporaryDirectory() + "mode-\(UUID().uuidString).json"
        let routing = RoutingCoordinator(store: PlaybackModeStore(path: modePath), surface: .tui,
                                         makeSource: { SourceAppClient() })
        let radio = RadioScene(routing: routing, store: StationStore(path: storePath),
                               catalog: nil, opener: NoOpStationOpener(), kittyEnabled: false)

        // Normal mode: `?` opens help.
        XCTAssertFalse(radio.capturesAllInput)
        var overlay = HelpOverlayState()
        XCTAssertEqual(stepHelpOverlay(&overlay, key: .char("?"), sceneCapturing: radio.capturesAllInput, maxScroll: 0), .opened)
        overlay.close()

        // Search mode (`/`): RadioScene reports capturesAllInput == true; `?` passes through to scene.
        _ = radio.handle(.char("/"))
        XCTAssertTrue(radio.capturesAllInput)
        XCTAssertEqual(stepHelpOverlay(&overlay, key: .char("?"), sceneCapturing: radio.capturesAllInput, maxScroll: 0), .passthrough)
        XCTAssertFalse(overlay.isOpen)

        // Exit search, enter Add URL (`a`): capturesAllInput == true; `?` passes through (URLs contain `?`).
        _ = radio.handle(.escape)
        XCTAssertFalse(radio.capturesAllInput)
        _ = radio.handle(.char("a"))
        XCTAssertTrue(radio.capturesAllInput)
        XCTAssertEqual(stepHelpOverlay(&overlay, key: .char("?"), sceneCapturing: radio.capturesAllInput, maxScroll: 0), .passthrough)
        XCTAssertFalse(overlay.isOpen)
    }

    func testRealLibrarySceneFilterCaptureBlocksHelpOverlay() {
        let modePath = NSTemporaryDirectory() + "mode-\(UUID().uuidString).json"
        let status = StatusStore()
        let routing = RoutingCoordinator(store: PlaybackModeStore(path: modePath), surface: .tui,
                                         makeSource: { SourceAppClient() })
        let sources = LibraryDataSources(
            onAlbums: { _ in true },
            onSongs: { _ in true },
            onArtists: { _ in true },
            onAlbumTracks: { _, _ in [] },
            onArtistAlbums: { _ in [] },
            onAlbumCover: { _ in nil }
        )
        let lib = LibraryScene(backend: AppleScriptBackend(executable: "/usr/bin/true"),
                               routing: routing, sources: sources, appQueue: AppQueueStore(),
                               status: status, actions: ActionRunner(status: status),
                               kittyEnabled: false)
        XCTAssertFalse(lib.capturesAllInput)
        _ = lib.handle(.char("/"))
        XCTAssertTrue(lib.capturesAllInput)

        var overlay = HelpOverlayState()
        XCTAssertEqual(stepHelpOverlay(&overlay, key: .char("?"), sceneCapturing: lib.capturesAllInput, maxScroll: 0), .passthrough)
        XCTAssertFalse(overlay.isOpen)
    }

    // MARK: - Modal state & scroll bounds

    func testOpenAndDismissKeys() {
        for dismissKey in [KeyPress.escape, .char("?"), .char("q")] {
            var state = HelpOverlayState()
            state.open()
            state.scrollOffset = 3

            let action = state.handle(dismissKey, maxScroll: 10)
            XCTAssertEqual(action, .dismiss, "expected \(dismissKey) to dismiss")
            XCTAssertFalse(state.isOpen)
            XCTAssertEqual(state.scrollOffset, 0)
        }
    }

    func testCtrlCQuitsWhileOverlayIsOpen() {
        var state = HelpOverlayState()
        state.open()
        XCTAssertEqual(stepHelpOverlay(&state, key: .ctrlC, sceneCapturing: false, maxScroll: 10), .quit)
    }

    func testScrollBoundsVimPageAndResizeClamping() {
        var state = HelpOverlayState()
        state.open()

        // Negative scroll offset clamps to 0.
        state.scrollOffset = -4
        XCTAssertEqual(state.handle(.up, maxScroll: 5), .none)
        XCTAssertEqual(state.scrollOffset, 0)

        XCTAssertEqual(state.handle(.down, maxScroll: 5), .redraw)
        XCTAssertEqual(state.scrollOffset, 1)
        XCTAssertEqual(state.handle(.char("j"), maxScroll: 5), .redraw)
        XCTAssertEqual(state.scrollOffset, 2)
        XCTAssertEqual(state.handle(.char("G"), maxScroll: 5), .redraw)
        XCTAssertEqual(state.scrollOffset, 5)
        XCTAssertEqual(state.handle(.down, maxScroll: 5), .none)

        // Resize from scrolled (5) to fully visible (maxScroll = 0) clamps offset cleanly.
        XCTAssertEqual(state.handle(.up, maxScroll: 0), .none)
        XCTAssertEqual(state.scrollOffset, 0)

        // PageDown / Ctrl-D and PageUp / Ctrl-U.
        XCTAssertEqual(state.handle(.char("\u{04}"), maxScroll: 5, pageStep: 4), .redraw)
        XCTAssertEqual(state.scrollOffset, 4)
        XCTAssertEqual(state.handle(.pageDown, maxScroll: 5, pageStep: 4), .redraw)
        XCTAssertEqual(state.scrollOffset, 5)
        XCTAssertEqual(state.handle(.pageUp, maxScroll: 5, pageStep: 3), .redraw)
        XCTAssertEqual(state.scrollOffset, 2)
        XCTAssertEqual(state.handle(.char("\u{15}"), maxScroll: 5, pageStep: 4), .redraw)
        XCTAssertEqual(state.scrollOffset, 0)
    }

    // MARK: - Output mode honesty (.musicApp vs .source vs .networkSource)

    func testSourceVsNetworkSourceVsMusicAppHelpContracts() {
        let musicNow = helpSections(for: .nowPlaying, mode: .musicApp)
        let sourceNow = helpSections(for: .nowPlaying, mode: .source)
        let networkNow = helpSections(for: .nowPlaying, mode: .networkSource("iphone-1"))

        // MusicTUI output includes volume, collection shuffle, favorite toggle, Genius, and Quiet.
        XCTAssertTrue(musicNow[1].entries.map(\.key).contains("z"))
        XCTAssertTrue(musicNow[1].entries.map(\.key).contains("+ / -"))
        XCTAssertTrue(musicNow[0].entries.map(\.key).contains("l"))
        XCTAssertTrue(musicNow[0].entries.map(\.key).contains("n / x"))

        // Both Companion outputs omit global z and +/- and describe Quiet as clearing queue + pausing.
        for sections in [sourceNow, networkNow] {
            XCTAssertFalse(sections[1].entries.map(\.key).contains("z"))
            XCTAssertFalse(sections[1].entries.map(\.key).contains("+ / -"))
            let quiet = sections[0].entries.first { $0.key == "n / x" }
            XCTAssertNotNil(quiet)
            XCTAssertTrue(quiet?.action.contains("clear queue and pause") == true)
        }

        // Queue jump is advertised only on `.source`, NOT `.networkSource` (QueueJump.swift:48).
        let sourceEnter = sourceNow[0].entries.first { $0.key == "Enter" }?.action ?? ""
        let networkEnter = networkNow[0].entries.first { $0.key == "Enter" }?.action ?? ""
        XCTAssertTrue(sourceEnter.contains("Jump"))
        XCTAssertFalse(networkEnter.contains("Jump"))

        // Output tab Enter and ←/→ stay honest across MusicTUI vs Companion outputs.
        let musicOutEntries = helpSections(for: .speakers, mode: .musicApp)[0].entries
        let sourceOutEntries = helpSections(for: .speakers, mode: .source)[0].entries
        let netOutEntries = helpSections(for: .speakers, mode: .networkSource("ipad-1"))[0].entries
        let musicOutLR = musicOutEntries.first { $0.key == "\u{2190} / \u{2192}" }?.action ?? ""
        let sourceOutLR = sourceOutEntries.first { $0.key == "\u{2190} / \u{2192}" }?.action ?? ""
        let netOutLR = netOutEntries.first { $0.key == "\u{2190} / \u{2192}" }?.action ?? ""
        XCTAssertTrue(musicOutLR.contains("AirPlay speaker volume"))
        XCTAssertTrue(sourceOutLR.contains("volume is MusicTUI only"))
        XCTAssertTrue(netOutLR.contains("volume is MusicTUI only"))

        let musicOutEnter = musicOutEntries.first { $0.key == "Enter" }?.action ?? ""
        let sourceOutEnter = sourceOutEntries.first { $0.key == "Enter" }?.action ?? ""
        let netOutEnter = netOutEntries.first { $0.key == "Enter" }?.action ?? ""
        XCTAssertTrue(musicOutEnter.contains("Toggle speaker"))
        XCTAssertFalse(sourceOutEnter.contains("Toggle speaker"))
        XCTAssertTrue(sourceOutEnter.contains("Switch to MusicTUI"))
        XCTAssertFalse(netOutEnter.contains("Toggle speaker"))
        XCTAssertTrue(netOutEnter.contains("Switch to MusicTUI"))
    }

    func testLibraryAndPlaylistsEntriesMatchSceneBehavior() {
        let libEntries = helpSections(for: .library, mode: .musicApp)[0].entries
        XCTAssertTrue(libEntries.contains { $0.key == "\u{2190}" && $0.action.contains("ignored while filtering") })
        XCTAssertTrue(libEntries.contains { $0.key == "Esc" && $0.action.contains("clear marks") })
        XCTAssertTrue(libEntries.contains { $0.key == "\u{2192}" && $0.action.contains("never plays") })
        XCTAssertTrue(libEntries.contains { $0.action.contains("10 rows") })

        let plEntries = helpSections(for: .playlists, mode: .musicApp)[0].entries
        XCTAssertTrue(plEntries.contains { $0.key == "\u{2190}" && $0.action.contains("ignored while filtering") })
        XCTAssertTrue(plEntries.contains { $0.key == "Esc" && $0.action.contains("clear marks") })
        XCTAssertTrue(plEntries.contains { $0.key == "\u{2192}" && $0.action.contains("never plays") })
        XCTAssertTrue(plEntries.contains { $0.key == "b" && $0.action.contains("Now Playing") })
        XCTAssertFalse(plEntries.contains { $0.action.lowercased().contains("pin") })
    }

    // MARK: - Geometry, border alignment, narrow overflow & scroll accuracy

    func testStrictClipHelpTextNeverOverflowsIncludingWidthOne() {
        XCTAssertEqual(clipHelpText("Hello world", to: 0), "")
        XCTAssertEqual(clipHelpText("Hello world", to: 1), "H")
        XCTAssertEqual(clipHelpText("Hello world", to: 2), "H\u{2026}")
        XCTAssertEqual(clipHelpText("Hi", to: 5), "Hi")
    }

    func testBorderedModalAlignmentAndBoundsAt80And140Columns() {
        for (w, h) in [(80, 24), (140, 40)] {
            let frame = shellLayout(width: w, height: h)
            let result = renderHelpOverlay(frame: frame, scene: .library, mode: .musicApp, scrollOffset: 0)
            let runs = parsePositionedRuns(result.ansi)
            XCTAssertFalse(runs.isEmpty)

            // Every run stays strictly inside the shell body and within terminal width.
            let bodyRange = frame.bodyY..<(frame.bodyY + frame.bodyHeight)
            for r in runs {
                XCTAssertTrue(bodyRange.contains(r.row), "row \(r.row) outside \(bodyRange) at \(w)x\(h)")
                XCTAssertGreaterThanOrEqual(r.col, 1)
                XCTAssertLessThanOrEqual(r.col - 1 + r.text.count, w,
                                         "overflow at \(w)x\(h) row \(r.row): col=\(r.col) len=\(r.text.count) text='\(r.text)'")
            }

            // Top border, bottom border, and all content rows start at the same column and share exact width.
            let borderCols = Set(runs.map(\.col))
            XCTAssertEqual(borderCols.count, 1, "misaligned modal columns at \(w)x\(h): \(borderCols)")
            let lineWidths = Set(runs.map { $0.text.count })
            XCTAssertEqual(lineWidths.count, 1, "mismatched modal row widths at \(w)x\(h): \(lineWidths)")
            XCTAssertTrue(runs.first!.text.hasPrefix("\u{250C}"))
            XCTAssertTrue(runs.first!.text.hasSuffix("\u{2510}"))
            XCTAssertTrue(runs.last!.text.hasPrefix("\u{2514}"))
            XCTAssertTrue(runs.last!.text.hasSuffix("\u{2518}"))
        }
    }

    func testNarrowAndBoundaryWidthsNeverOverflowOrCrashWithShellChrome() {
        for w in [1, 2, 3, 4, 13, 29, 30, 31, 34, 80, 140] {
            let frame = shellLayout(width: w, height: 14)
            // ShellChrome itself must stay within 1...w even at widths 1-6.
            let chrome = renderShellChrome(frame: frame)
            XCTAssertFalse(chrome.isEmpty)
            for r in parsePositionedRuns(chrome) {
                XCTAssertLessThanOrEqual(r.col - 1 + r.text.count, w,
                                         "chrome overflow at width \(w): col=\(r.col) len=\(r.text.count) text='\(r.text)'")
            }

            let result = renderHelpOverlay(frame: frame, scene: .speakers, mode: .musicApp, scrollOffset: 0)
            let runs = parsePositionedRuns(result.ansi)
            for r in runs {
                XCTAssertLessThanOrEqual(r.col - 1 + r.text.count, w,
                                         "line overflow at width \(w): col=\(r.col) len=\(r.text.count) text='\(r.text)'")
            }
        }

        // Zero-body height (10x3 has bodyHeight == 0) returns cleanly.
        let zeroBody = shellLayout(width: 10, height: 3)
        XCTAssertEqual(zeroBody.bodyHeight, 0)
        let empty = renderHelpOverlay(frame: zeroBody, scene: .speakers, mode: .musicApp, scrollOffset: 0)
        XCTAssertEqual(empty.ansi, "")
        XCTAssertEqual(empty.maxScroll, 0)
    }

    func testExactScrollMaxNegativeOffsetAndBottomRowVisibility() {
        let lines = buildHelpLines(for: .playlists, mode: .musicApp)
        let frame = shellLayout(width: 80, height: 14) // bare tier: bodyHeight = 11, bordered contentRows = 9
        let expectedMax = max(0, lines.count - (frame.bodyHeight - 2))
        XCTAssertGreaterThan(expectedMax, 0)

        let top = renderHelpOverlay(frame: frame, scene: .playlists, mode: .musicApp, scrollOffset: -5)
        XCTAssertEqual(top.maxScroll, expectedMax)
        XCTAssertTrue(stripANSI(top.ansi).contains("PLAYLISTS TAB"))

        let bottom = renderHelpOverlay(frame: frame, scene: .playlists, mode: .musicApp, scrollOffset: 999)
        XCTAssertEqual(bottom.maxScroll, expectedMax)
        XCTAssertTrue(stripANSI(bottom.ansi).contains("Ctrl-C"))
    }

    // MARK: - Footer preservation & capturing suppression

    func testFooterPreservesHelpAndQuitAt80ColumnsWithLongSceneHint() {
        let longHint = "\u{2191}\u{2193} Move   Enter Play here   f Forget   \u{2190}\u{2192} Volume   e EQ"
        let globals = shellFooterGlobals(mode: .musicApp)
        let footer = buildShellFooter(tabCount: 6, sceneHint: longHint, globals: globals,
                                      sceneCapturing: false, maxWidth: 76)
        XCTAssertLessThanOrEqual(footer.count, 76)
        XCTAssertTrue(footer.hasSuffix("? Help  q Quit"), "footer dropped Help/Quit: '\(footer)'")
    }

    func testFooterSuppressesGlobalsHelpAndQuitWhileSceneIsCapturing() {
        let footer = buildShellFooter(tabCount: 6, sceneHint: "type to filter  Enter Apply  Esc Clear",
                                      globals: shellFooterGlobals(mode: .musicApp),
                                      sceneCapturing: true, maxWidth: 76)
        XCTAssertFalse(footer.contains("? Help"))
        XCTAssertFalse(footer.contains("q Quit"))
        XCTAssertFalse(footer.contains("1-6 Tabs"))
        XCTAssertTrue(footer.contains("Ctrl-C Quit"))
        XCTAssertTrue(footer.contains("type to filter"))
    }

    func testHelpFooterShowsPendingToastInsteadOfHidingIt() {
        let toast = StatusToast(text: "Companion licence expired", isError: true, expiresAt: nil)
        let withToast = renderHelpFooterANSI(toast: toast, canScroll: true, maxWidth: 60)
        XCTAssertTrue(stripANSI(withToast).contains("Companion licence expired"))
        XCTAssertTrue(withToast.contains(ANSICode.red))
        XCTAssertFalse(stripANSI(withToast).contains("Esc / ? / q Close"))

        let withoutToast = renderHelpFooterANSI(toast: nil, canScroll: true, maxWidth: 60)
        XCTAssertTrue(stripANSI(withoutToast).contains("Esc / ? / q Close"))
        XCTAssertTrue(stripANSI(withoutToast).contains("Scroll"))
    }
}
