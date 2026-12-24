import XCTest
@testable import music

/// The launch replay's one run and its bounded wait at exit, the container's
/// track-ID read, and how recovery tells him. Fakes only; no script is run.
final class DiscoverLaunchReplayTests: XCTestCase {

    // MARK: At launch and at exit

    func testItReplaysOnceHoweverOftenItIsStarted() {
        var runs = 0
        let replay = DiscoverLaunchReplay(executor: { $0() }, replay: { runs += 1 })
        XCTAssertEqual(runs, 0, "nothing runs before the start")
        replay.start()
        replay.start()
        XCTAssertEqual(runs, 1)
        XCTAssertTrue(replay.waitAtExit())
    }

    func testAnExitWithNoReplayStartedDoesNotWait() {
        let replay = DiscoverLaunchReplay(executor: { _ in XCTFail("ran") }, replay: {})
        XCTAssertTrue(replay.waitAtExit(upTo: 60))
    }

    /// The executor has not run it yet: an exit straight after `start` waits, up to the bound.
    func testAnExitGivesUpAtTheBoundWhileTheReplayIsStillRunning() {
        var held: (() -> Void)?
        let replay = DiscoverLaunchReplay(executor: { held = $0 }, replay: {})
        replay.start()
        XCTAssertFalse(replay.waitAtExit(upTo: 0.05))
        held?()
        XCTAssertTrue(replay.waitAtExit(upTo: 0.05))
        XCTAssertEqual(DiscoverLaunchReplay.exitWait, 2)
    }

    func testAWaitingExitIsWokenWhenTheReplayFinishes() {
        let release = DispatchSemaphore(value: 0)
        let replay = DiscoverLaunchReplay(replay: { release.wait() })
        replay.start()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { release.signal() }
        let start = Date()
        XCTAssertTrue(replay.waitAtExit(upTo: 30))
        XCTAssertLessThan(Date().timeIntervalSince(start), 20, "woken, not timed out")
    }

    // MARK: Reading a container's track IDs

    private let hex = "AAAAAAAAAAAAAAAA"

    func testTheEntryIDScriptOnlyReadsAndNeedsTheContainerAndItsFirstTrack() {
        let script = discoverEntryIDsScript(hex: hex)
        XCTAssertTrue(script.contains(discoverCopyLookupPreamble(hex: hex)))
        XCTAssertTrue(script.contains("if pl is missing value then error"))
        // Outside any `try`: an unreadable name or artist fails the whole read.
        XCTAssertTrue(script.hasSuffix("return idText & rs & (name of t) & rs & (artist of t) & rs & lengthText"))
        for word in ["delete", "make new", "duplicate", "play ", "whose", "tell application", "character id"] {
            XCTAssertFalse(script.contains(word), word)
        }
        XCTAssertTrue(appleScriptAssignedNames(script).isDisjoint(with: discoverAppleScriptReservedNames))
    }

    /// Compiled only, inside the `tell` the backend wraps it in. Never run.
    func testTheEntryIDScriptCompiles() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osacompile")
        p.arguments = ["-o", "/dev/null", "-e",
                       "tell application \"Music\"\n\(discoverEntryIDsScript(hex: hex))\nend tell"]
        let err = Pipe()
        p.standardError = err
        try p.run()
        let data = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, String(decoding: data, as: UTF8.self))
    }

    func testEntryIDsAreReadInOrderAndAnythingUnclearIsUnreadable() {
        let fs = "\u{1F}", rs = "\u{1E}", one = "00000000000000A1", two = "00000000000000B2"
        XCTAssertEqual(parseDiscoverEntryIDs("\(two)\(fs)\(one)\(rs)Song\(rs)Artist\(rs)200000"), [two, one])
        XCTAssertEqual(parseDiscoverEntryIDs("\(one)\(rs)\(rs)\(rs)"), [one], "a length may be missing")
        for bad in [nil, "", one, "\(two)\(fs)\(one)", "\(one)\(rs)Song\(rs)Artist",
                    "\(one)\(rs)a\(rs)b\(rs)1\(rs)2"] as [String?] {
            XCTAssertNil(parseDiscoverEntryIDs(bad), String(describing: bad))
        }
    }

    // MARK: What he is told

    func testARefusalStaysAndProgressIsQuiet() {
        let status = StatusStore()
        let post = discoverToastPoster(status: status)
        post(.refused("No."))
        XCTAssertEqual(status.current()?.text, "No.")
        XCTAssertEqual(status.current()?.isError, true)
        XCTAssertEqual(status.current()?.staysUntilStateChange, true)
        let quiet = StatusStore()
        discoverToastPoster(status: quiet)(.progress("Removed."))
        XCTAssertEqual(quiet.current()?.text, "Removed.")
        XCTAssertEqual(quiet.current()?.isError, false)
    }
}
