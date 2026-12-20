// tools/music/Tests/MusicTests/OptionBWorkerTests.swift
//
// Review I1: a Discover play's slow part runs outside the routing
// coordinator's lock and off the serial action queue.
//   - Companion's capability and membership reads run after the boundary;
//   - the add and the wait run on the library worker, so a transport action
//     (Pause) queued during a wait runs at once;
//   - a newer play during the wait stops it: nothing more is added and
//     nothing plays; a play admitted during the membership read means no
//     prompt is raised for the stale one;
//   - only the final play goes back on the action queue.
// And review I5 on the scene: a song the container holds twice is queued at
// both places, and the playing line counts places, not distinct songs.
//
// Fakes only: SpanDAC on this Mac is `FakeSpanDACMac`, Music is
// `FakeAppleLibrary`, the clock is gated by the test, the record is in a
// temp directory.
import XCTest
@testable import music

final class OptionBWorkerTests: XCTestCase {

    /// A clock whose sleeps block until the test opens the gate: a wait in
    /// progress, for as long as the test needs one.
    final class GatedArrivalClock {
        private let lock = NSLock()
        private var t = 0.0
        private var open = false
        private var signalled = false
        /// Signalled the first time the wait sleeps.
        let waiting = DispatchSemaphore(value: 0)
        private let gate = DispatchSemaphore(value: 0)

        var clock: LibraryArrivalClock {
            LibraryArrivalClock(now: { [self] in lock.lock(); defer { lock.unlock() }; return t },
                                sleep: { [self] s in
                                    lock.lock()
                                    let first = !signalled && !open
                                    signalled = true
                                    let isOpen = open
                                    lock.unlock()
                                    if first { waiting.signal() }
                                    if !isOpen { _ = gate.wait(timeout: .now() + 10) }
                                    lock.lock(); t += max(s, 0.001); lock.unlock()
                                })
        }

        func release() {
            lock.lock(); open = true; lock.unlock()
            for _ in 0..<4 { gate.signal() }
        }
    }

    private struct Rig {
        let scene: DiscoverScene
        let routing: RoutingCoordinator
        let status: StatusStore
        let actions: ActionRunner
        let lib: FakeAppleLibrary
        let mac: FakeSpanDACMac
        let queue: DiscoverQueueRecorder
        let center: AddConsentPromptCenter
        let read: DiscoverScene.RowsRead
        let clock: GatedArrivalClock
    }

    private let rows: [DiscoverItem] = (1...3).map {
        DiscoverItem(id: "90\($0)", name: "Song \($0)", subtitle: "Artist", url: nil, artworkURL: nil, detail: .song)
    }
    private var album: DiscoverItem {
        DiscoverItem(id: "1440000019", name: "Kid B", subtitle: "Artist", url: nil, artworkURL: nil,
                     detail: .album(trackCount: nil, year: nil, genre: nil))
    }

    private func rig(inline: Bool = false) throws -> Rig {
        let data = SceneDataRig(output: .musicApp, accepted: true)
        let routing = data.coordinator()
        let status = StatusStore()
        let actions = ActionRunner(status: status)
        let lib = FakeAppleLibrary()
        for row in rows { lib.catalogue[row.id] = (row.name, "Artist", "Kid B") }
        let mac = FakeSpanDACMac(library: lib)
        let lifecycle = DiscoverLifecycleCoordinator(seams: DiscoverLifecycleCoordinator.Seams(
            runSweep: { _ in }, create: { _, _ in XCTFail("the web-service create ran") }, readCount: { _ in 0 },
            play: { _ in XCTFail("a container played") }, confirmRead: { _ in "" }, post: { _ in },
            scheduler: DiscoverScheduler(now: { Date() }, deadline: { _ in Date() }, delay: { _ in })))
        lifecycle.completeLaunchSweep(.swept)
        let scene = DiscoverScene(feed: nil, status: status, actions: actions, api: nil,
                                  lifecycle: lifecycle, routing: routing, opener: SceneRecordingOpener())
        scene.cataloguePlayer = SpanDACCataloguePlayer(seams: lib.seams)
        scene.libraryOps = mac.client
        let queue = wireOptionB(scene, inline: inline)
        let clock = GatedArrivalClock()
        scene.arrivalClock = clock.clock
        let center = AddConsentPromptCenter()
        scene.promptCenter = center
        let read = DiscoverScene.RowsRead(try routing.choose(.discoverFeed, musicApp: { 0 }, source: { _ in 1 }))
        return Rig(scene: scene, routing: routing, status: status, actions: actions, lib: lib, mac: mac,
                   queue: queue, center: center, read: read, clock: clock)
    }

