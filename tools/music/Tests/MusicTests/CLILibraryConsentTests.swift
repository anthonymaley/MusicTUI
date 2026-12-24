// tools/music/Tests/MusicTests/CLILibraryConsentTests.swift
//
// R1 on the CLI (plan §1.2): `music play N` / a song link / the catalogue
// fallback consult the planner. Owned: plays, no add. Not owned: exit 7 naming
// --add-to-library, nothing added. --add-to-library: the add, under a consent
// for exactly that song. --listen-on-mac (Phase 2) starts a listening session
// instead (ListenIntegrationTests).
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

        // Unknown membership: refused without the flag (never treated as owned)
        // AND with it (review B2): a play adds only a song confirmed absent.
        for status in [LibraryMembershipStatus.cantCheck("x"), .ownedUnresolved, .ambiguous] {
            for policy in [CLILibraryAddPolicy.none, CLILibraryAddPolicy(addToLibrary: true)] {
                guard case .refuseNeedsConsent(let unknown) = cliCatalogPlayDecision(
                    song: song, surface: .cliPlayIndex, membership: summary(status), policy: policy, storefront: nil)
                else { return XCTFail("\(status) with \(policy) must refuse") }
                XCTAssertEqual(unknown.addCount, 0)
                XCTAssertEqual(unknown.cantCheck, 1)
                XCTAssertEqual(cliLibraryConsentRetry(unknown), "music add --id \(song.id)")
            }
        }

        // The catalogue-play decision never listens: with no Companion state it
        // is refused (`runPlayListenOnMac` starts a session before this).
        XCTAssertEqual(cliCatalogPlayDecision(song: song, surface: .cliPlayIndex, membership: summary(.absent),
                                              policy: CLILibraryAddPolicy(listenOnMac: true), storefront: nil),
                       .refuse(listenNeedsCompanion))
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

    /// Review I6: a one-song refusal names the song's own id and a retry bound
    /// to it (its song link), so a result cache that changed before the retry
    /// cannot make `--add-to-library` add a different song.
    func testAOneSongRefusalBindsItsRetryToThatExactSong() throws {
        let request = LibraryAddConsentRequest.addSongs(title: "Ratio (Edit)", ids: [song.id], addCount: 1,
                                                        storefront: "ie")
        let link = "https://music.apple.com/ie/song/\(song.id)"
        XCTAssertEqual(cliSongLink(catalogueID: song.id, storefront: "ie"), link)
        XCTAssertEqual(appleMusicSongID(from: link), song.id, "music play reads the link back to the same id")
        XCTAssertEqual(appleMusicSongID(from: cliSongLink(catalogueID: song.id, storefront: nil)), song.id)
        XCTAssertEqual(cliSongLink(catalogueID: "1", storefront: "x/y"), "https://music.apple.com/us/song/1",
                       "a storefront that is not two letters is not put in the link")
        XCTAssertEqual(cliLibraryConsentRefusal(request), """
            'Ratio (Edit)' isn't in your library. Playing it would add 1 song to your library (0 already there).
            Nothing was added and nothing played.
            To add it to your library and play it, run: music play "\(link)" --add-to-library
            """)
        let json = cliLibraryConsentRefusalJSON(request)
        XCTAssertEqual(json["catalogueID"] as? String, song.id)
        XCTAssertEqual(json["songLink"] as? String, link)
        XCTAssertEqual(json["retry"] as? String, "music play \"\(link)\" --add-to-library")
        XCTAssertEqual(json["membershipConfirmed"] as? Bool, true)

        // The retry parses as a play of exactly that song with the flag.
        let retry = try Play.parse([link, "--add-to-library"])
        XCTAssertEqual(retry.args, [link])
        XCTAssertTrue(retry.addToLibrary)
    }

    /// Review B2: a song whose membership could not be proven is never added
    /// by a play; the refusal says so and names the explicit `music add`.
    func testAnUncheckableRefusalNamesMusicAddNotTheFlag() {
        let request = LibraryAddConsentRequest.addSongs(title: "Ratio (Edit)", ids: [song.id], addCount: 0,
                                                        cantCheck: 1, storefront: "us")
        let link = "https://music.apple.com/us/song/\(song.id)"
        let text = cliLibraryConsentRefusal(request)
        XCTAssertEqual(text, """
            MusicTUI couldn't check whether 'Ratio (Edit)' is in your library, so it won't add it to play it.
            Nothing was added and nothing played.
            To add it to your library yourself, run: music add --id \(song.id)
            Then play it with: music play "\(link)"
            """)
        XCTAssertFalse(text.contains("--add-to-library"), text)
        let json = cliLibraryConsentRefusalJSON(request)
        XCTAssertTrue(json["flag"] is NSNull, "the flag cannot help")
        XCTAssertEqual(json["membershipConfirmed"] as? Bool, false)
        XCTAssertEqual(json["retry"] as? String, "music add --id \(song.id)")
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

    // MARK: Review round 2, B2: catalogue song ids are validated

    /// A song whose id is not a catalogue song id is refused before any
    /// consent is minted, whatever membership says and whatever the flags.
    func testAMalformedSongIDIsRefusedAndNeverMintsAConsent() {
        for id in ["", "abc", "1/2", "i.123", "1440857781?relate=library", String(repeating: "1", count: 19)] {
            let bad = CatalogSong(id: id, title: "X", artist: "Y", album: "Z")
            for policy in [CLILibraryAddPolicy.none, CLILibraryAddPolicy(addToLibrary: true)] {
                let decision = cliCatalogPlayDecision(
                    song: bad, surface: .cliSongLink,
                    membership: LibraryMembershipSummary(ids: [id], statuses: [id: .absent]),
                    policy: policy, storefront: "us")
                XCTAssertEqual(decision, .refuse(malformedCatalogueSongRefusal), "\(id) \(policy)")
            }
        }
    }

    /// A refusal for a request whose one id is malformed prints no link and
    /// no retry built from it.
    func testARefusalNeverFormatsAMalformedIDIntoARetry() {
        for id in ["abc", "1\"; rm -rf ~; \"", "1 --add-to-library"] {
            let request = LibraryAddConsentRequest.addSongs(title: "X", ids: [id], addCount: 1, storefront: "us")
            XCTAssertNil(cliLibraryConsentRetry(request), id)
            let text = cliLibraryConsentRefusal(request)
            XCTAssertFalse(text.contains(id), text)
            XCTAssertFalse(text.contains("music.apple.com"), text)
            let json = cliLibraryConsentRefusalJSON(request)
            XCTAssertNil(json["catalogueID"]); XCTAssertNil(json["songLink"]); XCTAssertNil(json["retry"])
        }
    }

    /// `RESTAPIBackend.song(id:)` sends nothing for a malformed id.
    func testTheWebAPISongReadRefusesAMalformedIDBeforeAnyRequest() {
        let api = RESTAPIBackend(developerToken: "d", userToken: "u", storefront: "us")
        for id in ["abc", "1/../../me/library", "1?x=1", ""] {
            var thrown: Error?
            let (_, calls) = withTripwire { () -> Void in
                do { _ = try syncRun { try await api.song(id: id) } } catch { thrown = error }
            }
            XCTAssertEqual(calls, [], id)
            XCTAssertEqual(thrown as? CatalogueSongIDError, .malformed(id), id)
        }
    }

    /// The song read's answer must be exactly the song asked for: another id,
    /// several songs, a malformed id or another type is refused, never the
    /// first one guessed at.
    func testTheWebAPISongAnswerMustBeTheSongAskedFor() throws {
        func answer(_ json: String) throws -> CatalogSong {
            try catalogSongAnswer(requestedID: "1438633142", data: Data(json.utf8))
        }
        let good = try answer(#"{"data":[{"id":"1438633142","type":"songs","attributes":{"name":"Ratio (Edit)","artistName":"Floating Points","albumName":"Ratio"}}]}"#)
        XCTAssertEqual([good.id, good.title, good.artist, good.album], [song.id, song.title, song.artist, song.album])
        let mismatches = [
            #"{"data":[{"id":"1438633143","type":"songs","attributes":{"name":"Other"}}]}"#,
            #"{"data":[{"id":"1438633142","type":"songs"},{"id":"1438633143","type":"songs"}]}"#,
            #"{"data":[{"type":"songs","attributes":{"name":"No id"}}]}"#,
            #"{"data":[{"id":"1438633142","type":"albums"}]}"#,
            #"{"data":[{"id":1438633142,"type":"songs"}]}"#]
        for json in mismatches {
            XCTAssertThrowsError(try answer(json), json) {
                guard case CatalogueSongIDError.mismatched(let requested, _) = $0 else {
                    return XCTFail("\(json): \($0)")
                }
                XCTAssertEqual(requested, "1438633142")
            }
        }
        XCTAssertThrowsError(try answer(#"{"data":[]}"#)) { XCTAssertTrue($0 is APIError) }
    }

    /// The Companion path refuses a malformed cached id before any read,
    /// add or play.
    func testCompanionPlayOfAMalformedIDReadsAndAddsNothing() throws {
        let lib = FakeAppleLibrary()
        let mac = FakeSpanDACMac(library: lib)
        let h = CLIDataRouteHarness(output: .musicApp, data: .accepted, recordSeams: false)
        var env = h.env
        var membershipReads = 0
        env.cataloguePlay = SpanDACCLICataloguePlay(seams: lib.seams, showPlaying: { _ in XCTFail("played") },
                                                    library: { _ in mac.client },
                                                    membership: { _ in membershipReads += 1
                                                        return FixedMembership(status: .absent) })
        try h.env.cache.writeSongs([SongResult(index: 1, title: "Teardrop", artist: "Massive Attack", album: "",
                                               catalogId: "", origin: .bridgeCatalog, bridgeID: "i.abc")])
        var thrown: Error?
        let (_, calls) = withTripwire {
            do {
                try runPlay(args: ["1"], playlist: nil, album: nil, song: nil, artist: nil, json: false, env: env,
                            musicAppDeps: PlayMusicAppDeps(readSongs: { [] }, resolveIndexed: { _, _ in }),
                            policy: CLILibraryAddPolicy(addToLibrary: true))
            } catch { thrown = error }
        }
        XCTAssertEqual(calls, [])
        XCTAssertEqual(membershipReads, 0)
        XCTAssertEqual(mac.ops("slice.libraryAdd").count, 0)
        XCTAssertEqual(mac.ops("slice.libraryLookup").count, 0)
        XCTAssertNotNil(thrown)
    }

    /// Review B2 on the web-API path: --add-to-library on a song whose
    /// membership could not be read refuses (exit 7) and nothing runs.
    func testWithTheFlagAnUncheckableSongExitsSevenAndNothingRuns() {
        let api = RESTAPIBackend(developerToken: "d", userToken: "u", storefront: "us")
        for status in [LibraryMembershipStatus.cantCheck("offline"), .ownedUnresolved, .ambiguous] {
            var thrown: Error?
            let (_, calls) = withTripwire { () -> Void in
                let captured = captureStdout {
                    _ = try playCatalogSongGated(api: api, backend: AppleScriptBackend(), song: self.song,
                                                 surface: .cliPlayIndex, policy: CLILibraryAddPolicy(addToLibrary: true),
                                                 membership: FixedMembership(status: status))
                }
                thrown = captured.error
                XCTAssertTrue(captured.output.contains("music add --id \(self.song.id)"), captured.output)
            }
            XCTAssertEqual((thrown as? ExitCode)?.rawValue, 7, "\(status)")
            XCTAssertEqual(calls, [], "\(status): something reached AppleScript or the network")
        }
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

    private func spandacPlay(policy: CLILibraryAddPolicy, owned: Bool,
                             membership status: LibraryMembershipStatus? = nil) throws
        -> (error: Error?, out: [String], adds: Int, seeded: Int) {
        let lib = FakeAppleLibrary()
        lib.catalogue["1440857999"] = ("Teardrop", "Massive Attack", "Mezzanine")
        if owned { _ = lib.own(catalogueID: "1440857999", name: "Teardrop", artist: "Massive Attack", album: "Mezzanine") }
        let mac = FakeSpanDACMac(library: lib)
        let h = CLIDataRouteHarness(output: .musicApp, data: .accepted, recordSeams: false)
        var env = h.env
        env.cataloguePlay = SpanDACCLICataloguePlay(seams: lib.seams, showPlaying: { _ in },
                                                    library: { _ in mac.client },
                                                    membership: { _ in FixedMembership(status: status ?? (owned ? .owned(alias: nil) : .absent)) })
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

    /// Review B2 on the Companion path: with --add-to-library, membership is
    /// read FIRST, and a song Companion could not confirm absent is refused
    /// (exit 7, naming `music add --id`) with nothing added and nothing played.
    func testCompanionPlayNWithTheFlagButUncheckableMembershipAddsNothing() throws {
        for status in [LibraryMembershipStatus.cantCheck("old Companion"), .ownedUnresolved, .ambiguous] {
            let r = try spandacPlay(policy: CLILibraryAddPolicy(addToLibrary: true), owned: false, membership: status)
            XCTAssertEqual((r.error as? ExitCode)?.rawValue, 7, "\(status)")
            XCTAssertEqual(r.adds, 0, "\(status): added a song whose membership was not proven")
            XCTAssertEqual(r.seeded, 0, "\(status): played")
            XCTAssertTrue(r.out.last?.contains("music add --id 1440857999") == true, "\(r.out)")
        }
    }

    func testCompanionPlayNOfAnOwnedSongPlaysWithNoAddAndNoFlag() throws {
        let r = try spandacPlay(policy: .none, owned: true)
        XCTAssertNil(r.error)
        XCTAssertEqual(r.adds, 0)
        XCTAssertEqual(r.seeded, 1)
    }

    // MARK: --listen-on-mac and the help

    /// Phase 2: `--listen-on-mac` never reaches a MusicTUI play. With no
    /// listening session composed (this env has none) it says Companion must
    /// be updated, once, and plays nothing.
    func testListenOnMacNeverPlaysOnMusicTUI() throws {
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
        XCTAssertEqual(h.io.out.filter { $0 == updateCompanionToListenOnMac }.count, 1, "\(h.io.out)")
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
