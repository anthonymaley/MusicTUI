// tools/music/Tests/MusicTests/OptionBTestSupport.swift
//
// Fakes for Option B's add-and-verify and its plays by identity (worker B).
import Foundation
@testable import music

/// A monotonic clock that moves only when slept on: a wait's deadline passes
/// at once, with no real time spent.
final class FakeArrivalClock {
    private let lock = NSLock()
    private var t = 0.0
    private(set) var sleeps: [Double] = []
    var now: Double { lock.lock(); defer { lock.unlock() }; return t }
    /// Time a read takes (a test's stand-in for a slow Companion or osascript).
    func advance(_ seconds: Double) { lock.lock(); t += seconds; lock.unlock() }
    var clock: LibraryArrivalClock {
        LibraryArrivalClock(now: { [self] in now },
                            sleep: { [self] s in lock.lock(); t += max(s, 0.001); sleeps.append(s); lock.unlock() })
    }
}

/// Records the app-queue plays a Discover scene makes (off the Mac DAC route).
final class DiscoverQueueRecorder {
    private let lock = NSLock()
    private(set) var plays: [(label: String, songs: [DiscoverQueueSong])] = []
    var startsOK = true
    var player: DiscoverQueuePlaying {
        { [self] label, songs in
            lock.lock(); defer { lock.unlock() }
            plays.append((label, songs))
            return startsOK
        }
    }
    var hexes: [[String]] { lock.lock(); defer { lock.unlock() }; return plays.map { $0.songs.map(\.hex) } }
    var labels: [String] { lock.lock(); defer { lock.unlock() }; return plays.map(\.label) }
}
