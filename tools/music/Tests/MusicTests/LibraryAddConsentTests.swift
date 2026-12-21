// tools/music/Tests/MusicTests/LibraryAddConsentTests.swift
//
// R1 (2026-12-20) at the mutation boundary: every library write function takes
// a `LibraryAddConsent` and refuses, writing nothing, when it is not for
// exactly that write. Wrong ids, too many, wrong destination, reuse, a stale
// fence, the wrong operation and an undeclared side effect each throw before
// anything leaves the process: REST and AppleScript are counted by the
// tripwire, Companion writes by a recording transport.
import XCTest
@testable import music

private final class Wire {
    private let lock = NSLock()
    private var lines: [String] = []
    var status = #"{"ok":true,"status":{"capabilities":["slice.libraryAdd","slice.libraryLookup","slice.libraryEnsurePlaylist","library.consent_v1"]}}"#
    var reply = #"{"ok":true,"op":"slice.libraryAdd"}"#

    var sent: [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return lines.compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
    }
    var writes: [[String: Any]] { sent.filter { ($0["op"] as? String) != "slice.status" } }

    var transport: (String, String) throws -> String {
        { [self] _, line in
            lock.lock(); lines.append(line); lock.unlock()
            return line.contains("slice.status") ? status : reply
        }
    }
}

final class LibraryAddConsentTests: XCTestCase {

    private func api() -> RESTAPIBackend { RESTAPIBackend(developerToken: "d", userToken: "u", storefront: "us") }

    private func prompt(_ ids: [String]) -> LibraryAddConsent {
        .fromConsentPrompt(.addSongs(title: "T", ids: ids), fence: nil)
    }

    private func assertRefused(_ expected: LibraryAddConsentError? = nil, file: StaticString = #filePath,
                               line: UInt = #line, _ body: () throws -> Void) {
        do {
            try body()
            XCTFail("the write was not refused", file: file, line: line)
        } catch let error as LibraryAddConsentError {
            if let expected { XCTAssertEqual(error, expected, file: file, line: line) }
        } catch {
            XCTFail("refused with \(error), not a LibraryAddConsentError", file: file, line: line)
        }
    }

    // MARK: The consent itself

    func testAConsentIsSingleUse() throws {
        let consent = prompt(["1"])
        try consent.consume(for: .addSongs(["1"]))
        XCTAssertTrue(consent.isSpent)
        assertRefused(.alreadyUsed) { try consent.consume(for: .addSongs(["1"])) }
    }

    func testAMismatchThrowsAndLeavesTheConsentUnspent() throws {
        let consent = prompt(["1", "2"])
        assertRefused(.wrongIDs) { try consent.consume(for: .addSongs(["3"])) }
        XCTAssertFalse(consent.isSpent)
        try consent.consume(for: .addSongs(["1", "2"]))
    }

    func testIDsAreBoundOrderedWithDuplicatesForPlaylistsAndAsAMultisetForAdds() throws {
        // An add may carry fewer (a song that turned out owned), never other or more.
        try prompt(["1", "2", "2"]).consume(for: .addSongs(["2", "1"]))
        assertRefused(.wrongIDs) { try self.prompt(["1", "2"]).consume(for: .addSongs(["1", "1"])) }
        assertRefused(.tooMany(max: 1, attempted: 2)) { try self.prompt(["1"]).consume(for: .addSongs(["1", "2"])) }

        // A playlist is its order: exactly what was agreed.
        let make = { LibraryAddConsent.explicitCommand(.mix, for: .createPlaylist("Mix", ids: ["1", "2", "1"])) }
        try make().consume(for: .createPlaylist("Mix", ids: ["1", "2", "1"]))
        assertRefused(.wrongIDs) { try make().consume(for: .createPlaylist("Mix", ids: ["2", "1", "1"])) }
        assertRefused(.wrongIDs) { try make().consume(for: .createPlaylist("Mix", ids: ["1", "2"])) }
    }

