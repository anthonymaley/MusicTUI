// tools/music/Tests/MusicTests/LibraryConsentTestSupport.swift
//
// Consents for tests that drive a consented add directly. Tests may mint through the
// named constructors; the source-scan test covers `Sources/` only.
import Foundation
@testable import music

/// The prompt's yes to adding exactly these songs.
func testAddConsent(_ ids: [String], title: String = "Test") -> LibraryAddConsent {
    .fromConsentPrompt(.addSongs(title: title, ids: ids), fence: nil)
}

/// The prompt's yes to Apple's library copy of catalogue playlist `id`.
func testCatalogPlaylistConsent(_ id: String) -> LibraryAddConsent {
    .fromConsentPrompt(LibraryAddConsentRequest(title: "Test", operation: .addCatalogPlaylist,
                                                sideEffects: [.addsPlaylistToLibrary, .addsSongsToLibrary],
                                                ids: [id], destination: .library, addCount: 1), fence: nil)
}

/// Stands in for the person pressing [A] on every consent prompt: the scene
/// seam `DiscoverScene.libraryAddConsent`, for tests of the add paths behind it.
let pressesA: (LibraryAddConsentRequest) -> LibraryAddConsent? = { .fromConsentPrompt($0, fence: nil) }
