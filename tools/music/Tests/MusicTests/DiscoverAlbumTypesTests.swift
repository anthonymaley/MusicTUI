import XCTest
@testable import music

/// Album-cleanup shared types (score step A0): the request builder, the
/// journal types' wire shape, the AppleScript name gate and the wordings.
/// Pure: nothing here touches a file, a socket or Music.app.
final class DiscoverAlbumTypesTests: XCTestCase {

    // MARK: K1

    func testPlayKindRawValues() {
        XCTAssertEqual(DiscoverPlayKind.playlistCopy.rawValue, "playlist_copy")
        XCTAssertEqual(DiscoverPlayKind.albumContainer.rawValue, "album_container")
    }

    // MARK: K2

    func testTerminalSongStates() {
        let terminal: [DiscoverAlbumSongState] = [.preexisting, .uncertain, .deleted, .kept]
        let open: [DiscoverAlbumSongState] = [.intent, .pending, .owned]
        XCTAssertTrue(terminal.allSatisfy(\.isTerminal))
        XCTAssertFalse(open.contains(where: \.isTerminal))
    }

    private func fullSong(position: Int = 2) -> DiscoverAlbumSong {
        DiscoverAlbumSong(position: position, catalogueID: "940618525", title: "Two", artist: "Band",
                          durationMS: 201_000, relationsBefore: [0, 1], entryHex: "00000000000000AB",
                          alias: "171", cloudStatus: "matched", state: .owned, p4FirstSeenAt: 1_700_000_000.5,
                          uncertainReason: "why", keptReason: "playlist", keptPlaylist: "House",
                          guardStrikes: 2, toldAtLaunch: true, deletedAt: 1_700_000_100.25)
    }

