import XCTest
@testable import music

/// What a person sees when macOS refuses this terminal control of Music
/// (-1743). Every script here is a `/bin/sh` stand-in for osascript.
final class AutomationPermissionTests: XCTestCase {
    private let denied = "58:63: execution error: Not authorised to send Apple events to Music. (-1743)"
    private var dir: URL!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("automation-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func backend(stderr: String) throws -> AppleScriptBackend {
        let path = dir.appendingPathComponent("s-\(UUID().uuidString).sh").path
        try "#!/bin/sh\nprintf '%s' '\(stderr)' >&2\nexit 1\n".write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return AppleScriptBackend(executable: path)
    }

    func testARefusalSaysWhereTheSwitchIs() throws {
        XCTAssertThrowsError(try backend(stderr: denied).runBlocking("x")) { error in
            let text = error.localizedDescription
            XCTAssertTrue(text.contains("System Settings > Privacy & Security > Automation"), text)
            XCTAssertTrue(text.contains("control Music"), text)
            XCTAssertFalse(text.contains("-1743"), text)
        }
    }

    func testARefusalInAnotherLanguageIsStillRecognised() {
        XCTAssertNotNil(AutomationPermission.deniedMessage(
            fromAppleScriptError: "Keine Berechtigung zum Senden von Apple-Events an Music. (-1743)"))
    }

    func testARefusalForSystemEventsNamesSystemEvents() throws {
        let text = try XCTUnwrap(AutomationPermission.deniedMessage(
            fromAppleScriptError: "Not authorised to send Apple events to System Events. (-1743)"))
        XCTAssertTrue(text.contains("control System Events"), text)
    }

    func testAnyOtherFailureKeepsItsOwnWords() throws {
        XCTAssertNil(AutomationPermission.deniedMessage(fromAppleScriptError: "Can't get track -1743."))
        XCTAssertThrowsError(try backend(stderr: "boom (-1728)").runBlocking("x")) {
            XCTAssertEqual($0.localizedDescription, "AppleScript error: boom (-1728)")
        }
    }

    func testThePollTellsARefusalFromAStopAndFromAHiccup() throws {
        XCTAssertEqual(pollNowPlaying(backend: try backend(stderr: denied)), .notPermitted)
        XCTAssertEqual(pollNowPlaying(backend: try backend(stderr: "boom (-600)")), .unavailable)
    }

    /// The script's own `try` used to turn the refusal into "STOPPED".
    func testThePollScriptRethrowsTheRefusalBeforeItsOuterTryEnds() throws {
        let clause = try XCTUnwrap(pollNowPlayingScript.range(of: "if errCode is -1743 then error errText number errCode"))
        let end = try XCTUnwrap(pollNowPlayingScript.range(of: "end try", options: .backwards))
        XCTAssertLessThan(clause.lowerBound, end.lowerBound)
    }

    func testTheNowTabShowsTheReasonInsteadOfNothingPlaying() {
        let status = StatusStore()
        let rig = SceneDataRig(output: .musicApp, accepted: false)
        let scene = NowPlayingScene(backend: AppleScriptBackend(executable: "/usr/bin/true"), appQueue: AppQueueStore(),
                                    status: status, actions: ActionRunner(status: status), routing: rig.coordinator())
        for width in [60, 120] {
            let snap = NowPlayingSnapshot(outcome: .notPermitted, history: [], surrounding: [], contextName: "")
            let screen = screenText(scene.render(frame: shellLayout(width: width, height: 30), snapshot: snap),
                                    width: width, height: 30).joined(separator: " ")
                .split(separator: " ").joined(separator: " ")
            XCTAssertTrue(screen.contains(AutomationPermission.deniedMessage()), "\(width): \(screen)")
            XCTAssertFalse(screen.contains("Nothing playing"), "\(width): \(screen)")
        }
    }

    /// The number has to be the error's own code, not a song's name.
    func testANameContainingTheNumberIsNotARefusal() {
        XCTAssertNil(AutomationPermission.deniedMessage(
            fromAppleScriptError: "Can't get track \"Demo (-1743)\". (-1728)"))
        XCTAssertNotNil(AutomationPermission.deniedMessage(fromAppleScriptError: denied + "\n"))
    }

    func testARefusalNamesTheAppThatWasRefused() throws {
        for app in ["Mail", "Messages", "System Events", "Music"] {
            let text = try XCTUnwrap(AutomationPermission.deniedMessage(
                fromAppleScriptError: "execution error: Not authorized to send Apple events to \(app). (-1743)"))
            XCTAssertTrue(text.contains("control \(app)."), text)
        }
        let unknown = try XCTUnwrap(AutomationPermission.deniedMessage(
            fromAppleScriptError: "Keine Berechtigung zum Senden von Apple-Events an Nachrichten. (-1743)"))
        XCTAssertFalse(unknown.contains("Music"), unknown)
        XCTAssertTrue(unknown.contains(AutomationPermission.settingsPath), unknown)
    }

