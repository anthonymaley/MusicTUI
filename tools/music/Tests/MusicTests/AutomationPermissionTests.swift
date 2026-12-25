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
}
