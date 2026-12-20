// tools/music/Tests/MusicTests/OptionBQueueFidelityTests.swift
//
// Review I5, queue fidelity on the MusicTUI outputs:
//   - the poller's natural-end advance belongs to the queue whose song ended:
//     a queue set since (a new play starting its first song) is never
//     stepped past that first song by a stale end;
//   - on the Mac DAC route each queued song carries its own title, artist
//     and album, so Up Next names every song instead of repeating the label.
//
// Fakes only: a scripted `osascript` in a temp directory, a recorded app
// queue. No Music, no SpanDAC.
import XCTest
@testable import music

final class OptionBQueueFidelityTests: XCTestCase {

    private var dir: String!

    override func setUp() {
        super.setUp()
        dir = NSTemporaryDirectory() + "obqf-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: dir)
        super.tearDown()
    }

    /// A fake `osascript`: the first player read is a song one second from
    /// its end, every later one is stopped; every play script is recorded.
    private func pollingBackend() throws -> (AppleScriptBackend, plays: () -> [String]) {
        let fake = dir + "/osascript"
        let record = dir + "/plays.txt"
        let sh = """
        #!/bin/sh
        s="$2"
        case "$s" in
          *"player state as text"*)
            if [ -f '\(dir!)/seen' ]; then printf 'STOPPED'; else : > '\(dir!)/seen'; printf 'Song 1\\037Artist\\037Album\\037100\\03799\\037playing'; fi ;;
          *"play track"*|*"play item 1 of"*) printf '%s\\n--END--\\n' "$s" >> '\(record)'; printf 'PLAYED' ;;
          *) : ;;
        esac
        """
        try sh.write(toFile: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake)
        return (AppleScriptBackend(executable: fake), {
            ((try? String(contentsOfFile: record, encoding: .utf8)) ?? "")
                .components(separatedBy: "\n--END--\n").filter { !$0.isEmpty }
        })
    }

    private func queue(_ source: String, _ names: [String]) -> AppQueue {
        AppQueue(playlistName: source,
                 tracks: names.enumerated().map {
                     TrackListEntry(index: $0.offset + 1, name: $0.element, artist: "Artist", isCurrent: false)
                 },
                 currentIndex: 1)
    }

    private func poller(_ backend: AppleScriptBackend, _ store: AppQueueStore) -> PlaybackPoller {
        PlaybackPoller(store: NowPlayingStore(), backend: backend, appQueue: store,
                       queueStore: QueueStore(path: dir + "/queue.json"))
    }

    // MARK: - The poller's advance (I5)

    /// The song of the old queue ends after a new play set its queue: the new
    /// queue keeps its first song and nothing is played over it.
    func testAStaleNaturalEndNeverAdvancesAQueueSetSinceTheSongPlayed() throws {
        let (backend, plays) = try pollingBackend()
        let store = AppQueueStore()
        store.set(queue("Mixtape", ["Song 1", "Song 2"]))
        let p = poller(backend, store)

        p.tick()                                                   // Song 1, a second from its end
        store.set(queue("Kid B", ["Everything", "Kid A", "National Anthem"]))   // a new play
        p.tick()                                                   // stopped: the OLD song's end

        XCTAssertEqual(store.read()?.playlistName, "Kid B")
        XCTAssertEqual(store.read()?.currentIndex, 1, "a stale end skipped the new queue's first song")
        XCTAssertEqual(plays(), [], "the poller played over the new play")
        p.cleanupArtFiles()
    }

    /// The control: the same end with the same queue advances, as it ships.
    func testANaturalEndOfTheQueuesOwnSongStillAdvances() throws {
        let (backend, plays) = try pollingBackend()
        let store = AppQueueStore()
        store.set(queue("Mixtape", ["Song 1", "Song 2"]))
        let p = poller(backend, store)

        p.tick(); p.tick()

        XCTAssertEqual(store.read()?.currentIndex, 2)
        XCTAssertEqual(plays().count, 1)
        XCTAssertTrue(plays().first?.contains("play track 2 of playlist \"Mixtape\"") == true, plays().first ?? "")
        p.cleanupArtFiles()
    }

    // MARK: - Review round 2, I1: the fence holds across the blocking read

    /// A new play sets its queue WHILE Music is being read (the read still
    /// describes the old queue's song near its end). That reading is not
    /// evidence for the new queue: its first song is kept, nothing played.
    func testAQueueReplacedDuringThePollKeepsItsFirstSong() throws {
        let (backend, plays) = try pollingBackend()
        let store = AppQueueStore()
        store.set(queue("Mixtape", ["Song 1", "Song 2"]))
        let p = poller(backend, store)
        var replaced = false
        p.onPoll = { outcome in
            // Runs after the blocking read returns and before the poller looks
            // at the queue again: the replacement lands inside the read window.
            if case .active = outcome, !replaced {
                replaced = true
                store.set(self.queue("Kid B", ["Everything", "Kid A", "National Anthem"]))
            }
        }

        p.tick()                                                   // Song 1 near its end; Kid B set mid-read
        p.tick()                                                   // stopped

        XCTAssertTrue(replaced)
        XCTAssertEqual(store.read()?.playlistName, "Kid B")
        XCTAssertEqual(store.read()?.currentIndex, 1, "evidence read across the replacement advanced the new queue")
        XCTAssertEqual(plays(), [], "the poller played over the new play")
        p.cleanupArtFiles()
    }

