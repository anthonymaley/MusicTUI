// tools/music/Tests/MusicTests/CLILibraryConsentTests.swift
//
// R1 on the CLI (plan §1.2): `music play N` / a song link / the catalogue
// fallback consult the planner. Owned: plays, no add. Not owned: exit 7 naming
// --add-to-library, nothing added. --add-to-library: the add, under a consent
// for exactly that song. --listen-on-mac: refused until Phase 2.
import ArgumentParser
import XCTest
@testable import music

private struct FixedMembership: LibraryMembership {
    let status: LibraryMembershipStatus
    func membership(of catalogueIDs: [String]) -> [String: LibraryMembershipStatus] {
        Dictionary(uniqueKeysWithValues: catalogueIDs.map { ($0, status) })
    }
}

final class CLILibraryConsentTests: XCTestCase {

    private let song = CatalogSong(id: "1438633142", title: "Ratio (Edit)", artist: "Floating Points", album: "Ratio")

    private func summary(_ status: LibraryMembershipStatus) -> LibraryMembershipSummary {
        LibraryMembershipSummary(ids: [song.id], statuses: [song.id: status])
    }

    func testTheExitCodeIsSevenAndDistinct() {
        XCTAssertEqual(libraryConsentRequiredExitCode, 7)
        XCTAssertNotEqual(libraryConsentRequiredExitCode, ExitCode.failure.rawValue)
        XCTAssertNotEqual(libraryConsentRequiredExitCode, ExitCode.validationFailure.rawValue)
    }

    func testTheDecisionFollowsThePlannerAndTheFlag() throws {
        XCTAssertEqual(cliCatalogPlayDecision(song: song, surface: .cliPlayIndex, membership: summary(.owned(alias: nil)),
                                              policy: .none, storefront: "us"), .playOwned)

        guard case .refuseNeedsConsent(let request) = cliCatalogPlayDecision(
            song: song, surface: .cliSongLink, membership: summary(.absent), policy: .none, storefront: "us") else {
            return XCTFail("an absent song must refuse")
        }
        XCTAssertEqual(request, .addSongs(title: "Ratio (Edit)", ids: [song.id], addCount: 1, alreadyOwned: 0,
                                          cantCheck: 0, storefront: "us"))

        guard case .addThenPlay(let consent) = cliCatalogPlayDecision(
            song: song, surface: .cliPlayQuery, membership: summary(.absent),
            policy: CLILibraryAddPolicy(addToLibrary: true), storefront: "us") else {
            return XCTFail("--add-to-library must add")
        }
        XCTAssertEqual(consent.origin, .addToLibraryFlag)
        XCTAssertTrue(consent.permits(.addSongs([song.id], storefront: "us")))
        XCTAssertFalse(consent.permits(.addSongs(["other"], storefront: "us")))

        // Unknown membership: refused without the flag (never treated as owned),
        // added only with it.
        guard case .refuseNeedsConsent(let unknown) = cliCatalogPlayDecision(
            song: song, surface: .cliPlayIndex, membership: summary(.cantCheck("x")), policy: .none, storefront: nil)
        else { return XCTFail("unknown must refuse") }
        XCTAssertEqual(unknown.addCount, 0)
        XCTAssertEqual(unknown.cantCheck, 1)

        XCTAssertEqual(cliCatalogPlayDecision(song: song, surface: .cliPlayIndex, membership: summary(.absent),
                                              policy: CLILibraryAddPolicy(listenOnMac: true), storefront: nil),
                       .refuse(macListenArrivesLater))
    }

    func testTheRefusalNamesTheFlagAndTheCounts() {
        let text = cliLibraryConsentRefusal(.addSongs(title: "Kid A", ids: ["1", "2", "3"], addCount: 2, alreadyOwned: 1))
        XCTAssertEqual(text, """
            'Kid A' isn't in your library. Playing it would add 2 songs to your library (1 already there).
            Nothing was added and nothing played.
            To add it to your library and play it, run the same command with --add-to-library.
            """)
        let json = cliLibraryConsentRefusalJSON(.addSongs(title: "X", ids: ["1"]))
        XCTAssertEqual(json["needsLibraryConsent"] as? Bool, true)
        XCTAssertEqual(json["addCount"] as? Int, 1)
        XCTAssertEqual(json["exitCode"] as? Int, 7)
        XCTAssertEqual(json["flag"] as? String, "--add-to-library")
    }