    func testTheOperationTheDestinationAndTheSideEffectsAreBound() {
        assertRefused(.wrongOperation(consented: .addSongs, attempted: .createPlaylist)) {
            try self.prompt(["1"]).consume(for: .createPlaylist("X", ids: ["1"]))
        }
        let toA = { LibraryAddConsent.explicitCommand(.playlistAdd, for: .addCatalogSongsToPlaylist("A", ids: ["1"])) }
        assertRefused(.wrongDestination(consented: "playlist:A", attempted: "playlist:B")) {
            try toA().consume(for: .addCatalogSongsToPlaylist("B", ids: ["1"]))
        }
        // An owned-track duplicate (edits a playlist) does not cover a catalogue
        // add to it (which also adds the song to the library).
        let owned = LibraryAddConsent.explicitCommand(.playlistAdd,
                                                      for: .addOwnedTrackToPlaylist("A", title: "t", artist: "a"))
        assertRefused { try owned.consume(for: .addCatalogSongsToPlaylist("A", ids: [ownedTrackIdentity(title: "t", artist: "a")])) }
        // An empty playlist's consent does not cover a seeded one.
        let empty = LibraryAddConsent.explicitCommand(.playlistCreate, for: .createPlaylist("P", ids: []))
        assertRefused(.undeclaredSideEffects(.addsSongsToLibrary)) {
            try empty.consume(for: LibraryWrite(operation: .createPlaylist,
                                                sideEffects: [.createsPlaylist, .addsSongsToLibrary],
                                                ids: [], destination: .playlist("P")))
        }
        // A storefront named on both sides must agree.
        let us = LibraryAddConsent.fromAddToLibraryFlag(.addSongs(title: "T", ids: ["1"], storefront: "us"))
        assertRefused(.wrongStorefront(consented: "us", attempted: "gb")) {
            try us.consume(for: .addSongs(["1"], storefront: "gb"))
        }
    }

    func testATemporaryContainerConsentCoversOnlyNamesUnderItsPrefix() throws {
        let request = discoverContainerConsentRequest(title: "Kid A", catalogIDs: ["1", "2"])
        let mine = discoverPlaylistPrefix + "UUID — Kid A"
        try LibraryAddConsent.fromConsentPrompt(request, fence: nil).consume(for: .createPlaylist(mine, ids: ["1", "2"]))
        assertRefused(.wrongDestination(consented: "container:\(discoverPlaylistPrefix)*", attempted: "playlist:Kid A")) {
            try LibraryAddConsent.fromConsentPrompt(request, fence: nil).consume(for: .createPlaylist("Kid A", ids: ["1", "2"]))
        }
    }

    func testANewerFenceSupersedesTheConsent() throws {
        var generation = 4
        let fence = LibraryAddFence(label: "routing", minted: [generation], read: { [generation] })
        let consent = LibraryAddConsent.fromConsentPrompt(.addSongs(title: "T", ids: ["1"]), fence: fence)
        XCTAssertTrue(consent.permits(.addSongs(["1"])))
        generation = 5
        assertRefused(.superseded(fence: "routing")) { try consent.consume(for: .addSongs(["1"])) }
        XCTAssertFalse(consent.isSpent)
        // An unreadable fence supersedes too.
        let gone = LibraryAddConsent.fromConsentPrompt(.addSongs(title: "T", ids: ["1"]),
                                                       fence: LibraryAddFence(label: "f", minted: [1], read: { nil }))
        assertRefused(.superseded(fence: "f")) { try gone.consume(for: .addSongs(["1"])) }
    }

    func testTheRoutingFenceMovesWithTheCoordinatorsEpochsAndPlaySerial() throws {
        let rig = SceneDataRig(output: .musicApp, accepted: true)
        let routing = rig.coordinator()
        let fence = LibraryAddFence.routing(routing)
        XCTAssertTrue(fence.isCurrent)
        XCTAssertEqual(fence.minted, [routing.stamp.epoch, routing.stamp.dataEpoch, routing.playSerial])
        XCTAssertNil(fence.replayAfterPlaySerial)
        // Review B3: a newer play on the SAME output (no switch, no flip)
        // supersedes the yes.
        try admitAPlay(routing)
        XCTAssertFalse(fence.isCurrent)
        let consent = LibraryAddConsent.fromConsentPrompt(.addSongs(title: "T", ids: ["1"]), fence: fence)
        assertRefused(.superseded(fence: "routing")) { try consent.consume(for: .addSongs(["1"])) }
    }