    private func drain(_ actions: ActionRunner, _ seconds: Double = 10,
                       file: StaticString = #filePath, line: UInt = #line) {
        let done = DispatchSemaphore(value: 0)
        actions.enqueueQuiet { done.signal() }
        XCTAssertEqual(done.wait(timeout: .now() + seconds), .success, "ActionRunner never drained",
                       file: file, line: line)
    }

    private func playAlbum(_ r: Rig, ids: [String]? = nil) {
        r.scene.playCatalogSlice(catalogIDs: ids ?? rows.map(\.id), containerTitle: "Kid B", trackName: rows[0].name,
                                 read: r.read, copy: discoverAlbumRequest(container: album, rows: rows, selected: 0),
                                 albumTitle: "Kid B", nowRows: DiscoverScene.nowRows(rows, album: "Kid B"))
    }

    /// Another chosen-music play admitted on the SAME output.
    private func aNewerPlay(_ r: Rig) throws {
        try r.routing.perform(.discoverTrackPlay, expecting: nil, origin: .spandacCatalogue,
                              musicApp: { _ in }, source: { _ in }, unaffected: {})
    }

    // MARK: - Off the action queue

    /// A wait in progress does not hold up the action queue: an action queued
    /// while the album's songs are still on their way (Volume, which starts
    /// nothing) runs at once; the album plays once they arrive. (Pause, which
    /// review round 2 I3 makes cancel the autoplay, is below.)
    func testAnActionIsNotBlockedByAPendingWait() throws {
        let r = try rig()
        r.scene.libraryAddConsent = pressesA
        r.lib.aliasVisible = false            // the songs have not appeared yet
        playAlbum(r)
        drain(r.actions)
        XCTAssertEqual(r.clock.waiting.wait(timeout: .now() + 10), .success, "the wait never started")
        XCTAssertEqual(r.mac.ops("slice.libraryAdd").count, 1, "the add went before the wait")

        var ran = false
        r.actions.run("Volume") { ran = true }
        drain(r.actions, 2)
        XCTAssertTrue(ran, "the action was held up behind the wait")
        XCTAssertEqual(r.queue.plays.count, 0, "played before the songs were there")

        r.lib.aliasVisible = true
        r.clock.release()
        r.scene.libraryWorker.waitUntilIdle()
        drain(r.actions)
        XCTAssertEqual(r.queue.plays.count, 1, "the album never played")
        XCTAssertEqual(r.queue.hexes.first, rows.compactMap { r.lib.owned[$0.id] })
    }

    // MARK: - Review round 2, I3: newer transport and queue actions cancel the autoplay

    /// Pause, Skip, an Up Next jump (a "Play" action) or Shuffle pressed during
    /// the wait runs at once AND cancels the album's autoplay: nothing plays
    /// over it when the songs arrive, nothing is added again, the look after it
    /// still records what arrived (read-only reconciliation), and nothing is
    /// said over his action.
    func testATransportOrQueueActionDuringTheWaitCancelsTheAutoplay() throws {
        for label in ["Pause", "Skip", "Play", "Shuffle"] {
            let r = try rig()
            r.scene.libraryAddConsent = pressesA
            r.lib.aliasVisible = false
            playAlbum(r)
            drain(r.actions)
            XCTAssertEqual(r.clock.waiting.wait(timeout: .now() + 10), .success, "\(label): the wait never started")

            var ran = false
            r.actions.run(label) { ran = true }
            drain(r.actions, 2)
            XCTAssertTrue(ran, "\(label) was held up behind the wait")

            let store = try XCTUnwrap(r.scene.pendingAdds)
            XCTAssertEqual(try store.unverifiedSubmittedIDs(), Set(rows.map(\.id)), "\(label): the add is on its way")
            let looksBefore = r.mac.ops("slice.libraryLookup").count
            r.lib.aliasVisible = true
            r.clock.release()
            r.scene.libraryWorker.waitUntilIdle()
            drain(r.actions)

            XCTAssertEqual(r.queue.plays.count, 0, "\(label): the wait played over the person's action")
            XCTAssertEqual(r.mac.ops("slice.libraryAdd").count, 1, "\(label): added again")
            XCTAssertGreaterThan(r.mac.ops("slice.libraryLookup").count, looksBefore,
                                 "\(label): no read-only look after the cancel")
            XCTAssertEqual(try store.unverifiedSubmittedIDs(), [],
                           "\(label): the look after the cancel did not reconcile what arrived")
            XCTAssertNotEqual(r.status.current()?.isError, true, "\(label): \(r.status.current()?.text ?? "")")
        }
    }

