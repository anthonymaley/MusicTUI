import XCTest
@testable import music

final class DiscoverFromHereTypesTests: XCTestCase {
    private func wire(_ json: String) -> [String: Any] {
        try! JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
    }

    // MARK: rowLength

    func testRowLengthKeyAbsent() {
        XCTAssertEqual(rowLength(inWireRow: wire(#"{"id":"1"}"#)), .absent)
    }

    func testRowLengthNullAndNumberAreDistinctFromAbsent() {
        let absent = rowLength(inWireRow: wire(#"{"id":"1"}"#))
        let null = rowLength(inWireRow: wire(#"{"duration_ms":null}"#))
        let ms = rowLength(inWireRow: wire(#"{"duration_ms":215840}"#))
        XCTAssertEqual(null, .null)
        XCTAssertEqual(ms, .milliseconds(215840))
        XCTAssertNotEqual(absent, null)
        XCTAssertNotEqual(absent, ms)
        XCTAssertNotEqual(null, ms)
    }

    func testRowLengthMalformedValues() {
        for json in [#"{"duration_ms":-5}"#, #"{"duration_ms":0}"#, #"{"duration_ms":1.5}"#,
                     #"{"duration_ms":"3"}"#, #"{"duration_ms":true}"#, #"{"duration_ms":false}"#,
                     #"{"duration_ms":[1]}"#] {
            XCTAssertEqual(rowLength(inWireRow: wire(json)), .malformed, json)
        }
    }

    func testRowLengthSwiftNativeValues() {
        XCTAssertEqual(rowLength(inWireRow: ["duration_ms": 7]), .milliseconds(7))
        XCTAssertEqual(rowLength(inWireRow: ["duration_ms": true]), .malformed)
        XCTAssertEqual(rowLength(inWireRow: ["duration_ms": 1.5]), .malformed)
        XCTAssertEqual(rowLength(inWireRow: ["duration_ms": NSNull()]), .null)
    }

    func testDiscoverItemLengthDefaultsToAbsent() {
        let item = DiscoverItem(id: "1", name: "N", subtitle: nil, url: nil, artworkURL: nil, detail: .song)
        XCTAssertEqual(item.length, .absent)
    }

    // MARK: wordings

    func testIndividualWordingsNameWhatTheyAreGiven() {
        XCTAssertTrue(discoverCopyLeftText(playlist: "PPP").contains("'PPP'"))
        XCTAssertTrue(discoverCopyMaybeAddedText(playlist: "PPP").contains("'PPP'"))
    }

    // MARK: journal entry coding

    func testDiscoverCopyEntryEncodesSnakeCaseKeysAndRoundTrips() throws {
        let entry = DiscoverCopyEntry(
            txn: "T1", playlistID: "pl.abc", title: "Mix", state: .uncertain, hex: "6D5AC2A4DC7BD163",
            copiesRead: 1, watching: true, copySeen: true, toldAtLaunch: false,
            priorShuffle: true, priorRepeat: "all", createdAt: 100, updatedAt: 200)
        let data = try JSONEncoder().encode(entry)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), [
            "txn", "playlist_id", "title", "state", "hex", "copies_read", "watching",
            "copy_seen", "told_at_launch", "prior_shuffle", "prior_repeat", "created_at", "updated_at",
        ])
        XCTAssertEqual(object["state"] as? String, "uncertain")
        XCTAssertEqual(try JSONDecoder().decode(DiscoverCopyEntry.self, from: data), entry)
    }

    func testDiscoverCopyEntryRoundTripsWithNilOptionals() throws {
        let entry = DiscoverCopyEntry(
            txn: "T2", playlistID: "pl.x", title: "Mix", state: .intent, hex: nil,
            copiesRead: 0, watching: false, copySeen: false, toldAtLaunch: false,
            priorShuffle: nil, priorRepeat: nil, createdAt: 1, updatedAt: 1)
        let data = try JSONEncoder().encode(entry)
        XCTAssertEqual(try JSONDecoder().decode(DiscoverCopyEntry.self, from: data), entry)
    }

    func testRestorePendingIsAnOptionalSnakeCaseKeyThatOldJournalsDecodeWithout() throws {
        var entry = DiscoverCopyEntry(
            txn: "T3", playlistID: "pl.x", title: "Mix", state: .closed, hex: nil,
            copiesRead: 0, watching: false, copySeen: false, toldAtLaunch: false,
            priorShuffle: true, priorRepeat: "one", createdAt: 1, updatedAt: 1)
        // Written before the field existed: no key, and it decodes as nil.
        let old = try JSONEncoder().encode(entry)
        let oldObject = try XCTUnwrap(JSONSerialization.jsonObject(with: old) as? [String: Any])
        XCTAssertNil(oldObject["restore_pending"])
        XCTAssertNil(try JSONDecoder().decode(DiscoverCopyEntry.self, from: old).restorePending)

        entry.restorePending = true
        let data = try JSONEncoder().encode(entry)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["restore_pending"] as? Bool, true)
        XCTAssertNil(object["restorePending"])
        XCTAssertEqual(try JSONDecoder().decode(DiscoverCopyEntry.self, from: data), entry)
    }

    func testIsDeletable() {
        func entry(_ state: DiscoverCopyState, hex: String?) -> DiscoverCopyEntry {
            DiscoverCopyEntry(txn: "T", playlistID: "pl.x", title: "M", state: state, hex: hex,
                              copiesRead: 1, watching: false, copySeen: false, toldAtLaunch: false,
                              priorShuffle: nil, priorRepeat: nil, createdAt: 1, updatedAt: 1)
        }
        XCTAssertTrue(entry(.owned, hex: "A").isDeletable)
        XCTAssertTrue(entry(.listening, hex: "A").isDeletable)
        XCTAssertFalse(entry(.owned, hex: nil).isDeletable)
        for state: DiscoverCopyState in [.intent, .uncertain, .closed, .preexisting] {
            XCTAssertFalse(entry(state, hex: "A").isDeletable, "\(state)")
        }
    }

    // MARK: catalogue copy, preamble

    func testCatalogPlaylistCopyHex() {
        XCTAssertEqual(CatalogPlaylistCopy(alias: "7879824511367631203").hex, "6D5AC2A4DC7BD163")
        XCTAssertNil(CatalogPlaylistCopy(alias: nil).hex)
        XCTAssertNil(CatalogPlaylistCopy(alias: "nope").hex)
    }

    func testLookupPreambleShape() {
        let text = discoverCopyLookupPreamble(hex: "6D5AC2A4DC7BD163")
        XCTAssertTrue(text.contains("6D5AC2A4DC7BD163"))
        XCTAssertTrue(text.contains("playlists"))
        XCTAssertFalse(text.contains("user playlist"))
        XCTAssertFalse(text.contains("whose"))
    }

    func testLookupPreambleLeavesPlMissingForBadHex() {
        for bad in ["", "6d5ac2a4dc7bd163", "6D5AC2A4DC7BD16", "6D5AC2A4DC7BD1633", "6D5AC2A4DC7BD16\""] {
            let text = discoverCopyLookupPreamble(hex: bad)
            XCTAssertEqual(text, "set pl to missing value", bad)
            XCTAssertFalse(text.contains("repeat"), bad)
        }
    }

    func testTimingConstants() {
        XCTAssertEqual(DiscoverCopyTiming.scriptTimeout, 5)
        XCTAssertEqual(spandacCatalogPlaylistCapability, "library.catalog_playlist")
    }

    // MARK: the fakes

    func testFakeJournalRecordsOrderAndFailsChosenWrites() throws {
        let entry = DiscoverCopyEntry(txn: "T", playlistID: "pl.x", title: "M", state: .intent, hex: nil,
                                      copiesRead: 0, watching: false, copySeen: false, toldAtLaunch: false,
                                      priorShuffle: nil, priorRepeat: nil, createdAt: 1, updatedAt: 1)
        let store = InMemoryDiscoverCopyJournalStore(entries: [entry])
        store.failWrites = { $0 == "update:T:owned" }
        XCTAssertThrowsError(try store.update(txn: "T") { $0.state = .owned }) {
            XCTAssertEqual($0 as? DiscoverCopyJournalError, .writeFailed("injected"))
        }
        XCTAssertEqual(try store.entries().first?.state, .intent)
        XCTAssertEqual(store.events, ["update:T!", "entries"])
    }

    func testFakePlaylistCopiesQueueAndCalls() throws {
        let fake = FakePlaylistCopies()
        fake.copiesResults = [.success([]), .success([CatalogPlaylistCopy(alias: "1")])]
        XCTAssertEqual(try fake.copies(ofCatalogPlaylist: "pl.a"), [])
        XCTAssertEqual(try fake.copies(ofCatalogPlaylist: "pl.a").count, 1)
        XCTAssertEqual(try fake.copies(ofCatalogPlaylist: "pl.a").count, 1)
        XCTAssertEqual(fake.calls, ["copies:pl.a", "copies:pl.a", "copies:pl.a"])
    }
}