    /// The prompt's fence binds to the play its [A] replay will be admitted
    /// as: the serial at the prompt plus one. Exactly that replay finds it
    /// current; any other play admitted first, or after, supersedes it.
    func testTheReplayFenceIsCurrentOnlyForTheVeryNextPlay() throws {
        let rig = SceneDataRig(output: .musicApp, accepted: true)
        let routing = rig.coordinator()
        let before = routing.playSerial
        let fence = LibraryAddFence.routingForReplay(routing)
        XCTAssertEqual(fence.replayAfterPlaySerial, before)
        XCTAssertEqual(fence.minted.last, before + 1)
        XCTAssertFalse(fence.isCurrent, "not current until the replay is admitted")

        try admitAPlay(routing)                       // the replay
        XCTAssertTrue(fence.isCurrent)
        let consent = LibraryAddConsent.fromConsentPrompt(.addSongs(title: "T", ids: ["1"]), fence: fence)
        XCTAssertTrue(consent.permits(.addSongs(["1"])))

        try admitAPlay(routing)                       // a newer play while the add runs
        XCTAssertFalse(fence.isCurrent)
        assertRefused(.superseded(fence: "routing")) { try consent.consume(for: .addSongs(["1"])) }
        XCTAssertFalse(consent.isSpent)

        // The replay itself is refused before admission once another play
        // got in first, so a stale [A] never supersedes the newer play.
        let stale = LibraryAddFence.routingForReplay(routing)
        try admitAPlay(routing)
        XCTAssertThrowsError(try admitAPlay(routing, expectingPlaySerial: stale.replayAfterPlaySerial)) {
            XCTAssertEqual(($0 as? ActionError)?.message, anotherPlayAdmittedNothingPlayed)
        }
    }

    /// One chosen-music play admitted by the coordinator, on the MusicTUI
    /// output with Companion data (the `.add` path), with no body.
    private func admitAPlay(_ routing: RoutingCoordinator, expectingPlaySerial: Int? = nil) throws {
        let serial = routing.playSerial
        try routing.perform(.discoverTrackPlay, expecting: nil, expectingPlaySerial: expectingPlaySerial,
                            origin: .spandacCatalogue, musicApp: { _ in }, source: { _ in }, unaffected: {})
        XCTAssertEqual(routing.playSerial, serial + 1, "the play was not admitted")
    }

    // MARK: B2: a play's consent is bound to what membership CONFIRMED absent

    func testAPlaysConsentIsBoundToItsAddCountNeverItsIDCount() throws {
        // Two ids, one confirmed absent: at most one song.
        let one = LibraryAddConsent.fromAddToLibraryFlag(.addSongs(title: "T", ids: ["1", "2"], addCount: 1))
        XCTAssertEqual(one.maxAddCount, 1)
        assertRefused(.tooMany(max: 1, attempted: 2)) { try one.consume(for: .addSongs(["1", "2"])) }
        try one.consume(for: .addSongs(["2"]))

        // Nothing confirmed absent (could not be checked): adds nothing at all.
        for mint in [{ LibraryAddConsent.fromAddToLibraryFlag($0) },
                     { LibraryAddConsent.fromConsentPrompt($0, fence: nil) }] as [(LibraryAddConsentRequest) -> LibraryAddConsent] {
            let none = mint(.addSongs(title: "T", ids: ["1"], addCount: 0, cantCheck: 1))
            XCTAssertEqual(none.maxAddCount, 0)
            assertRefused(.tooMany(max: 0, attempted: 1)) { try none.consume(for: .addSongs(["1"])) }
            assertRefused(.tooMany(max: 0, attempted: 1)) { try none.consumeBatch(for: .addSongs(["1"])) }
        }

        // Playlist-shaped writes stay bound to their exact ids.
        let copy = testCatalogPlaylistConsent("pl.1")
        try copy.consume(for: .addCatalogPlaylist("pl.1"))
    }

