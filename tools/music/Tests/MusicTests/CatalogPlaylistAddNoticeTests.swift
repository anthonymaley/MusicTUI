// tools/music/Tests/MusicTests/CatalogPlaylistAddNoticeTests.swift
//
// Ruling R-3 (Anthony, 2026-12-20), relayed in review round 1.
import XCTest
@testable import music

/// Ruling R-3 (2026-12-20): a playlist made from catalogue songs stays an
/// explicit command with no second confirmation, and its output says the
/// songs were also added to the library.
final class CatalogPlaylistAddNoticeTests: XCTestCase {

    func testTheNoteIsAddedOnlyWhenCatalogueSongsSeededThePlaylist() {
        XCTAssertEqual(withCatalogSongsAddedNote("Created 'Friday' with 12 tracks.", catalogSongs: 12),
                       "Created 'Friday' with 12 tracks (songs also added to your library).")
        XCTAssertEqual(withCatalogSongsAddedNote("Created 'Mix' with 3 tracks from A, B.", catalogSongs: 3),
                       "Created 'Mix' with 3 tracks from A, B (songs also added to your library).")
        XCTAssertEqual(withCatalogSongsAddedNote("Created 'Mine' with 2 tracks.", catalogSongs: 0),
                       "Created 'Mine' with 2 tracks.", "library rows only: nothing was added")
    }

    /// Every command that seeds a new playlist with catalogue songs through
    /// the web API (`api.createPlaylist(... songIDs: ...)`) prints the note.
    /// Reading source is not running it; this pins that no such command was
    /// missed, and the pure test above pins the wording.
    func testEveryCommandThatSeedsAPlaylistWithCatalogueSongsSaysSo() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var seeding: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            guard text.contains("api.createPlaylist(name:") else { continue }
            seeding.append(url.lastPathComponent)
            XCTAssertTrue(text.contains("withCatalogSongsAddedNote("),
                          "\(url.lastPathComponent) creates a playlist from catalogue songs without saying they were added")
        }
        XCTAssertEqual(Set(seeding), ["PlaylistCommands.swift", "MixCommand.swift", "DiscoveryCommands.swift"])
    }

    // MARK: - D1 (Anthony, 2026-12-20): adding to an existing playlist says it too

    func testAddingCatalogueSongsToAPlaylistSaysTheyWereAddedToTheLibrary() {
        XCTAssertEqual(addedToPlaylistLine("Friday", catalogSongs: 1),
                       "Added to 'Friday' (songs also added to your library).")
        XCTAssertEqual(addedToPlaylistLine("Friday", catalogSongs: 0), "Added to 'Friday'.",
                       "an owned track: nothing was added to the library")
        XCTAssertEqual(addedTracksToPlaylistLine(3, playlist: "Friday", catalogSongs: 2),
                       "Added 3 track(s) to 'Friday' (songs also added to your library).")
        XCTAssertEqual(addedTracksToPlaylistLine(2, playlist: "Friday", catalogSongs: 0),
                       "Added 2 track(s) to 'Friday'.")
        XCTAssertEqual(catalogSongsAlsoAddedKey, "songsAlsoAddedToLibrary", "the same JSON key as playlist create")
    }

    /// Every place that adds catalogue songs to a playlist (`addSongs`, used
    /// by `playlist add` and `add --to`) prints D1's note right after: one
    /// note line per call site. Reading source is not running it (the web
    /// API writes are tripwired in tests); this pins that no call site was
    /// missed, and the pure test above pins the wording.
    func testEveryCatalogueAddToAPlaylistSaysSo() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var callers: Set<String> = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            let calls = text.components(separatedBy: "try addSongs(").count - 1
            guard calls > 0 else { continue }
            callers.insert(url.lastPathComponent)
            let notes = text.components(separatedBy: "addedToPlaylistLine(").count - 1
                + text.components(separatedBy: "addedTracksToPlaylistLine(").count - 1
                - (text.contains("func addedToPlaylistLine(") ? 1 : 0)
                - (text.contains("func addedTracksToPlaylistLine(") ? 1 : 0)
            XCTAssertEqual(notes, calls, "\(url.lastPathComponent): a catalogue add to a playlist without D1's note")
        }
        XCTAssertEqual(callers, ["PlaylistCommands.swift", "AddCommand.swift"])
    }
}
