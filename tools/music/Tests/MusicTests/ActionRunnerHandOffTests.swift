// Review round 3, I1: a wait's final play is handed to the action queue only
// if nothing superseding was pressed since the play's mark, checked in the
// same step as the enqueue.
import XCTest
@testable import music

final class ActionRunnerHandOffTests: XCTestCase {

    func testAPauseBetweenTheWorkersCheckAndTheHandOffStopsTheStalePlay() {
        let runner = ActionRunner(status: StatusStore())
        let mark = runner.supersedingMark()
        // The worker checked (nothing yet); then he pressed Pause.
        var order: [String] = []
        runner.run("Pause") { order.append("pause") }
        let queued = runner.run("Play", unlessSupersededSince: mark) { order.append("stale play") }
        runner.waitUntilIdle()
        XCTAssertFalse(queued, "a stale autoplay was queued after his Pause")
        XCTAssertEqual(order, ["pause"], "the stale play ran over his Pause")
    }

    func testWithNothingPressedTheHandOffPlaysAndALaterPauseStillComesAfterIt() {
        let runner = ActionRunner(status: StatusStore())
        let mark = runner.supersedingMark()
        var order: [String] = []
        XCTAssertTrue(runner.run("Play", unlessSupersededSince: mark) { order.append("play") })
        runner.run("Pause") { order.append("pause") }
        runner.waitUntilIdle()
        XCTAssertEqual(order, ["play", "pause"], "a Pause pressed after the hand-off must apply to the new play")
    }

    func testANonSupersedingActionDoesNotStopTheHandOff() {
        let runner = ActionRunner(status: StatusStore())
        let mark = runner.supersedingMark()
        var ran = false
        runner.run("Volume") {}
        XCTAssertTrue(runner.run("Play", unlessSupersededSince: mark) { ran = true })
        runner.waitUntilIdle()
        XCTAssertTrue(ran)
    }
}
