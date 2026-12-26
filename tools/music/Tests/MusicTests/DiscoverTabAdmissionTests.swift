import XCTest
@testable import music

/// The Discover tab's door. It was a user-token check made before the output
/// mode was ever consulted, so a keyless SpanDAC user was refused before the
/// scene existed - and every scene-level test still passed, because they build
/// the scene directly (Codex S2). It now follows the DATA selection.
final class DiscoverTabAdmissionTests: XCTestCase {

    /// DoD 6: SpanDAC data reads the feed with no keys, so the door is open.
    func testSpanDACDataWithNoUserTokenIsAdmitted() {
        XCTAssertTrue(discoverTabAdmitted(selection: .consistent(data: .spandacMac, output: .source),
                                          hasUserToken: false))
    }

    /// MusicTUI's own data must not change: no sign-in, no tab.
    func testOpenDataWithNoUserTokenIsStillRefused() {
        XCTAssertFalse(discoverTabAdmitted(selection: .consistent(data: .open, output: .musicApp),
                                           hasUserToken: false))
    }

    func testASignedInPersonIsAdmittedWhateverTheData() {
        XCTAssertTrue(discoverTabAdmitted(selection: .consistent(data: .open, output: .musicApp),
                                          hasUserToken: true))
        XCTAssertTrue(discoverTabAdmitted(selection: .consistent(data: .spandacMac, output: .musicApp),
                                          hasUserToken: true))
        XCTAssertTrue(discoverTabAdmitted(selection: .outputBlocked(stored: .source), hasUserToken: true))
    }

    // MARK: - Tab and Shift-Tab pass over a screen that cannot be opened

    private let tabs: [SceneID] = [.nowPlaying, .discover, .library, .playlists, .radio, .speakers]

    func testTabSkipsADiscoverThatCannotBeOpenedInBothDirections() {
        let closed: (SceneID) -> Bool = { $0 != .discover }
        XCTAssertEqual(tabToCycleTo(from: .nowPlaying, step: 1, in: tabs, opens: closed), .library)
        XCTAssertEqual(tabToCycleTo(from: .library, step: -1, in: tabs, opens: closed), .nowPlaying)
    }

    func testTabVisitsEveryScreenAndComesRoundWhenDiscoverOpens() {
        for (step, wanted) in [(1, Array(tabs.dropFirst()) + [tabs[0]]), (-1, Array(tabs.reversed()))] {
            var at = SceneID.nowPlaying
            let visited: [SceneID] = tabs.map { _ in
                at = tabToCycleTo(from: at, step: step, in: tabs, opens: { _ in true }) ?? at
                return at
            }
            XCTAssertEqual(visited, wanted, "step \(step)")
        }
    }

    func testTabStaysWhenNothingElseOpensOrTheScreenIsNotATab() {
        XCTAssertNil(tabToCycleTo(from: .nowPlaying, step: 1, in: tabs, opens: { _ in false }))
        XCTAssertNil(tabToCycleTo(from: .nowPlaying, step: 1, in: [.nowPlaying], opens: { _ in true }))
        XCTAssertNil(tabToCycleTo(from: .queue, step: 1, in: tabs, opens: { _ in true }))
    }

    func testOnlyTabAndShiftTabCycle() {
        XCTAssertEqual(tabStep(.char("\t")), 1)
        XCTAssertEqual(tabStep(.shiftTab), -1)
        XCTAssertNil(tabStep(.char("2")))
        XCTAssertNil(tabStep(.enter))
    }
}
