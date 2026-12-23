import XCTest
@testable import music

/// Anthony, 2026-12-23: MusicTUI deletes no playlist because of its NAME.
/// `music playlist cleanup` lists the old Discover ones and asks.
final class DiscoverLeftoverCleanupTests: XCTestCase {
    private let a = DiscoverLeftover(persistentID: "00000000000000A1", songs: 12, isCurrent: false,
                                     name: "__discover__ 6F9619FF-8B86-D011-B42D-00C04FC964FF — Kid A")
    private let b = DiscoverLeftover(persistentID: "00000000000000B2", songs: 1, isCurrent: false,
                                     name: "__discover__ my \"own\" \\ list")
    private let his = DiscoverLeftover(persistentID: "00000000000000C3", songs: 5, isCurrent: false, name: "Road Trip")

    private func listing(_ items: [DiscoverLeftover]) -> String {
        (["ok"] + items.map { [$0.persistentID, "\($0.songs)", $0.isCurrent ? "1" : "0", $0.name]
            .joined(separator: String(asFieldSep)) }).map { $0 + "\u{1E}" }.joined() + "\n"
    }

    private struct Ran { var scripts: [String] = []; var asked: [String] = []; var said: [String] = [] }

    private func cleanup(_ list: String?, answer: String? = nil, interactive: Bool = true,
                         entries: [DiscoverCopyEntry]? = [], deleted: String? = "1:0:0") -> Ran {
        var ran = Ran()
        DiscoverLeftoverCleanup(
            run: { script in
                ran.scripts.append(script)
                return script == discoverLeftoverListScript() ? list : deleted
            },
            journalEntries: { if let entries { return entries }; throw DiscoverCopyJournalError.unreadable },
            interactive: interactive,
            ask: { ran.asked.append($0); return answer },
            say: { ran.said.append($0) })()
        return ran
    }

    // MARK: Nothing is deleted without a yes

    func testOnlyAYesDeletesAndOnlyWhatWasListed() {
        for answer in ["y", "Y", " yes \n"] {
            let r = cleanup(listing([a, b]), answer: answer, deleted: "2:0:0")
            XCTAssertEqual(r.scripts, [discoverLeftoverListScript(), discoverLeftoverDeleteScript([a, b])], answer)
            XCTAssertEqual(r.said.last, "Deleted 2 Discover playlists.")
            XCTAssertTrue(r.said.contains("  \(a.name) (12 songs)"))
            XCTAssertTrue(r.said.contains("  \(b.name) (1 song)"))
        }
        for answer in ["", "n", "no", "yep", "yellow", nil] {
            let r = cleanup(listing([a, b]), answer: answer)
            XCTAssertEqual(r.scripts, [discoverLeftoverListScript()], "\(answer ?? "end of input")")
            XCTAssertEqual(r.said.last, "Kept. No Discover playlists were deleted.")
        }
    }

    func testWithoutATerminalItListsAndNeitherAsksNorDeletes() {
        let r = cleanup(listing([a]), answer: "y", interactive: false)
        XCTAssertEqual(r.asked, [])
        XCTAssertEqual(r.scripts, [discoverLeftoverListScript()])
        XCTAssertTrue(r.said.contains("  \(a.name) (12 songs)"))
        XCTAssertTrue(r.said.last!.hasPrefix("No Discover playlists were deleted."))
    }

    func testNothingFoundSaysNothing() {
        let r = cleanup("ok\u{1E}\n")
        XCTAssertEqual(r.said, [])
        XCTAssertEqual(r.asked, [])
    }

    func testAFailedOrDeferredOrOddReadDeletesNothing() {
        let whole = listing([a, b])
        for list in [nil, "deferred", "", "ok", "ok\u{1E}rubbish\u{1E}", "ok\u{1E}XYZ\u{1F}1\u{1F}0\u{1F}\(a.name)\u{1E}",
                     String(whole.dropLast(6))] {
            let r = cleanup(list, answer: "y")
            XCTAssertEqual(r.scripts.count, 1)
            XCTAssertEqual(r.asked, [])
            XCTAssertEqual(r.said.count, 1)
        }
    }

    // MARK: What is never offered

    func testUnfinishedRecordsKeepTheirPlaylistsAndClosedOnesDoNot() {
        func entry(_ state: DiscoverCopyState, name: String?, hex: String?) -> DiscoverCopyEntry {
            var e = DFHC2Fixture.entry("t", state, hex: hex); e.containerName = name; return e
        }
        for open in [entry(.uncertain, name: a.name, hex: nil), entry(.owned, name: nil, hex: a.persistentID.lowercased())] {
            let r = cleanup(listing([a, b]), answer: "y", entries: [open])
            XCTAssertEqual(r.scripts.last, discoverLeftoverDeleteScript([b]))
            XCTAssertEqual(r.said.first, "Left alone: 1 Discover playlist still in MusicTUI's records.")
        }
        let closed = cleanup(listing([a]), answer: "y", entries: [entry(.closed, name: a.name, hex: a.persistentID)])
        XCTAssertEqual(closed.scripts.last, discoverLeftoverDeleteScript([a]))
    }

    func testUnreadableRecordsDeleteNothing() {
        let r = cleanup(listing([a]), answer: "y", entries: nil)
        XCTAssertEqual(r.scripts.count, 1)
        XCTAssertEqual(r.asked, [])
        XCTAssertTrue(r.said.last!.contains("none of them were deleted"))
    }

