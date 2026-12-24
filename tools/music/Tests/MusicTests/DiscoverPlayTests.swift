import XCTest
@testable import music

final class DiscoverPlayTests: XCTestCase {
    // MARK: - Play-from-here slicing

    /// "Play from here" is the container from the selected row to its end, so
    /// what plays first IS the selected track.
    func testSliceFromMiddleKeepsSelectedTrackFirst() {
        let ids = ["a", "b", "c", "d", "e"]
        XCTAssertEqual(discoverPlaySlice(catalogIDs: ids, from: 2), ["c", "d", "e"])
    }

    /// Selecting the first row is "play all" by another name.
    func testSliceFromZeroIsTheWholeContainer() {
        let ids = ["a", "b", "c"]
        XCTAssertEqual(discoverPlaySlice(catalogIDs: ids, from: 0), ids)
    }

    /// The last row plays exactly one track and then stops.
    func testSliceFromLastRowIsASingleTrack() {
        let ids = ["a", "b", "c"]
        XCTAssertEqual(discoverPlaySlice(catalogIDs: ids, from: 2), ["c"])
    }

    /// An out-of-range index yields nothing rather than silently starting at
    /// position 1 — playing a DIFFERENT song than the one chosen is the exact
    /// failure the design doc refuses ("report and play nothing").
    func testSliceRefusesAnOutOfRangeIndex() {
        let ids = ["a", "b", "c"]
        XCTAssertEqual(discoverPlaySlice(catalogIDs: ids, from: 3), [])
        XCTAssertEqual(discoverPlaySlice(catalogIDs: ids, from: 99), [])
        XCTAssertEqual(discoverPlaySlice(catalogIDs: ids, from: -1), [])
    }

    /// An empty container has nothing to slice; the caller's non-empty guard
    /// then refuses the play.
    func testSliceOfAnEmptyContainerIsEmpty() {
        XCTAssertEqual(discoverPlaySlice(catalogIDs: [], from: 0), [])
    }
}