    // MARK: The web-API path, counted by the tripwire

    func testWithoutTheFlagANonLibrarySongExitsSevenAndNothingRuns() {
        let api = RESTAPIBackend(developerToken: "d", userToken: "u", storefront: "us")
        var thrown: Error?
        let (_, calls) = withTripwire { () -> Void in
            let captured = captureStdout {
                _ = try playCatalogSongGated(api: api, backend: AppleScriptBackend(), song: self.song,
                                             surface: .cliPlayIndex, policy: .none,
                                             membership: FixedMembership(status: .absent))
            }
            thrown = captured.error
            XCTAssertTrue(captured.output.contains("--add-to-library"), captured.output)
        }
        XCTAssertEqual((thrown as? ExitCode)?.rawValue, 7)
        XCTAssertEqual(calls, [], "nothing reached AppleScript or the network")
    }

    func testAnOwnedSongPlaysWithNoAdd() {
        let api = RESTAPIBackend(developerToken: "d", userToken: "u", storefront: "us")
        let (_, calls) = withTripwire { () -> Void in
            _ = captureStdout {
                _ = try playCatalogSongGated(api: api, backend: AppleScriptBackend(), song: self.song,
                                             surface: .cliPlayIndex, policy: .none,
                                             membership: FixedMembership(status: .owned(alias: nil)))
            }
        }
        XCTAssertFalse(calls.contains { if case .http(method: "POST", _) = $0 { return true }; return false },
                       "an owned song was added: \(calls)")
        XCTAssertFalse(calls.isEmpty, "the owned row was looked up to play")
    }

    /// An owned song with no add uses a one-read budget (no new row is
    /// coming): one scheduled read and the resolver's final fresh read, one
    /// 0.5 s wait between them, never the add's 20 reads and ~10 s.
    func testWithNoAddTheOwnedRowIsResolvedFromOneReadWithNoWait() {
        let owned = LibraryRowIdentity(persistentID: "ABC", name: "Ratio (Edit)", artist: "Floating Points",
                                       album: "Ratio", cloudStatus: "subscription")
        var reads = 0
        var waits = 0
        let resolution = resolveAddedCatalogRow(title: song.title, artist: song.artist, album: song.album,
                                                idsBefore: ["ABC"], attempts: 1,
                                                readRows: { reads += 1; return [owned] },
                                                wait: { _ in waits += 1 })
        XCTAssertEqual(waits, 1)
        XCTAssertEqual(reads, 2)
        guard case .resolved(_, let viaPreExisting) = resolution else { return XCTFail("\(resolution)") }
        XCTAssertTrue(viaPreExisting)
    }


    // MARK: The Companion path (`music play N` of a SpanDAC catalogue row)

    private func spandacPlay(policy: CLILibraryAddPolicy, owned: Bool) throws
        -> (error: Error?, out: [String], adds: Int, seeded: Int) {
        let lib = FakeAppleLibrary()
        lib.catalogue["1440857999"] = ("Teardrop", "Massive Attack", "Mezzanine")
        if owned { _ = lib.own(catalogueID: "1440857999", name: "Teardrop", artist: "Massive Attack", album: "Mezzanine") }
        let mac = FakeSpanDACMac(library: lib)
        let h = CLIDataRouteHarness(output: .musicApp, data: .accepted, recordSeams: false)
        var env = h.env
        env.cataloguePlay = SpanDACCLICataloguePlay(seams: lib.seams, showPlaying: { _ in },
                                                    library: { _ in mac.client },
                                                    membership: { _ in FixedMembership(status: owned ? .owned(alias: nil) : .absent) })
        try h.env.cache.writeSongs([SongResult(index: 1, title: "Teardrop", artist: "Massive Attack", album: "",
                                               catalogId: "", origin: .bridgeCatalog, bridgeID: "1440857999")])
        var thrown: Error?
        _ = withTripwire {
            do {
                try runPlay(args: ["1"], playlist: nil, album: nil, song: nil, artist: nil, json: false, env: env,
                            musicAppDeps: PlayMusicAppDeps(readSongs: { [] }, resolveIndexed: { _, _ in }),
                            policy: policy)
            } catch { thrown = error }
        }
        return (thrown, h.io.out, mac.ops("slice.libraryAdd").count, lib.allSeeded.count)
    }

