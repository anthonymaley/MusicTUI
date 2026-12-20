// tools/music/Tests/MusicTests/LibraryAddConsentScanTests.swift
//
// R1, mechanically: a consent can be MINTED only at the named sites, the
// Companion write transports are reached only through their consent-checking
// wrappers, and the raw write primitives appear only where the inventory says.
// Reading source is not running it; these pin WHERE things may happen, and
// the boundary and sweep tests pin what happens there.
import XCTest
@testable import music

final class LibraryAddConsentScanTests: XCTestCase {

    private var sources: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
    }

    /// Every Swift file under Sources, by path relative to it, with comments
    /// stripped line by line (a `//` comment naming a call is not a call).
    private func code() throws -> [(path: String, lines: [(number: Int, text: String)])] {
        let root = sources
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var out: [(String, [(Int, String)])] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let relative = String(url.path.dropFirst(root.path.count + 1))
            let text = try String(contentsOf: url, encoding: .utf8)
            let lines = text.components(separatedBy: "\n").enumerated().map { index, line -> (Int, String) in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { return (index + 1, "") }
                return (index + 1, line)
            }
            out.append((relative, lines))
        }
        XCTAssertGreaterThan(out.count, 100, "the scan found too few sources: \(root.path)")
        return out
    }

    private func sites(matching pattern: String) throws -> [String] {
        let regex = try NSRegularExpression(pattern: pattern)
        var found: [String] = []
        for file in try code() {
            for line in file.lines {
                let range = NSRange(line.text.startIndex..., in: line.text)
                if regex.firstMatch(in: line.text, range: range) != nil { found.append("\(file.path):\(line.number)") }
            }
        }
        return found
    }

    private func files(_ sites: [String]) -> Set<String> {
        Set(sites.map { String($0.split(separator: ":")[0]) })
    }

    // MARK: Minting

    /// `LibraryAddConsent(` is only ever the private init, in its own file.
    func testTheConsentIsConstructedOnlyInsideItsOwnFile() throws {
        let direct = try sites(matching: #"LibraryAddConsent\("#)
            .filter { !$0.hasPrefix("Library/LibraryAddConsent.swift") }
        XCTAssertEqual(direct, [], "constructed outside the named constructors: \(direct)")
    }

    /// The explicit-command constructor: only the commands whose purpose is a
    /// library or playlist write.
    func testExplicitCommandConsentsAreMintedOnlyByTheExplicitCommands() throws {
        let found = try sites(matching: #"\.explicitCommand\("#).filter { !$0.hasPrefix("Library/LibraryAddConsent.swift") }
        XCTAssertFalse(found.isEmpty)
        XCTAssertTrue(files(found).isSubset(of: [
            "Commands/AddCommand.swift",           // music add
            "Commands/PlaylistCommands.swift",     // playlist create/add/create-from/temp
            "Commands/MixCommand.swift",           // music mix
            "Commands/DiscoveryCommands.swift",    // the similar/suggest/new-releases picker's a and c
        ]), "explicitCommand minted elsewhere: \(found)")
    }

    /// The prompt's [A]: only the TUI's consent prompt
    /// (`TUI/AddConsentPrompt.swift`), once.
    func testPromptConsentsAreMintedOnlyByTheConsentPrompt() throws {
        let found = try sites(matching: #"\.fromConsentPrompt\("#).filter { !$0.hasPrefix("Library/LibraryAddConsent.swift") }
        XCTAssertEqual(files(found), ["TUI/AddConsentPrompt.swift"], "fromConsentPrompt minted elsewhere: \(found)")
        XCTAssertEqual(found.count, 1, "\(found)")
    }

    /// Option B (B4): no new play reaches the legacy Discover copy machinery.
    /// Its entry points stay for old journal entries (Phase 3 retires them)
    /// and are called from nowhere in Sources but their own files.
    func testNoSourceStartsALegacyDiscoverCopyOrContainer() throws {
        for (entry, home) in [("requestSpanDACPlay(", "TUI/DiscoverLifecycle.swift"),
                              ("requestPlay(title:", "TUI/DiscoverLifecycle.swift"),
                              ("runCopyPlay(", "TUI/DiscoverLifecycle.swift"),
                              ("reserveCopyPlay(", "TUI/DiscoverLifecycle.swift"),
                              ("discoverCopyPhaseA(", "TUI/DiscoverFromHereWiring.swift"),
                              ("playAlbumOnRoute(", "")] {
            let found = try sites(matching: NSRegularExpression.escapedPattern(for: entry))
            let elsewhere = found.filter { !$0.hasPrefix(home + ":") || home.isEmpty }
                .filter { !(entry == "reserveCopyPlay(" && $0.hasPrefix("TUI/DiscoverFromHereWiring.swift")) }
            XCTAssertEqual(elsewhere, [], "\(entry) is reached by a play: \(elsewhere)")
        }
    }

    /// `--add-to-library`: only the CLI play paths that read the flag.
    func testFlagConsentsAreMintedOnlyByTheCLIPlayPaths() throws {
        let found = try sites(matching: #"\.fromAddToLibraryFlag\("#).filter { !$0.hasPrefix("Library/LibraryAddConsent.swift") }
        XCTAssertFalse(found.isEmpty)
        XCTAssertTrue(files(found).isSubset(of: ["Commands/CLILibraryConsent.swift",
                                                 "Commands/CLIMusicTUICataloguePlay.swift"]),
                      "fromAddToLibraryFlag minted elsewhere: \(found)")
    }

    // MARK: The boundary cannot be stepped around

    /// The Companion write transports are called only by their consent-checking
    /// wrappers (and implemented by their conformers).
    func testCompanionWriteTransportsAreReachedOnlyThroughTheirWrappers() throws {
        for (op, allowed) in [
            ("sendLibraryAdd", Set(["TUI/SpanDACPlayPaths.swift", "TUI/SpanDACLibraryAdd.swift"])),
            ("sendEnsurePlaylist", Set(["TUI/SpanDACPlayPaths.swift", "TUI/SpanDACLibraryAdd.swift"])),
            ("sendAddCatalogPlaylist", Set(["TUI/DiscoverFromHereTypes.swift", "TUI/SpanDACCatalogPlaylist.swift"])),
        ] {
            let found = try sites(matching: op + #"\("#)
            XCTAssertTrue(files(found).isSubset(of: allowed), "\(op) reached outside its wrapper: \(found)")
        }
    }

    /// The raw write primitives exist only where the inventory places them.
    func testRawLibraryWritePrimitivesAppearOnlyAtInventoriedSites() throws {
        // `make new playlist`: the one consented helper, and the exempt
        // `__album__` container builder (plan Q1).
        let make = try sites(matching: #"make new playlist"#)
        XCTAssertEqual(files(make), ["Commands/PlaylistCommands.swift", "Backends/AlbumContainerBuilder.swift"],
                       "\(make)")
        // AppleScript `duplicate … to playlist`: the consented helper and the
        // exempt container builder.
        let duplicate = try sites(matching: #"duplicate (item|track|t) .*to playlist"#)
        XCTAssertEqual(files(duplicate), ["Backends/LibraryLookup.swift", "Backends/AlbumContainerBuilder.swift"],
                       "\(duplicate)")
        // REST POSTs: only RESTAPIBackend, whose three writes take a consent.
        let posts = try sites(matching: #"try await post\("#)
        XCTAssertEqual(files(posts), ["Backends/RESTAPIBackend.swift"], "\(posts)")
        XCTAssertEqual(posts.count, 3, "a new REST write appeared: \(posts)")
        // Companion write ops on the wire: only their clients.
        for op in ["slice.libraryAdd", "slice.libraryEnsurePlaylist", "slice.libraryAddPlaylist"] {
            let found = try sites(matching: #""op":\s*""# + NSRegularExpression.escapedPattern(for: op) + #"""#)
                .filter { !$0.contains("TUI/SpanDACLibraryAdd.swift") && !$0.contains("TUI/SpanDACCatalogPlaylist.swift") }
            XCTAssertEqual(found, [], "\(op) sent from outside its client")
        }
    }

    /// Radio and the DJ never reach a library write (stations and the library
    /// DJs never need a consent; the catalogue DJ plays on Companion only).
    func testRadioAndTheDJReachNoLibraryWrite() throws {
        let writes = #"(\.add\(catalogueIDs|ensurePlaylist|addCatalogPlaylist|addToLibrary\(songIDs|createPlaylist\(name|addTracksToPlaylist|duplicateLibraryTrack|createEmptyPlaylistViaAppleScript)"#
        let found = try sites(matching: writes).filter {
            $0.hasPrefix("DJ/") || $0.hasPrefix("TUI/Shell/RadioScene.swift") || $0.hasPrefix("Commands/RadioCommands.swift")
                || $0.hasPrefix("TUI/Shell/DJHost.swift")
        }
        XCTAssertEqual(found, [])
    }
}