    func testASongRoundTripsWithItsSnakeCaseKeys() throws {
        let song = fullSong()
        let data = try JSONEncoder().encode(song)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), [
            "position", "catalogue_id", "title", "artist", "duration_ms", "relations_before", "entry_hex",
            "alias", "cloud_status", "state", "p4_first_seen_at", "uncertain_reason", "kept_reason",
            "kept_playlist", "guard_strikes", "told_at_launch", "deleted_at",
        ])
        XCTAssertEqual(object["state"] as? String, "owned")
        XCTAssertEqual(object["relations_before"] as? [Int], [0, 1])
        XCTAssertEqual(try JSONDecoder().decode(DiscoverAlbumSong.self, from: data), song)
    }

    func testAnEntryWithEveryNewFieldRoundTripsWithSnakeCaseKeys() throws {
        var entry = albumTestEntry(state: .listening, hex: "0000000000001234", songs: [fullSong(position: 1)])
        entry.writeSentAt = 1_700_000_000.125
        entry.listeningEnded = true
        entry.containerGone = false
        entry.endTold = true
        entry.uncertainReason = "outcome_unknown"
        entry.entryIDs = ["00000000000000AB"]
        entry.restorePending = true

        let data = try JSONEncoder().encode(entry)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["kind", "container_name", "write_sent_at", "listening_ended", "container_gone",
                    "end_told", "uncertain_reason", "entry_ids", "before_file", "songs"] {
            XCTAssertNotNil(object[key], key)
        }
        XCTAssertEqual(object["kind"] as? String, "album_container")
        XCTAssertEqual(object["write_sent_at"] as? Double, 1_700_000_000.125)
        XCTAssertEqual(object["before_file"] as? String, "before-\(albumTestTxn).json")
        XCTAssertEqual(try JSONDecoder().decode(DiscoverCopyEntry.self, from: data), entry)
    }

    func testACopyEntryEncodesNoneOfTheNewKeys() throws {
        let entry = DiscoverCopyEntry(txn: "T", playlistID: "pl.x", title: "Mix", state: .intent, hex: nil,
                                      copiesRead: 0, watching: false, copySeen: false, toldAtLaunch: false,
                                      priorShuffle: nil, priorRepeat: nil, createdAt: 1, updatedAt: 1)
        let data = try JSONEncoder().encode(entry)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["txn", "playlist_id", "title", "state", "copies_read", "watching",
                                          "copy_seen", "told_at_launch", "created_at", "updated_at"])
        let decoded = try JSONDecoder().decode(DiscoverCopyEntry.self, from: data)
        XCTAssertNil(decoded.kind)
        XCTAssertNil(decoded.songs)
    }

    // MARK: K4, K8

    func testTheRelationsOpName() {
        XCTAssertEqual(spandacLibraryRelationsOp, "slice.libraryRelations")
    }

    func testTheBounds() {
        XCTAssertEqual(DiscoverAlbumTiming.proofWindow, 180)
        XCTAssertEqual(DiscoverAlbumTiming.collectorCadence, 5)
        XCTAssertEqual(DiscoverAlbumTiming.p4MinGap, 2)
        XCTAssertEqual(DiscoverAlbumTiming.p5LateSlack, 2)
        XCTAssertEqual(DiscoverAlbumTiming.guardScriptTimeout, 10)
        XCTAssertEqual(DiscoverAlbumTiming.proofReadTimeout, DiscoverCopyTiming.scriptTimeout)
        XCTAssertEqual(DiscoverAlbumTiming.retryInterval, 30)
        XCTAssertEqual(DiscoverAlbumTiming.guardStrikes, 3)
    }

    // MARK: K10. The name gate

    func testTheAllowedAndReservedNamesAreDisjoint() {
        XCTAssertTrue(discoverAlbumScriptVariables.isDisjoint(with: discoverAppleScriptReservedNames),
                      "\(discoverAlbumScriptVariables.intersection(discoverAppleScriptReservedNames))")
        XCTAssertTrue(discoverAppleScriptReservedNames.isSuperset(of: ["active", "left"]),
                      "the two measured failures")
    }

    func testAssignedNamesFindsSetAndRepeatWithButNotAppleScriptsProperties() {
        let script = """
        set songRef to persistent ID of every track of library playlist 1
        set AppleScript's text item delimiters to linefeed
        repeat with plRef in userLists
            if plHitCount is not 0 then set liveHolds to true
        end repeat
        repeat with n from 1 to 3
        end repeat
        set   fieldSep   to (ASCII character 31)
        return songRef
        """
        XCTAssertEqual(appleScriptAssignedNames(script), ["songRef", "plRef", "liveHolds", "fieldSep"])
        XCTAssertEqual(appleScriptAssignedNames("return 1"), [])
    }

    func testAssignedNamesCatchesAReservedWord() {
        let names = appleScriptAssignedNames("set active to true\nrepeat with left in items")
        XCTAssertEqual(names, ["active", "left"])
        XCTAssertFalse(names.isDisjoint(with: discoverAppleScriptReservedNames))
    }

    /// The F-script text of score 1.5 passes the gate (A5 owns the real
    /// script and adds its own gate tests).
    func testTheScoredScriptShapePassesTheGate() {
        let fScript = """
        set foundText to ""
        set userLists to every user playlist
        repeat with plRef in userLists
            set plNameText to ""
            try
                set plNameText to (name of plRef) as text
            end try
        end repeat
        return "ok" & linefeed & foundText
        """
        let names = appleScriptAssignedNames(fScript)
        XCTAssertFalse(names.isEmpty)
        XCTAssertTrue(names.isSubset(of: discoverAlbumScriptVariables), "\(names)")
        XCTAssertTrue(names.isDisjoint(with: discoverAppleScriptReservedNames))
    }

    // MARK: K9. Wordings

    func testTheAllRemovedLineNamesTheAlbum() {
        XCTAssertEqual(discoverAlbumAllRemovedText(album: "Album Zebra"), "Removed the songs 'Album Zebra' added.")
    }

    func testTheKeptLineLabelsEachReasonAndCountsTheRest() {
        let loved = albumTestSong(1, state: .kept, keptReason: "loved")
        let inList = albumTestSong(2, state: .kept, keptReason: "playlist", keptPlaylist: "House")
        let albumLoved = albumTestSong(3, state: .kept, keptReason: "album")
        let unchecked = albumTestSong(4, state: .kept, keptReason: "couldn't check")

        XCTAssertEqual(discoverAlbumKeptText(kept: [loved, inList], album: "Blue", removed: 3),
                       "Kept 'Track 1' (loved) and 'Track 2' (in 'House') from 'Blue'; removed the other 3.")
        XCTAssertEqual(discoverAlbumKeptText(kept: [loved], album: "Blue", removed: 0),
                       "Kept 'Track 1' (loved) from 'Blue'.")
        XCTAssertEqual(discoverAlbumKeptText(kept: [loved, albumLoved, unchecked], album: "Blue", removed: 1),
                       "Kept 'Track 1' (loved), 'Track 3' (album loved) and 'Track 4' (couldn't check) from 'Blue'; removed the other 1.")
    }

    func testTheLeftLineInTheSingularPluralAndThreeItemForms() {
        XCTAssertEqual(discoverAlbumLeftText(titles: ["One"], album: "Blue"),
                       "MusicTUI left 'One' from 'Blue' in your library because it couldn't prove it added it.")
        XCTAssertEqual(discoverAlbumLeftText(titles: ["One", "Two"], album: "Blue"),
                       "MusicTUI left 'One' and 'Two' from 'Blue' in your library because it couldn't prove it added them.")
        XCTAssertEqual(discoverAlbumLeftText(titles: ["One", "Two", "Three"], album: "Blue"),
                       "MusicTUI left 'One', 'Two' and 'Three' from 'Blue' in your library because it couldn't prove it added them.")
    }

    // MARK: The shared fakes behave as documented

    func testFakeLibraryRelationsQueuesAndLogs() throws {
        let fake = FakeLibraryRelations()
        XCTAssertEqual(try fake.relations(catalogueIDs: ["1", "2"]), ["1": [], "2": []])
        fake.results = [.success(["1": ["5"]]), .failure(SpanDACLibraryOpError.failed("x"))]
        XCTAssertEqual(try fake.relations(catalogueIDs: ["1"]), ["1": ["5"]])
        XCTAssertThrowsError(try fake.relations(catalogueIDs: ["1"]))
        XCTAssertThrowsError(try fake.relations(catalogueIDs: ["1"]), "the last result repeats")
        XCTAssertEqual(fake.calls, [["1", "2"], ["1"], ["1"], ["1"]])
        XCTAssertTrue(fake.offersAlbumCleanup)
    }

    func testInMemoryBeforeSetStore() throws {
        let file = "before-\(albumTestTxn).json"
        let store = InMemoryBeforeSetStore(files: [file: ["0000000000000001"]])
        XCTAssertEqual(try store.readBeforeSet(file: file), ["0000000000000001"])
        store.deleteBeforeSet(file: file)
        XCTAssertThrowsError(try store.readBeforeSet(file: file))
        XCTAssertEqual(store.calls, ["read:\(file)", "delete:\(file)", "read:\(file)"])
        XCTAssertTrue(discoverCopyEntryHoldsInvariants(albumTestEntry()))
    }
}
