// tools/music/Tests/MusicTests/OptionBSceneTestSupport.swift
//
// Wiring a Discover scene for an Option B play under test (worker B).
import Foundation
@testable import music

/// Wires a Discover scene for an Option B play under test: an app-queue
/// recorder, a fake clock, and a write-ahead record in a temp directory.
@discardableResult
func wireOptionB(_ scene: DiscoverScene, clock: FakeArrivalClock = FakeArrivalClock(),
                 queue: DiscoverQueueRecorder = DiscoverQueueRecorder()) -> DiscoverQueueRecorder {
    scene.queuePlayer = queue.player
    scene.arrivalClock = clock.clock
    scene.pendingAdds = PendingLibraryAddsStore(path: NSTemporaryDirectory() + "pending-adds-\(UUID().uuidString).json")
    scene.promptOutputName = { $0 ? "SSL 2+" : "Kitchen + Office" }
    return queue
}
