// tools/music/Tests/MusicTests/ConsentFenceSceneTests.swift
//
// Review B3 on the TUI: the prompt's yes is fenced by the play serial as well
// as the two epochs, so a NEWER play on the same output (no output switch, no
// data-source flip) between the prompt and the [A] supersedes the yes. The
// stale [A] then adds nothing and plays nothing, and its replay is refused
// before admission, so it does not supersede the newer play in turn.
import XCTest
@testable import music

final class ConsentFenceSceneTests: XCTestCase {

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
    }

    private let rows: [DiscoverItem] = (1...3).map {
        DiscoverItem(id: "90\($0)", name: "Song \($0)", subtitle: "Artist", url: nil, artworkURL: nil, detail: .song)
    }
    private var album: DiscoverItem {
        DiscoverItem(id: "1440000019", name: "Kid B", subtitle: "Artist", url: nil, artworkURL: nil,
                     detail: .album(trackCount: nil, year: nil, genre: nil))
    }

    private func rig() throws -> Rig {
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
        let queue = wireOptionB(scene)
        let center = AddConsentPromptCenter()
        scene.promptCenter = center
        let read = DiscoverScene.RowsRead(try routing.choose(.discoverFeed, musicApp: { 0 }, source: { _ in 1 }))
        return Rig(scene: scene, routing: routing, status: status, actions: actions, lib: lib, mac: mac,
                   queue: queue, center: center, read: read)
    }

    private func drain(_ actions: ActionRunner) {
        let done = DispatchSemaphore(value: 0)
        actions.enqueueQuiet { done.signal() }
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success, "ActionRunner never drained")
    }

    private func playAlbum(_ r: Rig) {
        r.scene.playCatalogSlice(catalogIDs: rows.map(\.id), containerTitle: "Kid B", trackName: rows[0].name,
                                 read: r.read, copy: discoverAlbumRequest(container: album, rows: rows, selected: 0),
                                 albumTitle: "Kid B", nowRows: DiscoverScene.nowRows(rows, album: "Kid B"))
        drain(r.actions)
    }

    /// Another chosen-music play admitted on the SAME output, with no switch.
    private func aNewerPlay(_ r: Rig) throws {
        let serial = r.routing.playSerial
        let stamp = r.routing.stamp
        try r.routing.perform(.discoverTrackPlay, expecting: nil, origin: .spandacCatalogue,
                              musicApp: { _ in }, source: { _ in }, unaffected: {})
        XCTAssertEqual(r.routing.playSerial, serial + 1, "the newer play was not admitted")
        XCTAssertTrue(r.routing.stamp == stamp, "the newer play switched something")
    }

    func testANewerPlayOnTheSameOutputSupersedesAPendingYes() throws {
        let r = try rig()
        playAlbum(r)
        XCTAssertTrue(r.center.isShowing, "the prompt did not show")

        try aNewerPlay(r)
        let afterNewer = r.routing.playSerial
        r.center.paint().handle(.char("a"))   // answered only once painted (B1)
        drain(r.actions)

        XCTAssertEqual(r.mac.ops("slice.libraryAdd").count, 0, "a superseded yes added songs")
        XCTAssertEqual(r.queue.plays.count, 0, "a superseded yes played")
        XCTAssertEqual(r.routing.playSerial, afterNewer,
                       "the stale replay was admitted, which would supersede the newer play")
        XCTAssertEqual(r.status.current()?.text, anotherPlayAdmittedNothingPlayed)
    }

    /// The control: with nothing in between, the same [A] adds and plays.
    func testWithNothingInBetweenTheYesAddsAndPlays() throws {
        let r = try rig()
        playAlbum(r)
        r.center.paint().handle(.char("a"))   // answered only once painted (B1)
        drain(r.actions)

        XCTAssertEqual(r.mac.ops("slice.libraryAdd").map { $0["ids"] as? [String] ?? [] }, [rows.map(\.id)])
        XCTAssertEqual(r.queue.plays.count, 1)
    }
}