    /// An action that starts nothing (Seek) does not cancel it.
    func testAnActionThatStartsNothingKeepsTheAutoplay() throws {
        let r = try rig()
        r.scene.libraryAddConsent = pressesA
        r.lib.aliasVisible = false
        playAlbum(r)
        drain(r.actions)
        XCTAssertEqual(r.clock.waiting.wait(timeout: .now() + 10), .success)
        r.actions.run("Seek") {}
        drain(r.actions, 2)
        r.lib.aliasVisible = true
        r.clock.release()
        r.scene.libraryWorker.waitUntilIdle()
        drain(r.actions)
        XCTAssertEqual(r.queue.plays.count, 1)
    }

    /// An error the job meets after the person moved on is not said over his
    /// action: here Companion refuses the add while he presses Pause.
    func testAnErrorAfterTheJobWasSupersededIsNotPosted() throws {
        let r = try rig()
        r.scene.libraryAddConsent = pressesA
        r.mac.adds = [.refuse("Companion is busy.")]
        let actions = r.actions
        r.mac.onAdd = { _ in actions.run("Pause") {} }
        playAlbum(r)
        drain(r.actions)
        r.scene.libraryWorker.waitUntilIdle()
        drain(r.actions)
        XCTAssertEqual(r.mac.ops("slice.libraryAdd").count, 1)
        XCTAssertEqual(r.queue.plays.count, 0)
        XCTAssertNotEqual(r.status.current()?.isError, true, r.status.current()?.text ?? "")

        // The control: the same refusal with no newer action is said.
        let c = try rig()
        c.scene.libraryAddConsent = pressesA
        c.mac.adds = [.refuse("Companion is busy.")]
        playAlbum(c)
        drain(c.actions)
        c.scene.libraryWorker.waitUntilIdle()
        drain(c.actions)
        XCTAssertEqual(c.status.current()?.isError, true, "the control's refusal was not said")
    }