    func testCompanionPlayNWithoutTheFlagExitsSevenAndAddsNothing() throws {
        let r = try spandacPlay(policy: .none, owned: false)
        XCTAssertEqual((r.error as? ExitCode)?.rawValue, 7)
        XCTAssertEqual(r.adds, 0, "added without --add-to-library")
        XCTAssertEqual(r.seeded, 0, "played")
        XCTAssertEqual(r.out.last, cliLibraryConsentRefusal(.addSongs(title: "Teardrop", ids: ["1440857999"])))
    }

    func testCompanionPlayNWithTheFlagAddsExactlyThatSong() throws {
        let r = try spandacPlay(policy: CLILibraryAddPolicy(addToLibrary: true), owned: false)
        XCTAssertNil(r.error)
        XCTAssertEqual(r.adds, 1)
        XCTAssertEqual(r.seeded, 1)
    }

    func testCompanionPlayNOfAnOwnedSongPlaysWithNoAddAndNoFlag() throws {
        let r = try spandacPlay(policy: .none, owned: true)
        XCTAssertNil(r.error)
        XCTAssertEqual(r.adds, 0)
        XCTAssertEqual(r.seeded, 1)
    }

    // MARK: --listen-on-mac and the help

    func testListenOnMacIsAcceptedButRefusedBeforeAnythingPlays() throws {
        _ = try Play.parse(["1", "--listen-on-mac"])
        _ = try Play.parse(["1", "--add-to-library"])
        let h = CLIDataRouteHarness(output: .musicApp, data: .accepted, recordSeams: false)
        var thrown: Error?
        let captured = captureStdout {
            _ = withTripwire {
                do {
                    try runPlay(args: ["1"], playlist: nil, album: nil, song: nil, artist: nil, json: false, env: h.env,
                                musicAppDeps: PlayMusicAppDeps(readSongs: { XCTFail("read the cache"); return [] },
                                                               resolveIndexed: { _, _ in XCTFail("played") }),
                                policy: CLILibraryAddPolicy(listenOnMac: true))
                } catch { thrown = error }
            }
        }
        // The dispatcher prints the refusal ONCE and exits 1; never a second
        // "(ArgumentParser.ExitCode error 1.)" line (seen live 2026-12-20).
        XCTAssertEqual(thrown as? ExitCode, .failure)
        XCTAssertFalse(captured.output.contains("ExitCode"), captured.output)
        XCTAssertEqual(macListenArrivesLater,
                       "Listening on this Mac without adding arrives with Companion's next update.")
    }

    func testTheHelpNamesTheFlags() {
        let help = Play.helpMessage().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(help.contains("--add-to-library"), help)
        XCTAssertTrue(help.contains("exit code 7"), help)
        XCTAssertTrue(help.contains("--listen-on-mac"), help)
    }

    func testThePickersPlayKeysNeverAddAndSaySo() {
        XCTAssertTrue(pickerPlayNeedsLibraryLine(title: "X").contains("Nothing was added"))
        XCTAssertTrue(pickerShuffleNeedsLibraryLine(count: 3).contains("would add 3 songs"))
    }
}

final class CLILibraryConsentTitleTests: XCTestCase {
    /// A song link has no name yet: the sentence must not quote the placeholder.
    func testAnUnnamedSongLinkIsNotQuoted() {
        XCTAssertEqual(quotedSongTitle(unnamedSongTitle), "That song")
        XCTAssertEqual(quotedSongTitle("Ratio (Edit)"), "'Ratio (Edit)'")
    }
}