    func testNowSaysWhyInJSONOnlyForARefusal() {
        func json(_ stderr: String) -> String {
            nowPlayingFailureJSON(AppleScriptBackend.ScriptError.executionFailed(stderr))
        }
        XCTAssertEqual(json(denied), #"{"error": "could not read now playing", "reason": "automation_not_permitted"}"#)
        XCTAssertEqual(json("boom (-1728)"), #"{"error": "could not read now playing"}"#)
    }

    func testTheNowScriptRethrowsTheRefusalInsideItsRetry() throws {
        let script = nowPlayingScript(stateGuard: "")
        let clause = try XCTUnwrap(script.range(of: "if errCode is -1743 then error errText number errCode"))
        let retry = try XCTUnwrap(script.range(of: "delay 0.3"))
        XCTAssertLessThan(clause.lowerBound, retry.lowerBound)
    }

    private func nowScene() -> NowPlayingScene {
        let status = StatusStore()
        return NowPlayingScene(backend: AppleScriptBackend(executable: "/usr/bin/true"), appQueue: AppQueueStore(),
                               status: status, actions: ActionRunner(status: status),
                               routing: SceneDataRig(output: .musicApp, accepted: false).coordinator())
    }

    /// A queue that had just ended leaves its "what next" menu in the snapshot.
    func testTheReasonIsNotHiddenBehindTheQueueEndMenu() {
        let scene = nowScene()
        let snap = NowPlayingSnapshot(outcome: .notPermitted, history: [], surrounding: [], contextName: "",
                                      queueEnded: true, endedSource: .playlist("Mixtape"), endedTrack: "Song 1")
        scene.tick(snapshot: snap)
        XCTAssertFalse(scene.capturesAllInput)
        let screen = screenText(scene.render(frame: shellLayout(width: 120, height: 30), snapshot: snap),
                                width: 120, height: 30).joined(separator: " ")
        XCTAssertTrue(screen.contains("isn't letting this terminal control Music"), screen)
    }

    func testAVeryShortWindowDoesNotCrash() {
        let snap = NowPlayingSnapshot(outcome: .notPermitted, history: [], surrounding: [], contextName: "")
        for height in 1...8 {
            _ = nowScene().render(frame: shellLayout(width: 60, height: height), snapshot: snap)
        }
    }

    func testASavedQueueSurvivesALaunchWithoutPermission() throws {
        let store = QueueStore(path: dir.appendingPathComponent("queue.json").path)
        let queue = AppQueue(playlistName: "Mixtape",
                             tracks: [TrackListEntry(index: 1, name: "Song 1", artist: "Artist", isCurrent: false)],
                             currentIndex: 1)
        try store.save(PersistedQueue(queue: queue, anchorPersistentID: nil, anchorName: "Song 1", anchorArtist: "Artist"))
        restoreQueueOnLaunch(queueStore: store, appQueue: AppQueueStore(),
                             backend: AppleScriptBackend(executable: "/usr/bin/true"), poll: { .notPermitted })
        XCTAssertNotNil(store.load())
    }

    /// Song 1 near its end, then refused, then allowed again with Music
    /// stopped: nobody saw the song end, so nothing may start by itself.
    func testPermissionComingBackToAStoppedPlayerStartsNothing() throws {
        let path = dir.appendingPathComponent("osascript").path, base = dir.path
        try """
        #!/bin/sh
        case "$2" in
          *"player state as text"*)
            echo x >> '\(base)/reads'
            case $(wc -l < '\(base)/reads' | tr -d ' ') in
              1) printf 'Song 1\\037Artist\\037Album\\037100\\03799\\037playing' ;;
              2) printf 'Not authorized to send Apple events to Music. (-1743)' >&2; exit 1 ;;
              *) printf 'STOPPED' ;;
            esac ;;
          *"play track"*|*"play item 1 of"*) echo play >> '\(base)/plays'; printf 'PLAYED' ;;
        esac
        """.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        let queue = AppQueueStore()
        queue.set(AppQueue(playlistName: "Mixtape", tracks: ["Song 1", "Song 2"].enumerated().map {
            TrackListEntry(index: $0.offset + 1, name: $0.element, artist: "Artist", isCurrent: false)
        }, currentIndex: 1))
        let shown = NowPlayingStore()
        let poller = PlaybackPoller(store: shown, backend: AppleScriptBackend(executable: path), appQueue: queue,
                                    queueStore: QueueStore(path: dir.appendingPathComponent("q.json").path))
        defer { poller.cleanupArtFiles() }

        poller.tick(); poller.tick()
        XCTAssertEqual(shown.read().outcome, .notPermitted)
        poller.tick()

        XCTAssertFalse(FileManager.default.fileExists(atPath: base + "/plays"), "a song started by itself")
        XCTAssertEqual(queue.read()?.currentIndex, 1)
    }
}