    /// The mark: work handed off by the running action is superseded only by
    /// actions enqueued after THAT action, not by one that starts nothing.
    func testTheSupersedingMarkIsTheRunningActionsOwn() {
        let actions = ActionRunner(status: StatusStore())
        var mark = -1
        let marked = DispatchSemaphore(value: 0)
        actions.run("Play") { mark = actions.supersedingMark(); marked.signal() }
        XCTAssertEqual(marked.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(actions.isSuperseded(since: mark))
        actions.run("Volume") {}
        drain(actions)
        XCTAssertFalse(actions.isSuperseded(since: mark), "an action that starts nothing superseded it")
        actions.run("Pause") {}
        drain(actions)
        XCTAssertTrue(actions.isSuperseded(since: mark))
    }

    /// A newer play during the wait supersedes it: nothing plays, and no
    /// error is said over the newer play.
    func testANewerPlayDuringTheWaitStopsItAndNothingPlays() throws {
        let r = try rig()
        r.scene.libraryAddConsent = pressesA
        r.lib.aliasVisible = false
        playAlbum(r)
        drain(r.actions)
        XCTAssertEqual(r.clock.waiting.wait(timeout: .now() + 10), .success, "the wait never started")

        try aNewerPlay(r)
        r.lib.aliasVisible = true
        r.clock.release()
        r.scene.libraryWorker.waitUntilIdle()
        drain(r.actions)

        XCTAssertEqual(r.queue.plays.count, 0, "a superseded wait played")
        XCTAssertEqual(r.mac.ops("slice.libraryAdd").count, 1, "added again")
        XCTAssertNotEqual(r.status.current()?.isError, true, r.status.current()?.text ?? "")
    }

    /// A newer Discover play cancels the job before it (one job at a time).
    func testANewerJobCancelsThePreviousOne() {
        let worker = LibraryPlayWorker()
        let started = DispatchSemaphore(value: 0)
        let first = worker.start { job in
            started.signal()
            let deadline = Date().addingTimeInterval(5)
            while !job.isCancelled && Date() < deadline { usleep(1_000) }
        }
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
        var ranSecond = false
        worker.start { _ in ranSecond = true }
        worker.waitUntilIdle()
        XCTAssertTrue(first.isCancelled)
        XCTAssertTrue(ranSecond)
    }

    // MARK: - Outside the coordinator's lock

    /// Wraps the fake Companion's ops to look at where each read runs.
    private final class WatchedOps: SpanDACLibraryAdding {
        let inner: SpanDACLibraryAdding
        let routing: RoutingCoordinator
        private(set) var canAddInsideBoundary: Bool?
        init(_ inner: SpanDACLibraryAdding, routing: RoutingCoordinator) { self.inner = inner; self.routing = routing }
        var canAdd: Bool {
            // Only a thread inside a `perform` branch can take a reservation.
            canAddInsideBoundary = (try? routing.reservationForThisBranch()) != nil
            return inner.canAdd
        }
        func lookup(catalogueIDs: [String]) throws -> [String: String?] { try inner.lookup(catalogueIDs: catalogueIDs) }
        func sendLibraryAdd(catalogueIDs: [String], consent: LibraryAddConsent) throws {
            try inner.sendLibraryAdd(catalogueIDs: catalogueIDs, consent: consent)
        }
        func sendEnsurePlaylist(name: String, catalogueIDs: [String],
                                consent: LibraryAddConsent) throws -> (created: Bool, id: String, alias: String?) {
            try inner.sendEnsurePlaylist(name: name, catalogueIDs: catalogueIDs, consent: consent)
        }
    }

    private final class WatchedMembership: LibraryMembership {
        let routing: RoutingCoordinator
        var duringRead: () -> Void = {}
        private(set) var readInsideBoundary: Bool?
        init(routing: RoutingCoordinator) { self.routing = routing }
        func membership(of catalogueIDs: [String]) -> [String: LibraryMembershipStatus] {
            readInsideBoundary = (try? routing.reservationForThisBranch()) != nil
            duringRead()
            return Dictionary(uniqueKeysWithValues: catalogueIDs.map { ($0, .absent) })
        }
    }

    func testCapabilityAndMembershipAreReadOutsideTheCoordinatorsLock() throws {
        let r = try rig(inline: true)
        let ops = WatchedOps(r.mac.client, routing: r.routing)
        let membership = WatchedMembership(routing: r.routing)
        r.scene.libraryOps = ops
        r.scene.membershipSource = membership
        playAlbum(r)
        drain(r.actions)

        XCTAssertEqual(ops.canAddInsideBoundary, false, "canAdd was read inside the lock")
        XCTAssertEqual(membership.readInsideBoundary, false, "membership was read inside the lock")
        XCTAssertTrue(r.center.isShowing, "the prompt did not show")
    }

    /// A play admitted while membership was being read makes the read stale:
    /// no prompt is raised for it, and nothing is added.
    func testAPlayAdmittedDuringTheMembershipReadRaisesNoPrompt() throws {
        let r = try rig(inline: true)
        let membership = WatchedMembership(routing: r.routing)
        membership.duringRead = { try? self.aNewerPlay(r) }
        r.scene.membershipSource = membership
        playAlbum(r)
        drain(r.actions)

        XCTAssertFalse(r.center.isShowing, "a prompt was raised for a superseded play")
        XCTAssertEqual(r.mac.ops("slice.libraryAdd").count, 0)
        XCTAssertEqual(r.queue.plays.count, 0)
    }

    // MARK: - Repeats (I5)

    /// A song the container holds twice is queued at both of its places, and
    /// added once; the playing line counts places.
    func testARepeatedSongIsQueuedAtBothPlacesAndAddedOnce() throws {
        let r = try rig(inline: true)
        r.scene.libraryAddConsent = pressesA
        r.clock.release()
        let ids = ["901", "902", "901"]
        playAlbum(r, ids: ids)
        drain(r.actions)

        XCTAssertEqual(r.mac.ops("slice.libraryAdd").map { $0["ids"] as? [String] ?? [] }, [["901", "902"]])
        let hex = { (id: String) in r.lib.owned[id]! }
        XCTAssertEqual(r.queue.hexes, [ids.map(hex)], "the repeat was dropped or moved")
        XCTAssertEqual(r.status.current()?.text, "Playing Kid B")
    }

    // MARK: - Review round 2, I5: "Play available" is counted and checked as it plays

    /// [A, B, A] with only A there: the choice counts playback places exactly
    /// as the playing line does, 2 of 3, never 1 of 2.
    func testThePartialChoiceCountsPlaybackPlacesAsThePlayingLineDoes() throws {
        let r = try rig(inline: true)
        r.scene.arrivalClock = FakeArrivalClock().clock
        r.scene.libraryAddConsent = pressesA
        r.lib.catalogue["902"] = nil          // B never arrives
        var asked: [ArrivalPrompt] = []
        r.scene.arrivalChoice = { asked.append($0); return .playAvailable }
        let ids = ["901", "902", "901"]
        playAlbum(r, ids: ids)
        drain(r.actions)

        XCTAssertEqual(asked, [ArrivalPrompt(title: "Kid B", available: 2, total: 3)])
        let a = try XCTUnwrap(r.lib.owned["901"])
        XCTAssertEqual(r.queue.hexes, [[a, a]])
        XCTAssertEqual(r.status.current()?.text, "Playing Kid B (2 of 3 songs)")
    }

    /// The choice is answered after a song it found was removed: that song is
    /// checked again against Music and left out; the rest play.
    func testPlayAvailableChecksTheSongsAgainBeforePlaying() throws {
        let r = try rig(inline: true)
        r.scene.arrivalClock = FakeArrivalClock().clock
        r.scene.libraryAddConsent = pressesA
        r.lib.catalogue["903"] = nil          // never arrives
        let lib = r.lib
        var asked: [ArrivalPrompt] = []
        r.scene.arrivalChoice = { prompt in
            asked.append(prompt)
            lib.remove(catalogueID: "902")    // gone by the time he answers
            return .playAvailable
        }
        playAlbum(r)
        drain(r.actions)

        XCTAssertEqual(asked, [ArrivalPrompt(title: "Kid B", available: 2, total: 3)])
        let a = try XCTUnwrap(r.lib.owned["901"])
        XCTAssertEqual(r.queue.hexes, [[a]], "a song no longer in the library was queued")
        XCTAssertEqual(r.status.current()?.text, "Playing Kid B (1 of 3 songs)")
    }

    /// Every song it found is gone by the answer: nothing plays, and it says so.
    func testPlayAvailableWithEverySongGonePlaysNothing() throws {
        let r = try rig(inline: true)
        r.scene.arrivalClock = FakeArrivalClock().clock
        r.scene.libraryAddConsent = pressesA
        r.lib.catalogue["903"] = nil
        let lib = r.lib
        r.scene.arrivalChoice = { _ in
            lib.remove(catalogueID: "901"); lib.remove(catalogueID: "902")
            return .playAvailable
        }
        playAlbum(r)
        drain(r.actions)

        XCTAssertEqual(r.queue.plays.count, 0)
        XCTAssertEqual(r.status.current()?.text,
                       "None of the songs of 'Kid B' are in your library yet, so nothing played.")
    }

    /// The pure parts: counts by places, and the re-check keeps only songs
    /// still exactly one library track; a check that cannot run throws.
    func testTheCountsAndTheRecheckArePure() throws {
        let plan = LibraryAddPlan(title: "T", orderedIDs: ["a", "b", "a", "c"], owned: [:], toAdd: ["a", "b"],
                                  waiting: [], cantCheck: ["c"])
        XCTAssertTrue(arrivalPromptCounts(plan: plan, found: ["a": "00000000000000A1"]) == (2, 3))
        XCTAssertTrue(arrivalPromptCounts(plan: plan, found: [:]) == (0, 3))

        let found = ["a": "00000000000000A1", "b": "00000000000000a2", "c": "00000000000000A3"]
        let kept = try revalidatedPlayAvailable(found, verify: { hexes in
            XCTAssertEqual(hexes, ["00000000000000A1", "00000000000000A2", "00000000000000A3"])
            return ["00000000000000A1": .present, "00000000000000A2": .ambiguous]
        })
        XCTAssertEqual(kept, ["a": "00000000000000A1"])
        XCTAssertThrowsError(try revalidatedPlayAvailable(found, verify: { _ in throw ActionError(message: "x") }))
        XCTAssertEqual(try revalidatedPlayAvailable([:], verify: { _ in XCTFail("read"); return [:] }), [:])
    }

    // MARK: - D2 on the scene: a record that cannot be kept is said

    /// The record cannot take the add's outcome: the scene says so with the
    /// counts, and nothing plays.
    func testARecordThatCannotTakeTheOutcomeIsSaidOnTheScene() throws {
        let r = try rig(inline: true)
        r.scene.arrivalClock = FakeArrivalClock().clock
        r.scene.libraryAddConsent = pressesA
        let store = try XCTUnwrap(r.scene.pendingAdds)
        r.mac.onAdd = { _ in store.sync = { _ in -1 } }   // the disk stops keeping writes mid-add
        playAlbum(r)
        drain(r.actions)
        XCTAssertEqual(r.queue.plays.count, 0)
        XCTAssertEqual(r.status.current()?.text,
                       libraryAddRecordFailedLine("Kid B", sent: 3, of: 3, why: pendingAddsUnwritable))
        XCTAssertEqual(r.status.current()?.isError, true)
    }
}
