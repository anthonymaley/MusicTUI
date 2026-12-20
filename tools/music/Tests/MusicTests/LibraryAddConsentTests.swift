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
    var status = #"{"ok":true,"status":{"capabilities":["slice.libraryAdd","slice.libraryLookup","slice.libraryEnsurePlaylist"]}}"#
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

    func testTheRoutingFenceMovesWithTheCoordinatorsEpochs() {
        let rig = SceneDataRig(output: .musicApp, accepted: true)
        let routing = rig.coordinator()
        let fence = LibraryAddFence.routing(routing)
        XCTAssertTrue(fence.isCurrent)
        XCTAssertEqual(fence.minted, [routing.stamp.epoch, routing.stamp.dataEpoch])
    }

    func testPermitsNeverSpends() {
        let consent = prompt(["1"])
        XCTAssertTrue(consent.permits(.addSongs(["1"])))
        XCTAssertFalse(consent.permits(.addSongs(["2"])))
        XCTAssertFalse(consent.isSpent)
    }

    func testAResendIsOnlyTheIdenticalWriteTheConsentWasSpentOn() throws {
        let request = discoverContainerConsentRequest(title: "T", catalogIDs: ["1"])
        let consent = LibraryAddConsent.fromConsentPrompt(request, fence: nil)
        let name = discoverPlaylistPrefix + "x — T"
        assertRefused(.notAResend) { try consent.authorizeResend(of: .createPlaylist(name, ids: ["1"])) }
        try consent.consume(for: .createPlaylist(name, ids: ["1"]))
        try consent.authorizeResend(of: .createPlaylist(name, ids: ["1"]))
        assertRefused(.notAResend) { try consent.authorizeResend(of: .createPlaylist(name, ids: ["1", "2"])) }
        assertRefused(.notAResend) { try consent.authorizeResend(of: .createPlaylist(name + "2", ids: ["1"])) }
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
        assertRefused(.notAResend) {
            _ = try client.ensurePlaylistAgain(name: "n", catalogueIDs: ["1"],
                                               after: .explicitCommand(.playlistCreate, for: .createPlaylist("n", ids: ["1"])))
        }
        XCTAssertTrue(wire.sent.isEmpty, "\(wire.sent)")

        let catalog = SpanDACCatalogPlaylist(path: "/x", transport: wire.transport, addTransport: wire.transport)
        assertRefused { _ = try catalog.addCatalogPlaylist(id: "pl.a", consent: testCatalogPlaylistConsent("pl.b")) }
        XCTAssertTrue(wire.sent.isEmpty, "\(wire.sent)")
    }

    func testTheConsentTravelsOnlyToACompanionThatValidatesIt() throws {
        // An older Companion: the write goes as today, with no consent object
        // and no refusal (Phase 1).
        let old = Wire()
        let oldClient = SpanDACLibraryAdd(path: "/x", transport: old.transport)
        XCTAssertTrue(oldClient.canAdd)
        try oldClient.add(catalogueIDs: ["1"], consent: prompt(["1"]))
        XCTAssertEqual(old.writes.count, 1)
        XCTAssertNil(old.writes[0]["consent"])

        // One that advertises library.consent_v1 receives it.
        let new = Wire()
        new.status = #"{"ok":true,"status":{"capabilities":["slice.libraryAdd","slice.libraryLookup","slice.libraryEnsurePlaylist","library.consent_v1"]}}"#
        let newClient = SpanDACLibraryAdd(path: "/x", transport: new.transport)
        XCTAssertTrue(newClient.canAdd)
        let consent = prompt(["1"])
        try newClient.add(catalogueIDs: ["1"], consent: consent)
        let wireConsent = try XCTUnwrap(new.writes.first?["consent"] as? [String: Any])
        XCTAssertEqual(wireConsent["op"] as? String, "add_songs")
        XCTAssertEqual(wireConsent["ids"] as? [String], ["1"])
        XCTAssertEqual(wireConsent["max_add"] as? Int, 1)
        XCTAssertEqual(wireConsent["nonce"] as? String, consent.nonce.uuidString)
        XCTAssertEqual((wireConsent["destination"] as? [String: Any])?["kind"] as? String, "library")
        XCTAssertEqual(wireConsent["origin"] as? String, "prompt")

        // A write never asks slice.status itself.
        let quiet = Wire()
        try SpanDACLibraryAdd(path: "/x", transport: quiet.transport).add(catalogueIDs: ["1"], consent: prompt(["1"]))
        XCTAssertEqual(quiet.sent.map { $0["op"] as? String }, ["slice.libraryAdd"])
    }

    func testAnEnsureMayBeResentOnlyAfterItsConsentWasSpentOnIt() throws {
        let wire = Wire()
        wire.reply = #"{"ok":true,"created":true,"playlist":{"id":"p.1","alias":null}}"#
        let client = SpanDACLibraryAdd(path: "/x", transport: wire.transport)
        let consent = LibraryAddConsent.explicitCommand(.playlistCreate, for: .createPlaylist("n", ids: ["1"]))
        _ = try client.ensurePlaylist(name: "n", catalogueIDs: ["1"], consent: consent)
        _ = try client.ensurePlaylistAgain(name: "n", catalogueIDs: ["1"], after: consent)
        XCTAssertEqual(wire.writes.count, 2)
        assertRefused(.alreadyUsed) { _ = try client.ensurePlaylist(name: "n", catalogueIDs: ["1"], consent: consent) }
        XCTAssertEqual(wire.writes.count, 2)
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
