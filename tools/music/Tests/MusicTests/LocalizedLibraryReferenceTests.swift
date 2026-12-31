import XCTest
@testable import music

final class LocalizedLibraryReferenceTests: XCTestCase {
    func testMainLibraryBuildersUseTheLanguageIndependentReference() {
        let scripts = [
            libraryBulkReadScript(),
            librarySearchScript(term: "smiths", artist: nil, album: nil),
            libraryTrackLookupScript(title: "Idioteque", artist: "Radiohead"),
            libraryTrackArtworkScript(persistentID: "0123456789ABCDEF", path: "/tmp/cover.dat"),
            libraryAlbumRowsScript(whereClause: "artist is \"Radiohead\""),
            albumContainerBuildScript(name: "__album__ test", indices: [3]),
            songContainerBuildScript(name: "__song__ test", persistentID: "0123456789ABCDEF"),
            libraryPersistentIDsScript(indices: [3]),
            djLibraryCatalogScript(),
            djLibraryEraScript(),
            djLibraryGenreScript(),
            djLibraryMoodScript(),
            mainLibraryPlaylistIDScript(),
        ]

        for script in scripts {
            XCTAssertTrue(script.contains(mainLibraryAppleScriptReference), script)
            XCTAssertFalse(script.contains("playlist \"Library\""), script)
        }
    }

    func testMainLibraryQueuePlayAndIdentityReadsUseTheSameReference() {
        XCTAssertEqual(queueTrackPlayScript(playlist: mainLibraryQueueSource, position: 12),
                       "play track 12 of library playlist 1")
        XCTAssertTrue(MacRouteScripts.resolvePersistentID(playlist: mainLibraryQueueSource, position: 12)
            .contains("persistent ID of track 12 of library playlist 1"))
        XCTAssertTrue(playerIdentityReadScript(for: .position(playlist: mainLibraryQueueSource, index: 12))
            .contains("persistent ID of track 12 of library playlist 1"))
    }

    func testOrdinaryPlaylistNamedLibraryKeepsNameAddressing() {
        XCTAssertEqual(appleScriptPlaylistReference(for: "Library"), "playlist \"Library\"")
        XCTAssertEqual(queueTrackPlayScript(playlist: "Library", position: 12),
                       "play track 12 of playlist \"Library\"")
    }

    func testMainLibraryMarkerIsDistinctAndRecognizedAsLibraryContext() {
        XCTAssertNotEqual(mainLibraryQueueSource, "Library")
        XCTAssertNotEqual(mainLibraryQueueSource, persistentIDQueueSource)
        XCTAssertTrue(isLibraryContextName(mainLibraryQueueSource))
    }

    func testMainLibraryIdentityComparisonNormalizesIDs() {
        XCTAssertTrue(isMainLibraryContext(playlistID: " aabbcc ", mainLibraryPlaylistID: "AABBCC"))
        XCTAssertFalse(isMainLibraryContext(playlistID: "AABBCC", mainLibraryPlaylistID: "DDEEFF"))
        XCTAssertFalse(isMainLibraryContext(playlistID: nil, mainLibraryPlaylistID: "AABBCC"))
        XCTAssertFalse(isMainLibraryContext(playlistID: "missing value", mainLibraryPlaylistID: "AABBCC"))
        XCTAssertTrue(mainLibraryPlaylistIDScript().contains(mainLibraryAppleScriptReference))
    }

    func testContextQueueUsesIdentityBeforeLocalizedName() {
        let fs = String(asFieldSep)
        let raw = "Bibliothèque\n1\n1\n1\(fs)libpid\n1\(fs)Song\(fs)Artist"
        let matching = parseContextQueue(raw, mainLibraryPlaylistID: " LIBPID ")
        XCTAssertTrue(matching.isMainLibrary)
        XCTAssertTrue(matching.isLibrary)

        let ordinary = parseContextQueue(raw.replacingOccurrences(of: "Bibliothèque", with: "Library"),
                                         mainLibraryPlaylistID: "OTHER")
        XCTAssertFalse(ordinary.isMainLibrary)
        XCTAssertFalse(ordinary.isLibrary, "a readable non-matching ID must beat the name Library")

        let legacyWithoutID = parseContextQueue("Library\n1\n1\n1")
        XCTAssertTrue(legacyWithoutID.isLibrary, "the name fallback remains for legacy reads without an ID")

        let identityUnavailable = parseContextQueue(
            raw.replacingOccurrences(of: "Bibliothèque", with: "Library"),
            mainLibraryPlaylistID: nil
        )
        XCTAssertFalse(identityUnavailable.isMainLibrary)
        XCTAssertTrue(identityUnavailable.isLibrary,
                      "main-ID failure keeps the safe legacy fallback even when the current ID is readable")

        let localizedIdentityUnavailable = parseContextQueue(raw, mainLibraryPlaylistID: nil)
        XCTAssertFalse(localizedIdentityUnavailable.isLibrary,
                       "a localized name cannot be guessed when the main-library identity is unavailable")
    }

    func testSnapshotEqualityIncludesLibraryIdentity() {
        let plain = NowPlayingSnapshot(outcome: .stopped, history: [], surrounding: [])
        var library = plain
        library.contextIsLibrary = true
        XCTAssertNotEqual(plain, library)
        var knownNotLibrary = plain
        knownNotLibrary.contextIsLibrary = false
        XCTAssertNotEqual(plain, knownNotLibrary, "unknown and explicitly not-library must remain distinct")
    }

    func testGeniusClearAcceptsIdentityBasedLibraryContext() {
        XCTAssertFalse(geniusShouldClear(elapsedSinceTrigger: 10, hasAppQueue: false,
                                         contextName: "Bibliothèque", contextIsLibrary: true))
        XCTAssertTrue(geniusShouldClear(elapsedSinceTrigger: 10, hasAppQueue: false,
                                        contextName: "Friday Mix", contextIsLibrary: false))
        XCTAssertTrue(geniusShouldClear(elapsedSinceTrigger: 10, hasAppQueue: false,
                                        contextName: "Library", contextIsLibrary: false),
                      "an explicit identity result must beat the legacy name fallback")
        XCTAssertFalse(geniusShouldClear(elapsedSinceTrigger: 10, hasAppQueue: false,
                                         contextName: "Library"),
                       "callers without identity information keep the legacy fallback")
    }

    func testPlaylistFetchRefusesInternalMarkersWithoutExternalCalls() {
        for marker in [mainLibraryQueueSource, persistentIDQueueSource] {
            let result = withTripwire {
                _ = fetchPlaylistTracks(backend: AppleScriptBackend(), playlist: marker)
            }
            XCTAssertTrue(result.calls.isEmpty, "marker \(marker) reached an external call")
        }
    }
}