    func testThePlayingOneAndAnOrdinaryNameAreNotOffered() {
        let playing = DiscoverLeftover(persistentID: a.persistentID, songs: 12, isCurrent: true, name: a.name)
        let r = cleanup(listing([playing, his]), answer: "y")
        XCTAssertEqual(r.scripts.count, 1)
        XCTAssertEqual(r.asked, [])
        XCTAssertEqual(r.said, ["Left alone: a Discover playlist that is playing or paused."])
    }

    func testANameCannotWriteToHisTerminal() {
        let odd = DiscoverLeftover(persistentID: b.persistentID, songs: 2, isCurrent: false, name: "__discover__ \u{1B}[2Jx")
        XCTAssertFalse(cleanup(listing([odd])).said.joined().contains("\u{1B}"))
    }

    func testTheResultIsWhatWasMeasured() {
        XCTAssertEqual(DiscoverLeftoverCleanup.result("1:0:0", asked: 1), "Deleted 1 Discover playlist.")
        XCTAssertEqual(DiscoverLeftoverCleanup.result("1:1:1", asked: 4),
                       "Deleted 1 Discover playlist. Left 1 that is now playing or paused. 1 still there. "
                       + "1 had already gone or changed name.")
        for raw in [nil, "unknown", "", "2:0", "5:0:0"] {
            XCTAssertTrue(DiscoverLeftoverCleanup.result(raw, asked: 2).hasPrefix("Couldn't tell"), raw ?? "nil")
        }
        XCTAssertTrue(DiscoverLeftoverCleanup.result("deferred", asked: 1).contains("no Discover playlists were deleted"))
    }

    func testANameWithLineBreaksIsReadWhole() {
        let odd = DiscoverLeftover(persistentID: b.persistentID, songs: 2, isCurrent: false, name: "__discover__ one\ntwo\r")
        XCTAssertEqual(parseDiscoverLeftovers(listing([odd, a])), .found([odd, a]))
    }

    // MARK: The scripts

    func testTheListScriptOnlyReads() {
        for word in ["delete", "make ", "duplicate", "add ", "play "] {
            XCTAssertFalse(discoverLeftoverListScript().contains(word), word)
        }
    }

    func testTheDeleteNamesEachPlaylistAndNeverThePrefixOrASong() {
        let script = discoverLeftoverDeleteScript([a, b])
        XCTAssertFalse(script.contains("starts with"))
        XCTAssertFalse(script.contains("track"))
        for line in script.components(separatedBy: "\n") where line.contains("delete ") {
            XCTAssertTrue(line.contains("whose persistent ID is \""), line)
        }
    }

    /// Inside a tell to Music, `character id 31` compiles and then fails at run
    /// time (-1728), which the compile test below cannot see.
    func testNeitherScriptUsesCharacterID() {
        XCTAssertFalse(discoverLeftoverListScript().contains("character id"))
        XCTAssertFalse(discoverLeftoverDeleteScript([a, b]).contains("character id"))
    }

    func testBothScriptsCompile() throws {
        for script in [discoverLeftoverListScript(), discoverLeftoverDeleteScript([a, b])] {
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("leftover-\(UUID().uuidString).scpt")
            defer { try? FileManager.default.removeItem(at: out) }
            let r = try osa("/usr/bin/osacompile", ["-o", out.path, "-e", "tell application \"Music\"\n\(script)\nend tell"])
            XCTAssertEqual(r.status, 0, r.output)
        }
    }

    /// Compiles only; the script that RUNS is in `SweepScriptExecutionTests`.
    private func osa(_ tool: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = arguments
        p.standardOutput = pipe; p.standardError = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    // MARK: Nothing deletes by the name

    /// No source both matches the Discover name prefix and deletes, and the
    /// lifecycle coordinator holds no delete at all.
    func testNoSourceDeletesByTheDiscoverName() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        func code(_ url: URL) throws -> String {
            try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        }
        var matching: [String] = []
        for case let url as URL in FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!
        where url.pathExtension == "swift" {
            let text = try code(url)
            XCTAssertFalse(text.contains("discoverSweepScript"), url.lastPathComponent)
            if text.contains("starts with \\\"\\(discoverPlaylistPrefix)") || text.contains("starts with \"\\(discoverPlaylistPrefix)") {
                matching.append(url.lastPathComponent)
            }
        }
        XCTAssertEqual(matching, ["DiscoverLeftoverCleanup.swift"], "one reader of the name, and it only lists")
        let lifecycle = try code(sources.appendingPathComponent("TUI/DiscoverLifecycle.swift"))
        XCTAssertFalse(lifecycle.contains("delete"))
        XCTAssertFalse(playlistCleanupScript().contains(discoverPlaylistPrefix))
    }

    /// The scripts that play a container by its persistent ID delete nothing.
    func testThePersistentIDScriptsDeleteNothing() {
        let hex = "0000000000000F01"
        for script in discoverPlayScripts(persistentID: hex, disableShuffle: true)
            + [discoverTrackCountScript(persistentID: hex), discoverConfirmationScript(persistentID: hex)] {
            XCTAssertFalse(script.contains("delete"), script)
        }
    }
}