    /// Review B3: a storefront known at the decision reaches the request, so
    /// the consent carries it, and the plan, so the add can declare it.
    func testAKnownStorefrontIsPropagatedToTheRequestThePlanAndTheConsent() throws {
        guard case .needsConsent(let plan, let request) = decideDiscoverMusicAppPlay(
            title: "Kid A", ids: ["1", "2"], statuses: ["1": .absent, "2": .owned(alias: "5")], pending: [],
            surface: .discoverRail, kind: .album, output: .musicAppAirPlay, storefront: "ie") else {
            return XCTFail("an absent song must ask")
        }
        XCTAssertEqual(request.storefront, "ie")
        XCTAssertEqual(plan.storefront, "ie")
        let consent = LibraryAddConsent.fromConsentPrompt(request, fence: nil)
        XCTAssertEqual(consent.storefront, "ie")
        XCTAssertFalse(consent.permitsBatch(.addSongs(["1"], storefront: "us")))
        XCTAssertTrue(consent.permitsBatch(.addSongs(["1"], storefront: "ie")))
        XCTAssertTrue(consent.permitsBatch(.addSongs(["1"])), "a writer that does not know one is not refused")
    }

    // MARK: Batches (Companion's 100-id limit): one consent, several writes

    func testBatchesSpendOneConsentAcrossWritesWithoutReAddingOrWideningIt() throws {
        let consent = prompt(["1", "2", "3", "4", "5"])
        XCTAssertTrue(consent.permitsBatch(.addSongs(["1", "2"])))
        XCTAssertFalse(consent.isSpent, "permitsBatch spends nothing")
        try consent.consumeBatch(for: .addSongs(["1", "2"]))
        XCTAssertTrue(consent.isSpent)
        XCTAssertEqual(consent.unsentBatchIDs, ["3", "4", "5"])

        // A re-add of a song an earlier batch sent: refused, nothing recorded.
        assertRefused(.alreadyUsed) { try consent.consumeBatch(for: .addSongs(["2", "3"])) }
        // A song not agreed to: refused.
        assertRefused(.wrongIDs) { try consent.consumeBatch(for: .addSongs(["9"])) }
        // A batch that names a song twice: refused.
        assertRefused(.wrongIDs) { try consent.consumeBatch(for: .addSongs(["3", "3"])) }
        XCTAssertEqual(consent.unsentBatchIDs, ["3", "4", "5"])

        try consent.consumeBatch(for: .addSongs(["3", "4", "5"]))
        XCTAssertEqual(consent.unsentBatchIDs, [])
        assertRefused(.alreadyUsed) { try consent.consumeBatch(for: .addSongs(["5"])) }

        // Whole and batched never mix.
        assertRefused(.alreadyUsed) { try consent.consume(for: .addSongs(["1"])) }
        let whole = prompt(["1", "2"])
        try whole.consume(for: .addSongs(["1", "2"]))
        assertRefused(.alreadyUsed) { try whole.consumeBatch(for: .addSongs(["1"])) }
        XCTAssertFalse(whole.permitsBatch(.addSongs(["1"])))
    }

    func testBatchesAreCappedAcrossAllWritesAndOnlyForSongAdds() throws {
        let capped = LibraryAddConsent.fromConsentPrompt(.addSongs(title: "T", ids: ["1", "2", "3"], addCount: 2),
                                                         fence: nil)
        try capped.consumeBatch(for: .addSongs(["1"]))
        try capped.consumeBatch(for: .addSongs(["2"]))
        assertRefused(.tooMany(max: 2, attempted: 3)) { try capped.consumeBatch(for: .addSongs(["3"])) }

        let playlist = LibraryAddConsent.explicitCommand(.mix, for: .createPlaylist("Mix", ids: ["1"]))
        assertRefused(.wrongOperation(consented: .createPlaylist, attempted: .addSongs)) {
            try playlist.consumeBatch(for: .addSongs(["1"]))
        }
        // The shape is checked per batch too.
        let us = LibraryAddConsent.fromAddToLibraryFlag(.addSongs(title: "T", ids: ["1"], storefront: "us"))
        assertRefused(.wrongStorefront(consented: "us", attempted: "gb")) {
            try us.consumeBatch(for: .addSongs(["1"], storefront: "gb"))
        }
    }