    /// A Skip (the main loop steps the same queue) after the song was last
    /// seen near its end: the stop that follows is the Skip's, not a natural
    /// end, and the poller does not step a second time.
    func testASkipAfterTheLastReadingIsNotAdvancedAgain() throws {
        let (backend, plays) = try pollingBackend()
        let store = AppQueueStore()
        store.set(queue("Mixtape", ["Song 1", "Song 2", "Song 3"]))
        let p = poller(backend, store)

        p.tick()                                                   // Song 1 near its end
        _ = store.step(1)                                          // the person's Skip
        p.tick()                                                   // stopped between songs

        XCTAssertEqual(store.read()?.currentIndex, 2, "the poller stepped past the Skip's song")
        XCTAssertEqual(plays(), [])
        p.cleanupArtFiles()
    }

    /// The store's conditional step and clear act only on the expected queue
    /// at the expected generation, atomically.
    func testTheConditionalStepAndClearActOnlyOnTheExpectedQueue() {
        let store = AppQueueStore()
        store.set(queue("Mixtape", ["Song 1", "Song 2"]))
        let first = store.snapshotProvenance()

        XCTAssertEqual(store.stepIfMatching(queueID: first.queueID, generation: first.generation + 1, by: 1), .stale)
        XCTAssertEqual(store.stepIfMatching(queueID: first.queueID + 1, generation: first.generation, by: 1), .stale)
        XCTAssertEqual(store.read()?.currentIndex, 1)

        guard case .moved(let pl, let pos, let gen) = store.stepIfMatching(queueID: first.queueID,
                                                                          generation: first.generation, by: 1) else {
            return XCTFail("the expected queue must step")
        }
        XCTAssertEqual([pl, "\(pos)"], ["Mixtape", "2"])
        XCTAssertEqual(gen, store.generation)
        XCTAssertEqual(store.stepIfMatching(queueID: first.queueID, generation: gen, by: 1), .atEnd)
        XCTAssertEqual(store.generation, gen, "a step off the end changes nothing")

        store.set(queue("Kid B", ["Everything"]))
        XCTAssertFalse(store.clearIfMatching(queueID: first.queueID, generation: gen),
                       "the old queue's end cleared the new queue")
        XCTAssertEqual(store.read()?.playlistName, "Kid B")
        let now = store.snapshotProvenance()
        XCTAssertTrue(store.clearIfMatching(queueID: now.queueID, generation: now.generation))
        XCTAssertNil(store.read())
        XCTAssertNotEqual(store.snapshotProvenance().queueID, now.queueID)
    }

    // MARK: - Names on the Mac DAC route (I5)

    private let songs = [
        DiscoverQueueSong(hex: "00000000000000A1", title: "Everything", artist: "Radiohead", album: "Kid A"),
        DiscoverQueueSong(hex: "00000000000000A2", title: "Kid A", artist: "Radiohead", album: "Kid A"),
    ]

    func testTheRouteQueuesEachSongUnderItsOwnTitle() throws {
        let store = AppQueueStore()
        let route = MacRouteSongPlay.tui(backend: AppleScriptBackend(executable: "/usr/bin/true"), appQueue: store)
        XCTAssertEqual(route.playNamed?("Kid A", songs), true)
        XCTAssertEqual(store.read()?.tracks.map(\.name), ["Everything", "Kid A"], "Up Next would repeat the label")
        XCTAssertEqual(store.read()?.tracks.map(\.artist), ["Radiohead", "Radiohead"])
        XCTAssertEqual(store.read()?.tracks.map(\.album), ["Kid A", "Kid A"])
        XCTAssertEqual(store.read()?.tracks.map { persistentIDOfQueueEntry($0.index) }, songs.map(\.hex))
        XCTAssertEqual(store.read()?.displayName, "Kid A")
    }

    func testAPlayOnTheRouteUsesTheNamedPlayWhenTheRouteHasOne() {
        var named: [[String]] = []
        var route = MacRouteSongPlay(isOn: { true }, play: { _, _ in XCTFail("played by identity alone"); return false })
        route.playNamed = { _, s in named.append(s.map(\.title)); return true }
        XCTAssertNil(playVerifiedSongsOnMusicTUI(label: "Kid A", songs: songs, route: route, queue: nil))
        XCTAssertEqual(named, [["Everything", "Kid A"]])

        // The CLI's route has none: identities alone, as before.
        var ids: [[String]] = []
        let cli = MacRouteSongPlay(isOn: { true }, play: { _, i in ids.append(i); return true })
        XCTAssertNil(playVerifiedSongsOnMusicTUI(label: "Kid A", songs: songs, route: cli, queue: nil))
        XCTAssertEqual(ids, [songs.map(\.hex)])
    }
}
