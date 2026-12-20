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
}