    /// Between batches the fence is read again: a switch or a newer play
    /// after the first batch stops the second, which sends nothing.
    func testAMovedFenceStopsTheNextBatchAndRecordsNothing() throws {
        var generation = 1
        let fence = LibraryAddFence(label: "routing", minted: [1], read: { [generation] })
        let consent = LibraryAddConsent.fromConsentPrompt(.addSongs(title: "T", ids: ["1", "2"]), fence: fence)
        try consent.consumeBatch(for: .addSongs(["1"]))
        XCTAssertFalse(consent.isSuperseded)
        XCTAssertNoThrow(try consent.checkFence())
        generation = 2
        XCTAssertTrue(consent.isSuperseded)
        assertRefused(.superseded(fence: "routing")) { try consent.checkFence() }
        assertRefused(.superseded(fence: "routing")) { try consent.consumeBatch(for: .addSongs(["2"])) }
        XCTAssertEqual(consent.unsentBatchIDs, ["2"])
    }

    func testTheCompanionBatchWrapperSendsOnlyWhatTheConsentAllows() throws {
        let wire = Wire()
        let client = SpanDACLibraryAdd(path: "/x", transport: wire.transport)
        XCTAssertTrue(client.canAdd)
        let ids = (1...120).map { "\($0)" }
        let consent = prompt(ids)

        // Over Companion's protocol limit in one call: refused, nothing sent.
        assertRefused(.tooMany(max: companionMaxIDsPerCall, attempted: 101)) {
            try client.addBatch(catalogueIDs: Array(ids.prefix(101)), consent: consent)
        }
        XCTAssertFalse(consent.isSpent)
        for batch in ids.chunked(companionIDsPerBatch) {
            try client.addBatch(catalogueIDs: batch, consent: consent)
        }
        XCTAssertEqual(wire.writes.map { ($0["ids"] as? [String])?.count ?? -1 }, [50, 50, 20])
        XCTAssertEqual(wire.writes.flatMap { $0["ids"] as? [String] ?? [] }, ids)
        // A re-send of any batch: refused at the boundary, nothing sent.
        assertRefused(.alreadyUsed) { try client.addBatch(catalogueIDs: ["7"], consent: consent) }
        XCTAssertEqual(wire.writes.count, 3)
    }

    func testPermitsNeverSpends() {
        let consent = prompt(["1"])
        XCTAssertTrue(consent.permits(.addSongs(["1"])))
        XCTAssertFalse(consent.permits(.addSongs(["2"])))
        XCTAssertFalse(consent.isSpent)
    }

    /// Review B3: a spent consent authorises nothing more, not even an
    /// identical write (the old `authorizeResend` let a legacy ensure be
    /// re-sent under it).
    func testASpentConsentAuthorisesNoFurtherWriteNotEvenAnIdenticalOne() throws {
        let request = discoverContainerConsentRequest(title: "T", catalogIDs: ["1"])
        let consent = LibraryAddConsent.fromConsentPrompt(request, fence: nil)
        let name = discoverPlaylistPrefix + "x — T"
        try consent.consume(for: .createPlaylist(name, ids: ["1"]))
        assertRefused(.alreadyUsed) { try consent.consume(for: .createPlaylist(name, ids: ["1"])) }
        XCTAssertFalse(consent.permits(.createPlaylist(name, ids: ["1"])))
    }

    func testTheRefusalLinesSayWhatWouldBeAddedAndThatNothingWas() {
        XCTAssertEqual(libraryConsentRequiredLine(.addSongs(title: "Kid A", ids: ["1", "2", "3"], addCount: 2,
                                                            alreadyOwned: 1)),
                       "'Kid A' isn't in your library. Playing it here would add 2 songs to your library "
                       + "(1 already yours); nothing was added.")
        XCTAssertEqual(libraryConsentRequiredLine(.addSongs(title: "X", ids: ["1"], addCount: 0, cantCheck: 1)),
                       "MusicTUI couldn't check whether 'X' is in your library, and playing it here could add it "
                       + "(1 can't be checked); nothing was added.")
    }

