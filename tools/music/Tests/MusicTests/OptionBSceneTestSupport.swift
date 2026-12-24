// tools/music/Tests/MusicTests/OptionBSceneTestSupport.swift
//
// Wiring a Discover scene for an Option B play under test (worker B).
import Foundation
@testable import music

/// Wires a Discover scene for an Option B play under test: an app-queue
/// recorder, a fake clock, and a write-ahead record in a temp directory. The
/// add, the wait and the play run INLINE on the action queue (`inline`), so a
/// test that drains the action queue sees the whole play; the tests of the
/// background worker itself (review I1) pass `inline: false`.
@discardableResult
func wireOptionB(_ scene: DiscoverScene, clock: FakeArrivalClock = FakeArrivalClock(),
                 queue: DiscoverQueueRecorder = DiscoverQueueRecorder(),
                 inline: Bool = true) -> DiscoverQueueRecorder {
    scene.libraryWorker = LibraryPlayWorker(inline: inline)
    scene.queuePlayer = queue.player
    scene.arrivalClock = clock.clock
    scene.pendingAdds = PendingLibraryAddsStore(path: NSTemporaryDirectory() + "pending-adds-\(UUID().uuidString).json")
    scene.promptOutputName = { $0 ? "SSL 2+" : "Kitchen + Office" }
    return queue
}