    // MARK: REST boundary (counted by the tripwire)

    func testRESTWritesRefuseAMismatchBeforeAnyRequest() {
        let api = api()
        let (_, calls) = withTripwire { () -> Void in
            assertRefused(.wrongIDs) {
                try syncRun { try await api.addToLibrary(songIDs: ["9"], consent: self.prompt(["1"])) }
            }
            assertRefused {
                try syncRun {
                    _ = try await api.createPlaylist(name: "Mix", songIDs: ["1"],
                                                     consent: .explicitCommand(.mix, for: .createPlaylist("Other", ids: ["1"])))
                }
            }
            assertRefused {
                try syncRun {
                    try await api.addTracksToPlaylist(
                        playlistID: "p.1", playlistName: "B", songIDs: ["1"],
                        consent: .explicitCommand(.playlistAdd, for: .addCatalogSongsToPlaylist("A", ids: ["1"])))
                }
            }
            let used = self.prompt(["1"])
            try? used.consume(for: .addSongs(["1"]))
            assertRefused(.alreadyUsed) { try syncRun { try await api.addToLibrary(songIDs: ["1"], consent: used) } }
        }
        XCTAssertEqual(calls, [], "a refused write reached the network")
    }

    /// Review round 3, B2: a consent minted FOR a malformed id ("123,456")
    /// matches the write it was minted for, so the consent check alone would
    /// pass and `ids[songs]=123,456` would add two songs under a one-song
    /// consent. The write boundary refuses the id first: zero requests, and
    /// the consent is left unspent.
    func testRESTWritesRefuseAMalformedIDBeforeSpendingOrSending() throws {
        let api = api()
        let bad = ["123,456", "", "12a", "١٢٣", String(repeating: "9", count: catalogueSongIDMaxDigits + 1)]
        let (_, calls) = try withTripwire { () -> Void in
            for id in bad {
                let add = LibraryAddConsent.explicitCommand(.add, for: .addSongs([id], storefront: "us"))
                XCTAssertThrowsError(try syncRun { try await api.addToLibrary(songIDs: [id], consent: add) }) {
                    XCTAssertEqual($0 as? CatalogueSongIDError, .malformed(id), "\($0)")
                }
                XCTAssertFalse(add.isSpent, "the consent was spent on a malformed id \(id)")

                let create = LibraryAddConsent.explicitCommand(.mix, for: .createPlaylist("Mix", ids: ["1", id]))
                XCTAssertThrowsError(try syncRun { _ = try await api.createPlaylist(name: "Mix", songIDs: ["1", id], consent: create) })
                XCTAssertFalse(create.isSpent)

                let to = LibraryAddConsent.explicitCommand(.playlistAdd, for: .addCatalogSongsToPlaylist("A", ids: [id]))
                XCTAssertThrowsError(try syncRun {
                    try await api.addTracksToPlaylist(playlistID: "p.1", playlistName: "A", songIDs: [id], consent: to)
                })
                XCTAssertFalse(to.isSpent)
            }
        }
        XCTAssertEqual(calls, [], "a malformed id reached the network")
    }

    func testRESTWritesWithTheMatchingConsentReachTheRequest() throws {
        let api = api()
        let (_, calls) = try withTripwire { () -> Void in
            XCTAssertThrowsError(try syncRun {
                try await api.addToLibrary(songIDs: ["1"], consent: .explicitCommand(.add, for: .addSongs(["1"], storefront: "us")))
            }) { XCTAssertTrue($0 is ExternalCallBlocked, "\($0)") }
            XCTAssertThrowsError(try syncRun {
                _ = try await api.createPlaylist(name: "Mix", songIDs: ["1"],
                                                 consent: .explicitCommand(.mix, for: .createPlaylist("Mix", ids: ["1"])))
            }) { XCTAssertTrue($0 is ExternalCallBlocked, "\($0)") }
        }
        XCTAssertEqual(calls, [.http(method: "POST", path: "/v1/me/library?ids%5Bsongs%5D=1"),
                               .http(method: "POST", path: "/v1/me/library/playlists")])
    }

    // MARK: AppleScript boundary (counted by the tripwire)

    func testAppleScriptWritesRefuseAMismatchBeforeAnyScript() {
        let backend = AppleScriptBackend()
        let (_, calls) = withTripwire { () -> Void in
            assertRefused {
                _ = try duplicateLibraryTrack(backend: backend, title: "t", artist: "a", toPlaylist: "B",
                                              consent: .explicitCommand(.playlistAdd,
                                                                        for: .addOwnedTrackToPlaylist("A", title: "t", artist: "a")))
            }
            assertRefused {
                try createEmptyPlaylistViaAppleScript(name: "B", backend: backend,
                                                      consent: .explicitCommand(.playlistCreate,
                                                                                for: .createPlaylist("A", ids: [])))
            }
        }
        XCTAssertEqual(calls, [], "a refused write ran AppleScript")
    }

    func testTheEmptyPlaylistScriptIsTheOneMakeNewPlaylist() throws {
        XCTAssertEqual(createEmptyPlaylistScript(name: #"My "List""#),
                       #"make new playlist with properties {name:"My \"List\""}"#)
        let backend = AppleScriptBackend()
        let (_, calls) = try withTripwire { () -> Void in
            XCTAssertThrowsError(try createEmptyPlaylistViaAppleScript(
                name: "A", backend: backend, consent: .explicitCommand(.playlistCreate, for: .createPlaylist("A", ids: []))))
        }
        XCTAssertEqual(calls.count, 1)
        if case .appleScript(let script)? = calls.first {
            XCTAssertTrue(script.contains(createEmptyPlaylistScript(name: "A")), script)
        } else { XCTFail("\(calls)") }
    }

    // MARK: Companion boundary (recording transport)

    func testCompanionWritesRefuseAMismatchAndSendNothing() {
        let wire = Wire()
        let client = SpanDACLibraryAdd(path: "/x", transport: wire.transport)
        assertRefused(.wrongIDs) { try client.add(catalogueIDs: ["2"], consent: self.prompt(["1"])) }
        assertRefused { _ = try client.ensurePlaylist(name: "n", catalogueIDs: ["1"], consent: self.prompt(["1"])) }
        XCTAssertTrue(wire.sent.isEmpty, "\(wire.sent)")

        let catalog = SpanDACCatalogPlaylist(path: "/x", transport: wire.transport, addTransport: wire.transport)
        assertRefused { _ = try catalog.addCatalogPlaylist(id: "pl.a", consent: testCatalogPlaylistConsent("pl.b")) }
        XCTAssertTrue(wire.sent.isEmpty, "\(wire.sent)")
    }

    func testTheConsentTravelsOnlyToACompanionThatValidatesIt() throws {
        // An older Companion (no library.consent_v1): REQUIRED since Phase 2.
        // It cannot add, its reads still work, and a write from a play
        // surface is refused with the update sentence and nothing is sent.
        let old = Wire()
        old.status = #"{"ok":true,"status":{"capabilities":["slice.libraryAdd","slice.libraryLookup","slice.libraryEnsurePlaylist"]}}"#
        let oldClient = SpanDACLibraryAdd(path: "/x", transport: old.transport)
        XCTAssertFalse(oldClient.canAdd)
        XCTAssertTrue(oldClient.offersLibraryReads)
        XCTAssertFalse(oldClient.consentValidated)
        let refused = prompt(["1"])
        XCTAssertThrowsError(try oldClient.add(catalogueIDs: ["1"], consent: refused)) {
            XCTAssertEqual($0 as? SpanDACLibraryOpError, .failed(updateCompanionToAddFromHere))
            XCTAssertEqual($0.localizedDescription, "Update MusicTUI Companion to add from here.")
        }
        XCTAssertTrue(old.writes.isEmpty, "nothing is written to an older Companion: \(old.writes)")
        XCTAssertThrowsError(try oldClient.ensurePlaylist(name: "n", catalogueIDs: ["1"],
                                                          consent: .explicitCommand(.playlistCreate,
                                                                                    for: .createPlaylist("n", ids: ["1"]))))
        XCTAssertTrue(old.writes.isEmpty)

        // One that advertises library.consent_v1 receives it, always.
        let new = Wire()
        let newClient = SpanDACLibraryAdd(path: "/x", transport: new.transport)
        XCTAssertTrue(newClient.canAdd)
        XCTAssertTrue(newClient.consentValidated)
        let consent = prompt(["1"])
        try newClient.add(catalogueIDs: ["1"], consent: consent)
        let wireConsent = try XCTUnwrap(new.writes.first?["consent"] as? [String: Any])
        XCTAssertEqual(wireConsent["op"] as? String, "add_songs")
        XCTAssertEqual(wireConsent["ids"] as? [String], ["1"])
        XCTAssertEqual(wireConsent["max_add"] as? Int, 1)
        XCTAssertEqual(wireConsent["nonce"] as? String, consent.nonce.uuidString)
        XCTAssertEqual((wireConsent["destination"] as? [String: Any])?["kind"] as? String, "library")
        XCTAssertEqual(wireConsent["origin"] as? String, "prompt")

        // A write never asks slice.status itself: with no capability check
        // made, it is refused (fail closed) and nothing at all is sent.
        let quiet = Wire()
        XCTAssertThrowsError(try SpanDACLibraryAdd(path: "/x", transport: quiet.transport)
            .add(catalogueIDs: ["1"], consent: prompt(["1"])))
        XCTAssertTrue(quiet.sent.isEmpty, "\(quiet.sent)")

        // The catalogue-playlist write is refused the same way.
        let oldCatalog = SpanDACCatalogPlaylist(path: "/x", transport: old.transport, addTransport: old.transport,
                                                knownCapabilities: [spandacCatalogPlaylistCapability])
        XCTAssertEqual(try oldCatalog.addCatalogPlaylist(id: "pl.a", consent: testCatalogPlaylistConsent("pl.a")),
                       .refused(updateCompanionToAddFromHere))
        XCTAssertTrue(old.writes.isEmpty)
    }

    func testAnEnsureIsSentOnceUnderItsConsentAndNeverAgain() throws {
        let wire = Wire()
        wire.reply = #"{"ok":true,"created":true,"playlist":{"id":"p.1","alias":null}}"#
        let client = SpanDACLibraryAdd(path: "/x", transport: wire.transport)
        XCTAssertTrue(client.canAdd)
        let consent = LibraryAddConsent.explicitCommand(.playlistCreate, for: .createPlaylist("n", ids: ["1"]))
        _ = try client.ensurePlaylist(name: "n", catalogueIDs: ["1"], consent: consent)
        XCTAssertEqual(wire.writes.count, 1)
        assertRefused(.alreadyUsed) { _ = try client.ensurePlaylist(name: "n", catalogueIDs: ["1"], consent: consent) }
        XCTAssertEqual(wire.writes.count, 1)
    }

    // MARK: The players refuse without a consent (no write)

    func testTheCataloguePlayerAsksForConsentAndAddsNothingWithoutIt() {
        let lib = FakeAppleLibrary()
        lib.catalogue["1440857999"] = ("Teardrop", "Massive Attack", "Mezzanine")
        let mac = FakeSpanDACMac(library: lib)
        let player = SpanDACCataloguePlayer(seams: lib.seams)
        let song = SpanDACCatalogueSong(catalogueID: "1440857999", title: "Teardrop", artist: "Massive Attack",
                                        album: "Mezzanine")
        XCTAssertEqual(player.play(song, library: mac.client),
                       .needsConsent(.addSongs(title: "Teardrop", ids: ["1440857999"])))
        XCTAssertEqual(mac.ops("slice.libraryAdd").count, 0)
        XCTAssertEqual(lib.allSeeded, [])

        // An owned song plays with no consent and no add.
        let owned = lib.own(catalogueID: "1440857999", name: "Teardrop", artist: "Massive Attack", album: "Mezzanine")
        XCTAssertEqual(player.play(song, library: mac.client), .playing(title: "Teardrop", note: nil))
        XCTAssertEqual(mac.ops("slice.libraryAdd").count, 0)
        XCTAssertEqual(lib.allSeeded, [owned])
    }
}
