// tools/music/Tests/MusicTests/DJExpandedTests.swift
//
// Phase 2.3: Expanded on-device Apple Intelligence DJ tests — schema validation,
// multi-artist mixes (with multi-step disambiguation pickers & balanced sampling),
// era/decade library mixes, and honest mood/energy library mixes.
// No live AppleScript, no real Companion sockets, no real FoundationModels calls.
import XCTest
#if canImport(FoundationModels)
import FoundationModels
#endif
@testable import music

private final class ExpandedScriptedBackend: DJModelBackend, @unchecked Sendable {
    var result: Result<DJRawCard, DJBackendError>
    init(_ card: DJRawCard) { self.result = .success(card) }
    func currentAvailability() -> DJUnavailable? { nil }
    func classify(_ prompt: String) async throws -> DJRawCard { try result.get() }
}

private final class FixedDJReader: DJReader, @unchecked Sendable {
    let reading: DJReading
    init(_ reading: DJReading) { self.reading = reading }
    func read(_ prompt: String) async -> DJReading { reading }
}

private struct IdentityShuffle: DJShuffling {
    func shuffled<T>(_ items: [T]) -> [T] { items }
}

private final class FakeMultiCatalogue: DJCatalogue {
    var albumsByArtist: [String: Result<ArtistAlbums, Error>] = [:]
    var tracksByAlbum: [String: Result<[DiscoverItem], Error>] = [:]
    var searchByTerm: [String: CatalogueSearchResults] = [:]
    var requestedLimits: [String: Int] = [:]

    func browseCatalogue(term: String, limit: Int) throws -> CatalogueSearchResults {
        searchByTerm[term] ?? CatalogueSearchResults(artists: [], albums: [], songs: [],
                                                     artistsServed: true, artistsNote: nil)
    }

    func artistAlbums(artistID: String, limit: Int) throws -> ArtistAlbums {
        requestedLimits[artistID] = limit
        guard let res = albumsByArtist[artistID] else { return ArtistAlbums(albums: [], more: false) }
        return try res.get()
    }

    func containerTracks(for item: DiscoverItem) throws -> [DiscoverItem] {
        guard let res = tracksByAlbum[item.id] else { return [] }
        return try res.get()
    }
}

final class DJExpandedTests: XCTestCase {

    private let fs = "\u{1F}"
    private let rs = "\u{1E}"

    private func pid(_ n: Int) -> String { String(format: "%016X", n) }

    private func artistHit(_ id: String, _ name: String) -> CatalogueHit {
        CatalogueHit(kind: .artist, id: id, title: name, subtitle: nil, album: nil)
    }

    private func albumHit(_ id: String, _ title: String, _ artist: String) -> CatalogueHit {
        CatalogueHit(kind: .album, id: id, title: title, subtitle: artist, album: nil)
    }

    private func trackItem(_ id: String, _ title: String, _ artist: String, available: Bool = true) -> DiscoverItem {
        DiscoverItem(id: id, name: title, subtitle: artist, url: nil, artworkURL: nil,
                     detail: .song,
                     length: available ? .milliseconds(180_000) : .null)
    }

    private func makeRouting(mode: PlaybackMode, accepted: Bool,
                             dataTransport: ((String, String) throws -> String)? = nil,
                             outputTransport: ((String, String) throws -> String)? = nil) -> RoutingCoordinator {
        let defaultTransport: (String, String) throws -> String = { _, _ in
            #"{"ok":true,"op":"slice.status","status":{"playback":"idle","contract":3,"authorization":"authorized","capabilities":["search.artist","slice.artistAlbums","slice.queue"]}}"#
        }
        let macData = dataTransport ?? defaultTransport
        let out = outputTransport ?? macData
        let dir = NSTemporaryDirectory() + "dj-exp-route-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        let store = PlaybackModeStore(path: dir + "/mode.json")
        store.set(mode)
        let dataStore = DataProviderStore(path: dir + "/data.json")
        if accepted { _ = dataStore.accept() }
        return RoutingCoordinator(
            store: store,
            surface: .tui,
            dataStore: dataStore,
            makeSourceFor: { m in
                m.networkSourceID == nil
                    ? SourceAppClient(path: "/nonexistent-mac", transport: macData)
                    : SourceAppClient(path: "/nonexistent-net", transport: out)
            },
            makeDataClient: { SourceAppClient(path: "/nonexistent-mac", transport: macData) },
            starter: NeverStartsMacSpanDAC()
        )
    }

    private func waitHost(_ host: DJHost, until predicate: () -> Bool, timeout: TimeInterval = 3.0) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            _ = host.tick()
            if predicate() { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
        _ = host.tick()
    }

    // MARK: - 1. Schema & Card Validation

    func testDynamicGenerationSchemaBuildsCleanlyOnMacOS26() throws {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            _ = try DJModelSchema.make()
            XCTAssertEqual(DJModelSchema.kinds,
                           ["artistMix", "multiArtistMix", "albumMix", "genreMix", "genreUnheard", "eraMix", "moodMix", "unsupported"])
            XCTAssertEqual(DJModelSchema.moods.count, DJMood.allCases.count)

            // Verify real GeneratedContent property extraction for optional String?, [String]?, Int? (I9).
            let multiJSON = try GeneratedContent(json: #"{"kind":"multiArtistMix","artist":null,"artists":["Fouk","Floating Points"],"genre":null,"startYear":null,"endYear":null,"mood":null}"#)
            let decodedMulti = try DJAppleBackend.decode(multiJSON)
            XCTAssertEqual(DJCard.validated(decodedMulti, currentYear: 2026),
                           DJCard(kind: .multiArtistMix, artists: ["Fouk", "Floating Points"]))

            let eraJSON = try GeneratedContent(json: #"{"kind":"eraMix","artist":null,"artists":null,"genre":"Trip Hop","startYear":1990,"endYear":1999,"mood":null}"#)
            let decodedEra = try DJAppleBackend.decode(eraJSON)
            XCTAssertEqual(DJCard.validated(decodedEra, currentYear: 2026),
                           DJCard(kind: .eraMix, genre: "Trip Hop", startYear: 1990, endYear: 1999))

            let moodJSON = try GeneratedContent(json: #"{"kind":"moodMix","artist":null,"artists":null,"genre":null,"startYear":null,"endYear":null,"mood":"lateNight"}"#)
            let decodedMood = try DJAppleBackend.decode(moodJSON)
            XCTAssertEqual(DJCard.validated(decodedMood, currentYear: 2026),
                           DJCard(kind: .moodMix, mood: .lateNight))

            let unsupportedJSON = try GeneratedContent(json: #"{"kind":"unsupported","artist":null,"artists":null,"genre":null,"startYear":null,"endYear":null,"mood":null}"#)
            XCTAssertEqual(DJCard.validated(try DJAppleBackend.decode(unsupportedJSON), currentYear: 2026), .unsupported)

            // Also verify OMITTED optional keys (not merely explicit JSON null)!
            let omittedEraJSON = try GeneratedContent(json: #"{"kind":"eraMix","startYear":1980,"endYear":1989}"#)
            XCTAssertEqual(DJCard.validated(try DJAppleBackend.decode(omittedEraJSON), currentYear: 2026),
                           DJCard(kind: .eraMix, genre: nil, startYear: 1980, endYear: 1989))
        }
        #endif
    }

    func testMultiArtistCardValidationDedupCollapseAndBounds() {
        let valid = DJCard.validated(DJRawCard(kind: "multiArtistMix",
                                               artists: ["  Fouk ", "Floating Points"],
                                               genre: "House", startYear: 1990),
                                     currentYear: 2026)
        XCTAssertEqual(valid, DJCard(kind: .multiArtistMix, artists: ["Fouk", "Floating Points"]))

        // Duplicate normalized artists collapse to single artistMix.
        let collapsed = DJCard.validated(DJRawCard(kind: "multiArtistMix",
                                                   artists: ["The Beatles", "beatles"]),
                                         currentYear: 2026)
        XCTAssertEqual(collapsed, DJCard(kind: .artistMix, artist: "The Beatles"))

        // Upper bound (5) accepted; 6 rejected.
        let five = DJCard.validated(DJRawCard(kind: "multiArtistMix",
                                              artists: ["A", "B", "C", "D", "E"]),
                                    currentYear: 2026)
        XCTAssertEqual(five.kind, .multiArtistMix)
        XCTAssertEqual(five.artists.count, 5)
        let six = DJCard.validated(DJRawCard(kind: "multiArtistMix",
                                             artists: ["A", "B", "C", "D", "E", "F"]),
                                   currentYear: 2026)
        XCTAssertEqual(six, .unsupported)

        // Raw array bounds enforced BEFORE deduplication (I6):
        // 1-element array rejected; 6-element array with duplicate rejected.
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "multiArtistMix", artists: ["Fouk"]), currentYear: 2026), .unsupported)
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "multiArtistMix",
                                                  artists: ["A", "B", "C", "D", "E", "a"]), currentYear: 2026), .unsupported)

        // Malformed / control-character / empty entry fails whole card closed.
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "multiArtistMix", artists: [])), .unsupported)
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "multiArtistMix", artists: ["Fouk", "   "])), .unsupported)
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "multiArtistMix", artists: ["Fouk", "Bad\u{1B}[31m"])), .unsupported)
    }

    func testEraCardValidationBoundsOptionalGenreAndRejection() {
        let decadeWithGenre = DJCard.validated(DJRawCard(kind: "eraMix", artist: "Ignored",
                                                         genre: " Trip Hop ", startYear: 1990, endYear: 1999),
                                               currentYear: 2026)
        XCTAssertEqual(decadeWithGenre, DJCard(kind: .eraMix, genre: "Trip Hop", startYear: 1990, endYear: 1999))

        let decadeOnly = DJCard.validated(DJRawCard(kind: "eraMix", genre: "   ", startYear: 1980, endYear: 1989),
                                          currentYear: 2026)
        XCTAssertEqual(decadeOnly, DJCard(kind: .eraMix, genre: nil, startYear: 1980, endYear: 1989))

        let singleYear = DJCard.validated(DJRawCard(kind: "eraMix", startYear: 1994, endYear: 1994),
                                          currentYear: 2026)
        XCTAssertEqual(singleYear, DJCard(kind: .eraMix, startYear: 1994, endYear: 1994))

        // Invalid bounds fail closed.
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "eraMix", startYear: 1999, endYear: 1990), currentYear: 2026), .unsupported)
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "eraMix", startYear: 1899, endYear: 1920), currentYear: 2026), .unsupported)
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "eraMix", startYear: 2020, endYear: 2028), currentYear: 2026), .unsupported)
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "eraMix", startYear: 1900, endYear: 2010), currentYear: 2026), .unsupported)
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "eraMix", startYear: 1990, endYear: nil), currentYear: 2026), .unsupported)
        // Control characters in optional genre fail closed instead of silently vanishing.
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "eraMix", genre: "Jazz\u{1B}[0m", startYear: 1990, endYear: 1999), currentYear: 2026), .unsupported)
    }

    func testMoodCardValidationAllowlistAliasesAndRejection() {
        for m in DJMood.allCases {
            let card = DJCard.validated(DJRawCard(kind: "moodMix", mood: m.rawValue))
            XCTAssertEqual(card, DJCard(kind: .moodMix, mood: m))
        }
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "moodMix", genre: "Jazz", mood: "late_night")),
                       DJCard(kind: .moodMix, genre: "Jazz", mood: .lateNight))
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "moodMix", mood: "Late Night")),
                       DJCard(kind: .moodMix, mood: .lateNight))
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "moodMix", mood: "spooky")), .unsupported)
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "moodMix", mood: nil)), .unsupported)
        XCTAssertEqual(DJCard.validated(DJRawCard(kind: "moodMix", genre: "Bad\u{07}", mood: "chill")), .unsupported)
    }

    func testSimilarityAndNegationGuardAppliesToAllExpandedKinds() async {
        let cases: [(String, DJRawCard)] = [
            ("chill music like Bonobo", DJRawCard(kind: "moodMix", mood: "chill")),
            ("a mix like Bonobo", DJRawCard(kind: "moodMix", mood: "chill")),
            ("90s rock without Nirvana", DJRawCard(kind: "eraMix", genre: "Rock", startYear: 1990, endYear: 1999)),
            ("90s rock, not Nirvana", DJRawCard(kind: "eraMix", genre: "Rock", startYear: 1990, endYear: 1999)),
            ("chill jazz, no vocals", DJRawCard(kind: "moodMix", genre: "Jazz", mood: "chill")),
            ("mix of Radiohead and not Coldplay", DJRawCard(kind: "multiArtistMix", artists: ["Radiohead", "Coldplay"])),
            ("Radiohead and  not Coldplay", DJRawCard(kind: "multiArtistMix", artists: ["Radiohead", "Coldplay"])),
            ("anything but 80s pop", DJRawCard(kind: "eraMix", genre: "Pop", startYear: 1980, endYear: 1989)),
        ]
        for (prompt, raw) in cases {
            let reading = await DJBackedReader(backend: ExpandedScriptedBackend(raw)).read(prompt)
            XCTAssertEqual(reading, .card(.unsupported), "Expected unsupported for: \(prompt)")
        }
        // Negative controls: real names containing "No" / "Nothing But" / "Not" still pass,
        // including after commas in multi-artist lists (I8-R2)!
        let allowedCases: [(String, DJRawCard)] = [
            ("mix of No Doubt and Nothing But Thieves",
             DJRawCard(kind: "multiArtistMix", artists: ["No Doubt", "Nothing But Thieves"])),
            ("Radiohead, No Doubt and Portishead",
             DJRawCard(kind: "multiArtistMix", artists: ["Radiohead", "No Doubt", "Portishead"])),
            ("Fouk, No Doubt",
             DJRawCard(kind: "multiArtistMix", artists: ["Fouk", "No Doubt"])),
            ("Bonobo, Not Waving",
             DJRawCard(kind: "multiArtistMix", artists: ["Bonobo", "Not Waving"])),
            ("Bonobo and Not Waving",
             DJRawCard(kind: "multiArtistMix", artists: ["Bonobo", "Not Waving"])),
        ]
        for (prompt, raw) in allowedCases {
            let reading = await DJBackedReader(backend: ExpandedScriptedBackend(raw)).read(prompt)
            guard case .card(let card) = reading else { return XCTFail("Expected card for \(prompt), got \(reading)") }
            XCTAssertEqual(card.kind, .multiArtistMix, prompt)
        }
        // Comma negation outside a validated artist name is still rejected.
        let commaReject = await DJBackedReader(backend: ExpandedScriptedBackend(
            DJRawCard(kind: "artistMix", artist: "Radiohead"))
        ).read("Radiohead, not Coldplay")
        XCTAssertEqual(commaReject, .card(.unsupported))
    }

    // MARK: - 2. Multi-Artist Mix Builder, Picker & Host Fencing

    func testMultiArtistMixBalancesProlificAndSmallArtistsAndDedupsCollabsAndTitles() throws {
        XCTAssertEqual(djJoinArtistNames(["A"]), "A")
        XCTAssertEqual(djJoinArtistNames(["Fouk", "Floating Points"]), "Fouk & Floating Points")
        XCTAssertEqual(djJoinArtistNames(["A", "B", "C"]), "A, B & C")

        let cat = FakeMultiCatalogue()
        let a1 = artistHit("ar1", "Fouk")
        let a2 = artistHit("ar2", "Floating Points")
        cat.albumsByArtist["ar1"] = .success(ArtistAlbums(albums: [albumHit("al1", "Fouk LP", "Fouk")], more: true))
        cat.albumsByArtist["ar2"] = .success(ArtistAlbums(albums: [albumHit("al2", "FP LP", "Floating Points")], more: false))
        // Fouk has 40 tracks + 1 unavailable + 1 repeated title; FP has 5 tracks (including 1 collab track id shared with Fouk).
        var foukTracks = (1...40).map { trackItem("f\($0)", "Fouk Track \($0)", "Fouk") }
        foukTracks.append(trackItem("f-unavail", "Ghost", "Fouk", available: false))
        foukTracks.append(trackItem("f-dup-title", "Fouk Track 1", "Fouk"))
        foukTracks.append(trackItem("collab-1", "Shared Jam", "Fouk & Floating Points"))
        cat.tracksByAlbum["al1"] = .success(foukTracks)

        let fpTracks = [
            trackItem("collab-1", "Shared Jam", "Fouk & Floating Points"),
            trackItem("fp1", "FP Track 1", "Floating Points"),
            trackItem("fp2", "FP Track 2", "Floating Points"),
            trackItem("fp3", "FP Track 3", "Floating Points"),
            trackItem("fp4", "FP Track 4", "Floating Points"),
            trackItem("f-unavail", "Ghost", "Floating Points", available: false), // shared unavailable ID counted once
        ]
        cat.tracksByAlbum["al2"] = .success(fpTracks)

        let mix = try djBuildMultiArtistMix(artists: [a1, a2], catalogue: cat,
                                            shuffler: IdentityShuffle(), isCurrent: { true })
        XCTAssertEqual(cat.requestedLimits["ar1"], DJArtistMix.multiArtistAlbumLimit)
        XCTAssertEqual(cat.requestedLimits["ar2"], DJArtistMix.multiArtistAlbumLimit)
        XCTAssertTrue(mix.isMultiArtist)
        XCTAssertEqual(mix.artistName, "Fouk & Floating Points")
        // 40 Fouk + 1 collab + 4 FP = 45 unique playable songs (all 4 FP tracks included, never drowned out!).
        XCTAssertEqual(mix.ids.count, 45)
        XCTAssertEqual(Set(mix.ids).count, 45)
        XCTAssertEqual(Set(mix.rows.map(\.title)).count, 45)
        XCTAssertTrue(mix.ids.contains("fp1") && mix.ids.contains("fp4"))
        XCTAssertEqual(mix.unavailable, 1, "Shared unavailable track ID must not be double-counted")
        XCTAssertEqual(mix.repeatedTitles, 1)
        XCTAssertTrue(mix.moreAlbums)
        XCTAssertTrue(mix.line.contains("first \(DJArtistMix.multiArtistAlbumLimit) albums per artist"))

        // Equal large artists (40 each) -> balanced 25 + 25 = 50 cap!
        let cat2 = FakeMultiCatalogue()
        cat2.albumsByArtist["ar1"] = .success(ArtistAlbums(albums: [albumHit("al1", "A1", "A")], more: false))
        cat2.albumsByArtist["ar2"] = .success(ArtistAlbums(albums: [albumHit("al2", "B1", "B")], more: false))
        cat2.tracksByAlbum["al1"] = .success((1...40).map { trackItem("a\($0)", "A \($0)", "A") })
        cat2.tracksByAlbum["al2"] = .success((1...40).map { trackItem("b\($0)", "B \($0)", "B") })
        let balanced = try djBuildMultiArtistMix(artists: [artistHit("ar1", "A"), artistHit("ar2", "B")],
                                                 catalogue: cat2, shuffler: IdentityShuffle(), isCurrent: { true })
        XCTAssertEqual(balanced.ids.count, 50)
        XCTAssertEqual(balanced.ids.filter { $0.hasPrefix("a") }.count, 25)
        XCTAssertEqual(balanced.ids.filter { $0.hasPrefix("b") }.count, 25)

        // If any artist yields zero playable songs (including malformed duration or non-song rows, I1), fail closed.
        cat2.tracksByAlbum["al2"] = .success([
            DiscoverItem(id: "b-mal", name: "Bad", subtitle: "B", url: nil, artworkURL: nil,
                         detail: .song, length: .malformed),
            DiscoverItem(id: "b-alb", name: "NotASong", subtitle: "B", url: nil, artworkURL: nil,
                         detail: .album(trackCount: 10, year: nil, genre: nil), length: .absent),
        ])
        XCTAssertThrowsError(try djBuildMultiArtistMix(artists: [artistHit("ar1", "A"), artistHit("ar2", "B")],
                                                       catalogue: cat2, shuffler: IdentityShuffle(), isCurrent: { true })) {
            XCTAssertEqual($0 as? DJArtistMixError, .noSongs(artist: "B"))
        }
        // Single-artist builder applies the exact same non-song / malformed rejection (I1).
        XCTAssertThrowsError(try djBuildArtistMix(artist: artistHit("ar2", "B"),
                                                  catalogue: cat2, shuffler: IdentityShuffle(), isCurrent: { true })) {
            XCTAssertEqual($0 as? DJArtistMixError, .noSongs(artist: "B"))
        }
    }

    func testMultiArtistExactTitleCoverageAvoidableImpossibleAndCollabAndPickerDisambiguation() throws {
        // B1 avoidable collision: Alpha has ["Intro" (1), "Blue" (2)], Beta has ["Intro" (3)].
        // Both input orders [Alpha, Beta] AND [Beta, Alpha] must include BOTH artists!
        let cat = FakeMultiCatalogue()
        let alpha = artistHit("ar-a", "Alpha")
        let beta = artistHit("ar-b", "Beta")
        cat.albumsByArtist["ar-a"] = .success(ArtistAlbums(albums: [albumHit("al-a", "A LP", "Alpha")], more: false))
        cat.albumsByArtist["ar-b"] = .success(ArtistAlbums(albums: [albumHit("al-b", "B LP", "Beta")], more: false))
        cat.tracksByAlbum["al-a"] = .success([trackItem("1", "Intro", "Alpha"), trackItem("2", "Blue", "Alpha")])
        cat.tracksByAlbum["al-b"] = .success([trackItem("3", "Intro", "Beta")])

        for pair in [[alpha, beta], [beta, alpha]] {
            let mix = try djBuildMultiArtistMix(artists: pair, catalogue: cat,
                                                shuffler: IdentityShuffle(), isCurrent: { true })
            XCTAssertEqual(Set(mix.ids), ["2", "3"], "Both Alpha (Blue) and Beta (Intro) must be represented")
            XCTAssertEqual(Set(mix.rows.map(\.title)), ["Blue", "Intro"])
            XCTAssertEqual(mix.artistIDs, pair.map(\.id))
        }

        // B1 impossible collision: Alpha has only "Intro" (1), Beta has only "Intro" (3) -> fail closed!
        cat.tracksByAlbum["al-a"] = .success([trackItem("1", "Intro", "Alpha")])
        XCTAssertThrowsError(try djBuildMultiArtistMix(artists: [alpha, beta], catalogue: cat,
                                                       shuffler: IdentityShuffle(), isCurrent: { true })) {
            XCTAssertEqual($0 as? DJArtistMixError, .conflictingTitles(artists: "Alpha & Beta"))
        }

        // B1 genuine collaboration (same track ID shared by both artists) covers both artists cleanly.
        let shared = trackItem("collab-99", "Together", "Alpha & Beta")
        cat.tracksByAlbum["al-a"] = .success([shared])
        cat.tracksByAlbum["al-b"] = .success([shared])
        let collabMix = try djBuildMultiArtistMix(artists: [alpha, beta], catalogue: cat,
                                                  shuffler: IdentityShuffle(), isCurrent: { true })
        XCTAssertEqual(collabMix.ids, ["collab-99"])

        // B1-R2: Competing solo + collaboration candidates with the SAME title ("Intro")
        // must succeed in ALL 4 candidate orderings AND both artist orderings!
        let soloA = trackItem("A", "Intro", "Alpha")
        let soloB = trackItem("B", "Intro", "Beta")
        let collabC = trackItem("C", "Intro", "Alpha & Beta")
        for alphaOrder in [[soloA, collabC], [collabC, soloA]] {
            for betaOrder in [[soloB, collabC], [collabC, soloB]] {
                cat.tracksByAlbum["al-a"] = .success(alphaOrder)
                cat.tracksByAlbum["al-b"] = .success(betaOrder)
                for pair in [[alpha, beta], [beta, alpha]] {
                    let mix = try djBuildMultiArtistMix(artists: pair, catalogue: cat,
                                                        shuffler: IdentityShuffle(), isCurrent: { true })
                    XCTAssertEqual(mix.ids, ["C"], "Shared collaboration C must not be pruned by solo A/B")
                }
            }
        }

        // I7 picker disambiguation: unique title unchanged; duplicate titles get subtitle or [id].
        let unique = [artistHit("1", "Fouk"), artistHit("2", "Floating Points")]
        XCTAssertEqual(djPickerRowLabel(unique[0], in: unique), "Fouk")
        let dupNoSub = [artistHit("ar-1", "Fouk"), artistHit("ar-2", "Fouk")]
        XCTAssertEqual(djPickerRowLabel(dupNoSub[0], in: dupNoSub), "Fouk [ar-1]")
        XCTAssertEqual(djPickerRowLabel(dupNoSub[1], in: dupNoSub), "Fouk [ar-2]")
        let dupWithSub = [
            CatalogueHit(kind: .artist, id: "ar-1", title: "Nirvana", subtitle: "US Grunge", album: nil),
            CatalogueHit(kind: .artist, id: "ar-2", title: "Nirvana", subtitle: "UK 60s", album: nil),
        ]
        XCTAssertEqual(djPickerRowLabel(dupWithSub[0], in: dupWithSub), "Nirvana \u{2014} US Grunge")
        XCTAssertEqual(djPickerRowLabel(dupWithSub[1], in: dupWithSub), "Nirvana \u{2014} UK 60s")
    }

    func testDJHostMultiArtistTwoStepPickerAndRoutingFences() throws {
        // Companion data + Companion output: Artist 1 ambiguous -> picker ("Enter to continue"),
        // Artist 2 resolves directly -> builds and plays balanced mix via slice.queue!
        let lock = NSLock()
        var queuedIDs: [String] = []
        let rc = makeRouting(mode: .source, accepted: true, dataTransport: { _, line in
            if line.contains("\"slice.status\"") {
                return #"{"ok":true,"op":"slice.status","status":{"playback":"idle","contract":3,"authorization":"authorized","capabilities":["search.artist","slice.artistAlbums","slice.queue"]}}"#
            }
            if line.contains("\"slice.search\""), line.contains("Fouk") {
                return #"{"ok":true,"op":"slice.search","records":[{"kind":"artist","id":"ar-fouk-1","title":"Fouk"},{"kind":"artist","id":"ar-fouk-2","title":"Fouk"}]}"#
            }
            if line.contains("\"slice.search\""), line.contains("Floating Points") {
                return #"{"ok":true,"op":"slice.search","records":[{"kind":"artist","id":"ar-fp","title":"Floating Points"}]}"#
            }
            if line.contains("\"slice.artistAlbums\""), line.contains("ar-fouk-2") {
                return #"{"ok":true,"op":"slice.artistAlbums","records":[{"kind":"album","id":"al-f","title":"Fouk EP","subtitle":"Fouk"}],"more":false}"#
            }
            if line.contains("\"slice.artistAlbums\""), line.contains("ar-fp") {
                return #"{"ok":true,"op":"slice.artistAlbums","records":[{"kind":"album","id":"al-fp","title":"Crush","subtitle":"Floating Points"}],"more":false}"#
            }
            if line.contains("\"slice.containerTracks\""), line.contains("\"al-f\"") {
                return #"{"ok":true,"op":"slice.containerTracks","items":[{"id":"t-f1","kind":"song","name":"Kill Frenzy","subtitle":"Fouk","duration_ms":210000}]}"#
            }
            if line.contains("\"slice.containerTracks\""), line.contains("\"al-fp\"") {
                return #"{"ok":true,"op":"slice.containerTracks","items":[{"id":"t-fp1","kind":"song","name":"LesAlpx","subtitle":"Floating Points","duration_ms":260000}]}"#
            }
            if line.contains("\"slice.queue\"") {
                if let data = line.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let ids = obj["ids"] as? [String] {
                    lock.lock(); queuedIDs = ids; lock.unlock()
                }
                return #"{"ok":true,"op":"slice.queue","queue_token":"tok-multi","skipped_unavailable":0}"#
            }
            return #"{"ok":false}"#
        })
        let status = StatusStore()
        let actions = ActionRunner(status: status)
        var seams = DJSeams()
        seams.reader = FixedDJReader(.card(DJCard(kind: .multiArtistMix, artists: ["Fouk", "Floating Points"])))
        seams.shuffler = IdentityShuffle()
        let host = DJHost(routing: rc, status: status, actions: actions, seams: seams)

        for ch in "mix of Fouk and Floating Points" { _ = host.handle(.char(ch)) }
        _ = host.handle(.enter)
        waitHost(host, until: { host.model.isPicking })
        guard case .pick(let picker) = host.model.stage else {
            return XCTFail("Expected multi-artist picker, got \(host.model.stage)")
        }
        XCTAssertEqual(picker.artist, "Fouk")
        XCTAssertEqual(picker.remainingArtists, ["Floating Points"])
        XCTAssertEqual(host.model.statusLine, "Which Fouk? \u{2191}\u{2193} to move, Enter to continue")

        // Move cursor to 2nd "Fouk" (`ar-fouk-2`) and confirm -> resolves Floating Points & plays!
        _ = host.handle(.down)
        _ = host.handle(.enter)
        waitHost(host, until: {
            if case .playing = host.model.stage { return true }
            return false
        })
        let drain = DispatchSemaphore(value: 0)
        actions.run("DrainMulti") { drain.signal() }
        XCTAssertEqual(drain.wait(timeout: .now() + 2.0), .success)
        lock.lock(); let ids = queuedIDs; lock.unlock()
        XCTAssertEqual(Set(ids), ["t-f1", "t-fp1"])
        XCTAssertEqual(rc.spanDACPlay()?.token, "tok-multi")

        // Music.app output with Companion data refuses multi-artist mix with djArtistMixSpanDACOnly.
        let musicOutRC = makeRouting(mode: .musicApp, accepted: true)
        let hostMusicOut = DJHost(routing: musicOutRC, status: StatusStore(),
                                  actions: ActionRunner(status: StatusStore()), seams: seams)
        for ch in "mix of a and b" { _ = hostMusicOut.handle(.char(ch)) }
        _ = hostMusicOut.handle(.enter)
        waitHost(hostMusicOut, until: { hostMusicOut.model.stage == .message(djArtistMixSpanDACOnly) })
        XCTAssertEqual(hostMusicOut.model.stage, .message(djArtistMixSpanDACOnly))

        // Open data refuses multi-artist mix with djArtistMixNeedsSpanDACData.
        let openRC = makeRouting(mode: .musicApp, accepted: false)
        let hostOpen = DJHost(routing: openRC, status: StatusStore(),
                              actions: ActionRunner(status: StatusStore()), seams: seams)
        for ch in "mix of a and b" { _ = hostOpen.handle(.char(ch)) }
        _ = hostOpen.handle(.enter)
        waitHost(hostOpen, until: { hostOpen.model.stage == .message(djArtistMixNeedsSpanDACData) })
        XCTAssertEqual(hostOpen.model.stage, .message(djArtistMixNeedsSpanDACData))
    }

    func testMultiArtistConsecutivePickersOutputSwitchFenceAndEraPlayRevocation() throws {
        // 1. Consecutive pickers for BOTH Artist 1 and Artist 2, plus output switch dropping picker.
        let lock = NSLock()
        var queuedIDs: [String] = []
        let rc = makeRouting(mode: .source, accepted: true, dataTransport: { _, line in
            if line.contains("\"slice.status\"") {
                return #"{"ok":true,"op":"slice.status","status":{"playback":"idle","contract":3,"authorization":"authorized","capabilities":["search.artist","slice.artistAlbums","slice.queue"]}}"#
            }
            if line.contains("\"slice.search\""), line.contains("Alpha") {
                return #"{"ok":true,"op":"slice.search","records":[{"kind":"artist","id":"ar-a1","title":"Alpha"},{"kind":"artist","id":"ar-a2","title":"Alpha"}]}"#
            }
            if line.contains("\"slice.search\""), line.contains("Beta") {
                return #"{"ok":true,"op":"slice.search","records":[{"kind":"artist","id":"ar-b1","title":"Beta"},{"kind":"artist","id":"ar-b2","title":"Beta"}]}"#
            }
            if line.contains("\"slice.artistAlbums\""), line.contains("\"ar-a1\"") {
                return #"{"ok":true,"op":"slice.artistAlbums","records":[{"kind":"album","id":"al-a","title":"A LP","subtitle":"Alpha"}],"more":false}"#
            }
            if line.contains("\"slice.artistAlbums\""), line.contains("\"ar-b2\"") {
                return #"{"ok":true,"op":"slice.artistAlbums","records":[{"kind":"album","id":"al-b","title":"B LP","subtitle":"Beta"}],"more":false}"#
            }
            if line.contains("\"slice.containerTracks\""), line.contains("\"al-a\"") {
                return #"{"ok":true,"op":"slice.containerTracks","items":[{"id":"t-a1","kind":"song","name":"A Song","subtitle":"Alpha","duration_ms":180000}]}"#
            }
            if line.contains("\"slice.containerTracks\""), line.contains("\"al-b\"") {
                return #"{"ok":true,"op":"slice.containerTracks","items":[{"id":"t-b1","kind":"song","name":"B Song","subtitle":"Beta","duration_ms":180000}]}"#
            }
            if line.contains("\"slice.queue\"") {
                if let data = line.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let ids = obj["ids"] as? [String] {
                    lock.lock(); queuedIDs = ids; lock.unlock()
                }
                return #"{"ok":true,"op":"slice.queue","queue_token":"tok-two","skipped_unavailable":0}"#
            }
            return #"{"ok":false}"#
        })
        let status = StatusStore()
        let actions = ActionRunner(status: status)
        var seams = DJSeams()
        seams.reader = FixedDJReader(.card(DJCard(kind: .multiArtistMix, artists: ["Alpha", "Beta"])))
        seams.shuffler = IdentityShuffle()
        let host = DJHost(routing: rc, status: status, actions: actions, seams: seams)

        for ch in "Alpha and Beta" { _ = host.handle(.char(ch)) }
        _ = host.handle(.enter)
        waitHost(host, until: { host.model.isPicking })
        XCTAssertEqual(host.model.statusLine, "Which Alpha? \u{2191}\u{2193} to move, Enter to continue")

        // Pick Alpha #1 -> advances to Beta picker ("Enter to play" since no more remaining!).
        _ = host.handle(.enter)
        waitHost(host, until: {
            if case .pick(let p) = host.model.stage, p.artist == "Beta" { return true }
            return false
        })
        XCTAssertEqual(host.model.statusLine, "Which Beta? \u{2191}\u{2193} to move, Enter to play")

        // Pick Beta #2 -> builds and plays!
        _ = host.handle(.down)
        _ = host.handle(.enter)
        waitHost(host, until: {
            if case .playing = host.model.stage { return true }
            return false
        })
        let drain = DispatchSemaphore(value: 0)
        actions.run("DrainTwo") { drain.signal() }
        XCTAssertEqual(drain.wait(timeout: .now() + 2.0), .success)
        lock.lock(); let ids = queuedIDs; lock.unlock()
        XCTAssertEqual(Set(ids), ["t-a1", "t-b1"])

        // 2. Output switch while multi-artist picker is open drops picker with djChangedLine.
        for ch in "Alpha and Beta" { _ = host.handle(.char(ch)) }
        _ = host.handle(.enter)
        waitHost(host, until: { host.model.isPicking })
        _ = try rc.switchMode(to: .musicApp, readiness: { .ready }, pauseOutgoing: { _ in true }, dropQueue: { _ in })
        _ = host.handle(.enter)
        XCTAssertEqual(host.model.stage, .message(djChangedLine))

        // 3. Leaving Now revokes a queued era play before it executes (DJPlayToken fence).
        let openRC = makeRouting(mode: .musicApp, accepted: false)
        let eraActions = ActionRunner(status: StatusStore())
        let gate = DispatchSemaphore(value: 0)
        eraActions.run("Hold") { _ = gate.wait(timeout: .now() + 2.0) }
        var playCalled = false
        var eraSeams = DJSeams()
        eraSeams.reader = FixedDJReader(.card(DJCard(kind: .eraMix, genre: "Jazz", startYear: 1990, endYear: 1999)))
        eraSeams.runScript = { _, _ in
            [self.pid(1), "Track", "Artist", "Album", "Jazz", "1995", self.pid(1)].joined(separator: self.fs) + "\n"
        }
        eraSeams.playFirst = { _ in playCalled = true; return true }
        eraSeams.shuffler = IdentityShuffle()
        let eraHost = DJHost(routing: openRC, status: StatusStore(), actions: eraActions, seams: eraSeams)
        for ch in "90s jazz" { _ = eraHost.handle(.char(ch)) }
        _ = eraHost.handle(.enter)
        waitHost(eraHost, until: {
            if case .playing = eraHost.model.stage { return true }
            return false
        })
        XCTAssertTrue(eraHost.revokePendingPlay())
        XCTAssertEqual(eraHost.model.stage, .message(djLeftNowLine))
        gate.signal()
        let eraDrain = DispatchSemaphore(value: 0)
        eraActions.run("DrainRevoked") { eraDrain.signal() }
        XCTAssertEqual(eraDrain.wait(timeout: .now() + 2.0), .success)
        XCTAssertFalse(playCalled, "Revoked era play must never invoke playFirst")
    }

    func testNetworkSourceDistinctTransportsAndPickerContinuationStampRace() throws {
        // I5 + B2: Production `.networkSource("ipad-1")` with DISTINCT Mac data transport
        // and iPad output transport, verifying:
        // 1. Mac receives search/artistAlbums/containerTracks (ZERO slice.queue).
        // 2. iPad receives exactly one slice.queue (ZERO catalogue reads).
        // 3. A concurrent playSerial bump in `beforePickerContinuation` (B2 race window)
        //    never adopts the newer stamp and issues ZERO queue calls!
        let lock = NSLock()
        var macOps: [String] = []
        var ipadOps: [String] = []
        var ipadQueuedIDs: [String] = []

        func parseOp(_ line: String) -> String {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let op = obj["op"] as? String else { return "" }
            return op
        }

        let macTransport: (String, String) throws -> String = { _, line in
            let op = parseOp(line)
            lock.lock(); macOps.append(op); lock.unlock()
            if op == "slice.status" {
                return #"{"ok":true,"op":"slice.status","status":{"playback":"idle","contract":3,"authorization":"authorized","capabilities":["search.artist","slice.artistAlbums","slice.queue"]}}"#
            }
            if op == "slice.search", line.contains("Fouk") {
                return #"{"ok":true,"op":"slice.search","records":[{"kind":"artist","id":"ar-f1","title":"Fouk"},{"kind":"artist","id":"ar-f2","title":"Fouk"}]}"#
            }
            if op == "slice.search", line.contains("Bonobo") {
                return #"{"ok":true,"op":"slice.search","records":[{"kind":"artist","id":"ar-b1","title":"Bonobo"}]}"#
            }
            if op == "slice.artistAlbums", line.contains("\"ar-f1\"") {
                return #"{"ok":true,"op":"slice.artistAlbums","records":[{"kind":"album","id":"al-f","title":"F LP","subtitle":"Fouk"}],"more":false}"#
            }
            if op == "slice.artistAlbums", line.contains("\"ar-b1\"") {
                return #"{"ok":true,"op":"slice.artistAlbums","records":[{"kind":"album","id":"al-b","title":"B LP","subtitle":"Bonobo"}],"more":false}"#
            }
            if op == "slice.containerTracks", line.contains("\"al-f\"") {
                return #"{"ok":true,"op":"slice.containerTracks","items":[{"id":"t-f1","kind":"song","name":"F Song","subtitle":"Fouk","duration_ms":180000}]}"#
            }
            if op == "slice.containerTracks", line.contains("\"al-b\"") {
                return #"{"ok":true,"op":"slice.containerTracks","items":[{"id":"t-b1","kind":"song","name":"B Song","subtitle":"Bonobo","duration_ms":180000}]}"#
            }
            return #"{"ok":false}"#
        }

        let ipadTransport: (String, String) throws -> String = { _, line in
            let op = parseOp(line)
            lock.lock(); ipadOps.append(op); lock.unlock()
            if op == "slice.queue" {
                if let data = line.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let ids = obj["ids"] as? [String] {
                    lock.lock(); ipadQueuedIDs = ids; lock.unlock()
                }
                return #"{"ok":true,"op":"slice.queue","queue_token":"tok-ipad","skipped_unavailable":0}"#
            }
            if op == "slice.status" {
                return #"{"ok":true,"op":"slice.status","status":{"playback":"idle","contract":3,"authorization":"authorized","capabilities":["slice.queue"]}}"#
            }
            return #"{"ok":false}"#
        }

        let ipadID = "11111111-2222-3333-4444-555555555555"
        let rc = makeRouting(mode: .networkSource(ipadID), accepted: true,
                             dataTransport: macTransport, outputTransport: ipadTransport)
        XCTAssertEqual(rc.mode, .networkSource(ipadID))
        let status = StatusStore()
        let actions = ActionRunner(status: status)
        var seams = DJSeams()
        seams.reader = FixedDJReader(.card(DJCard(kind: .multiArtistMix, artists: ["Fouk", "Bonobo"])))
        seams.shuffler = IdentityShuffle()
        let host = DJHost(routing: rc, status: status, actions: actions, seams: seams)

        // Happy path on .networkSource("ipad-1"):
        for ch in "Fouk and Bonobo" { _ = host.handle(.char(ch)) }
        _ = host.handle(.enter)
        waitHost(host, until: { host.model.isPicking })
        _ = host.handle(.enter)
        waitHost(host, until: {
            if case .playing = host.model.stage { return true }
            return false
        })
        let drain1 = DispatchSemaphore(value: 0)
        actions.run("DrainIPad") { drain1.signal() }
        XCTAssertEqual(drain1.wait(timeout: .now() + 2.0), .success)

        lock.lock()
        let recordedMac = macOps
        let recordedIPad = ipadOps
        let queued = ipadQueuedIDs
        lock.unlock()
        XCTAssertTrue(recordedMac.contains("slice.search"))
        XCTAssertTrue(recordedMac.contains("slice.artistAlbums"))
        XCTAssertTrue(recordedMac.contains("slice.containerTracks"))
        XCTAssertFalse(recordedMac.contains("slice.queue"), "Mac data client must NEVER receive slice.queue for iPad output")
        XCTAssertEqual(recordedIPad.filter { $0 == "slice.queue" }.count, 1)
        XCTAssertFalse(recordedIPad.contains("slice.search"), "iPad output client must NEVER receive catalogue search")
        XCTAssertFalse(recordedIPad.contains("slice.artistAlbums"), "iPad output client must NEVER receive artistAlbums")
        XCTAssertFalse(recordedIPad.contains("slice.containerTracks"), "iPad output client must NEVER receive containerTracks")
        XCTAssertEqual(Set(queued), ["t-f1", "t-b1"])

        // B2 deterministic race: advance playSerial between picker validation and job start -> ZERO new queue calls!
        lock.lock(); ipadOps.removeAll(); lock.unlock()
        host.seams.beforePickerContinuation = {
            _ = try? rc.perform(.libraryPlay, expecting: rc.stamp, origin: .spandacLibrary,
                                musicApp: { _ in }, source: { _ in }, unaffected: {})
        }
        for ch in "Fouk and Bonobo" { _ = host.handle(.char(ch)) }
        _ = host.handle(.enter)
        waitHost(host, until: { host.model.isPicking })
        _ = host.handle(.enter)
        waitHost(host, until: { host.model.stage == .message(djChangedLine) })
        let drain2 = DispatchSemaphore(value: 0)
        actions.run("DrainRace") { drain2.signal() }
        XCTAssertEqual(drain2.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(host.model.stage, .message(djChangedLine))
        lock.lock(); let raceIPadQueues = ipadOps.filter { $0 == "slice.queue" }.count; lock.unlock()
        XCTAssertEqual(raceIPadQueues, 0, "Stale picker continuation after concurrent playSerial bump must NEVER queue")
    }

    // MARK: - 3. Era / Decade Mix (Bulk Read, Picker, osacompile & Host)

    func testEraLabelScriptParsingFilteringAndHostFlow() throws {
        XCTAssertEqual(djEraLabel(startYear: 1990, endYear: 1999), "1990s")
        XCTAssertEqual(djEraLabel(startYear: 1994, endYear: 1994), "1994")
        XCTAssertEqual(djEraLabel(startYear: 1995, endYear: 1999), "1995\u{2013}1999")

        // Verify bulk era script shape (no `whose`, bracketed by trailing persistent IDs).
        let script = djLibraryEraScript()
        XCTAssertTrue(script.contains("year of every track of lib"))
        XCTAssertTrue(script.contains("idsEnd"))
        XCTAssertFalse(script.contains(" whose "))

        // Parse valid years, 0 (missing), scientific/garbage (unreadable), bad IDs, empty library,
        // and trailing persistent-ID bracket mismatch (I3).
        let idCol = [pid(1), pid(2), pid(3), pid(4), "BADID"].joined(separator: rs)
        let raw = [
            idCol,
            ["Teardrop", "Blue Lines", "Untagged", "Broken", "Skip"].joined(separator: rs),
            ["Massive Attack", "Massive Attack", "Portishead", "Tricky", "X"].joined(separator: rs),
            ["Mezzanine", "Blue Lines", "Dummy", "Maxinquaye", "Y"].joined(separator: rs),
            ["Trip Hop", "Trip Hop", "Trip Hop", "Trip Hop", "Trip Hop"].joined(separator: rs),
            ["1998", "1991", "0", "1.99E+3", "1995"].joined(separator: rs),
            idCol,
        ].joined(separator: fs) + "\n"
        let parsed = try djParseLibraryEraRead(raw)
        XCTAssertEqual(parsed.skippedBadIDs, 1)
        XCTAssertEqual(parsed.songs.map(\.year), [.year(1998), .year(1991), .missing, .unreadable])

        // Same-count library reorder caught by trailing persistent-ID bracket (I3).
        let reorderedRaw = [
            [pid(1), pid(2)].joined(separator: rs),
            ["A", "B"].joined(separator: rs),
            ["X", "Y"].joined(separator: rs),
            ["Al", "Bl"].joined(separator: rs),
            ["Jazz", "Jazz"].joined(separator: rs),
            ["1995", "1996"].joined(separator: rs),
            [pid(2), pid(1)].joined(separator: rs),
        ].joined(separator: fs)
        XCTAssertThrowsError(try djParseLibraryEraRead(reorderedRaw)) {
            XCTAssertEqual($0 as? DJLibraryReadError, .misaligned)
        }

        let emptyRaw = Array(repeating: "", count: 7).joined(separator: fs)
        XCTAssertEqual(try djParseLibraryEraRead(emptyRaw).songs, [])
        XCTAssertThrowsError(try djParseLibraryEraRead("only\(fs)two")) {
            XCTAssertEqual($0 as? DJLibraryReadError, .misaligned)
        }

        let pick = djPickEra(parsed.songs, startYear: 1990, endYear: 1999, genre: "Trip Hop",
                             shuffler: IdentityShuffle())
        XCTAssertEqual(pick.picked.map(\.persistentID), [pid(1), pid(2)])
        XCTAssertEqual(pick.missingYear, 1)
        XCTAssertEqual(pick.unreadableYear, 1)
        XCTAssertEqual(pick.line(startYear: 1990, endYear: 1999, genre: "Trip Hop"),
                       "1990s Trip Hop \u{00B7} 2 songs (1 with an unreadable year skipped)")

        // End-to-end host on .open + .musicApp plays the frozen persistent-ID queue.
        let openRC = makeRouting(mode: .musicApp, accepted: false)
        let status = StatusStore()
        let actions = ActionRunner(status: status)
        let appQueue = AppQueueStore()
        var playedQueue: AppQueue?
        var seams = DJSeams()
        seams.reader = FixedDJReader(.card(DJCard(kind: .eraMix, genre: "Trip Hop", startYear: 1990, endYear: 1999)))
        seams.runScript = { _, _ in raw }
        seams.appQueue = appQueue
        seams.playFirst = { q in playedQueue = q; return true }
        seams.shuffler = IdentityShuffle()

        let host = DJHost(routing: openRC, status: status, actions: actions, seams: seams)
        for ch in "90s trip hop" { _ = host.handle(.char(ch)) }
        _ = host.handle(.enter)
        waitHost(host, until: {
            if case .playing = host.model.stage { return true }
            return false
        })
        let drain = DispatchSemaphore(value: 0)
        actions.run("DrainEra") { drain.signal() }
        XCTAssertEqual(drain.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(playedQueue?.tracks.count, 2)
        XCTAssertEqual(playedQueue?.contextLabel, "1990s Trip Hop")

        // Companion data fails closed honestly without running AppleScript.
        var scriptCalls = 0
        seams.runScript = { _, _ in scriptCalls += 1; return raw }
        let compRC = makeRouting(mode: .source, accepted: true)
        let compHost = DJHost(routing: compRC, status: StatusStore(),
                              actions: ActionRunner(status: StatusStore()), seams: seams)
        for ch in "90s trip hop" { _ = compHost.handle(.char(ch)) }
        _ = compHost.handle(.enter)
        waitHost(compHost, until: { compHost.model.stage == .message(djEraNeedsOpenData) })
        XCTAssertEqual(compHost.model.stage, .message(djEraNeedsOpenData))
        XCTAssertEqual(scriptCalls, 0)
    }

    // MARK: - 4. Mood / Energy Mix (Bulk Read, Honesty, BPM Exclusion & Host)

    func testMoodMatchingBPMContradictionTagPriorityAndHostFlow() throws {
        // Word-boundary tag matching never false-matches substrings inside unrelated words.
        XCTAssertTrue(djMoodTextMatches("late-night #chill session", keywords: DJMood.chill.tagKeywords))
        XCTAssertFalse(djMoodTextMatches("scalpel instrument", keywords: DJMood.chill.tagKeywords))

        // Bulk mood script is bracketed by trailing persistent IDs and has no `whose`.
        let script = djLibraryMoodScript()
        XCTAssertTrue(script.contains("bpm of every track of lib"))
        XCTAssertTrue(script.contains("idsEnd"))
        XCTAssertFalse(script.contains(" whose "))

        // Comments with embedded newlines parse cleanly and trailing persistent-ID bracket catches reorder (I3).
        let idCol = [pid(1), pid(2), pid(3), pid(4), pid(5), pid(6), pid(7)].joined(separator: rs)
        let raw = [
            idCol,
            ["Blue in Green", "Fast Bebop", "Tagged Electronic", "Cello Suite", "Pump Classical", "Generic Rock", "Trap Beat"].joined(separator: rs),
            ["Miles Davis", "Charlie Parker", "Aphex Twin", "Bach", "Vivaldi", "Rock Band", "Trap Artist"].joined(separator: rs),
            ["Kind of Blue", "Savoy", "SAW", "Suites", "Seasons", "Rock LP", "Trap LP"].joined(separator: rs),
            ["Jazz", "Jazz", "Electronic", "Classical", "Classical", "Rock", "Trap"].joined(separator: rs),
            ["", "", "chill", "", "workout", "", ""].joined(separator: rs),
            ["Line 1\nLine 2", "", "great late night study", "", "", "", ""].joined(separator: rs),
            ["68", "185", "92", "0", "138", "0", "0"].joined(separator: rs),
            idCol,
        ].joined(separator: fs) + "\n"

        let parsed = try djParseLibraryMoodRead(raw)
        XCTAssertEqual(parsed.songs.count, 7)
        XCTAssertEqual(parsed.songs.map(\.bpm), [68, 185, 92, nil, 138, nil, nil])

        // Reordered trailing persistent-ID bracket rejected as misaligned (I3).
        let badOrder = [
            [pid(1), pid(2)].joined(separator: rs),
            ["A", "B"].joined(separator: rs), ["X", "Y"].joined(separator: rs),
            ["Al", "Bl"].joined(separator: rs), ["Jazz", "Jazz"].joined(separator: rs),
            ["", ""].joined(separator: rs), ["", ""].joined(separator: rs),
            ["80", "90"].joined(separator: rs),
            [pid(2), pid(1)].joined(separator: rs),
        ].joined(separator: fs)
        XCTAssertThrowsError(try djParseLibraryMoodRead(badOrder)) {
            XCTAssertEqual($0 as? DJLibraryReadError, .misaligned)
        }

        // B3: Exact curated genre matching — untagged bare "Rock" must NEVER match "Soft Rock" (.mellow)
        // or "Post-Rock" (.focus), and "Trap" must NEVER accidentally match "Rap" (.workout)!
        let genericRockOnly = [parsed.songs[5]]
        XCTAssertTrue(djPickMood(genericRockOnly, mood: .mellow, genre: "Rock", shuffler: IdentityShuffle()).picked.isEmpty,
                      "Untagged generic Rock must not match Mellow via Soft Rock substring")
        XCTAssertTrue(djPickMood(genericRockOnly, mood: .focus, genre: "Rock", shuffler: IdentityShuffle()).picked.isEmpty,
                      "Untagged generic Rock must not match Focus via Post-Rock substring")
        let trapOnly = [parsed.songs[6]]
        XCTAssertTrue(djPickMood(trapOnly, mood: .workout, genre: nil, shuffler: IdentityShuffle()).picked.isEmpty,
                      "Trap must not accidentally match Rap via substring")
        // I11: Token-boundary explicit genre filtering prevents "workout trap" from matching a "Rap" track,
        // while still matching "Trip-Hop" <-> "Trip Hop" and "Vocal Jazz" <-> "Jazz".
        let rapTrack = DJLibraryMoodSong(persistentID: pid(8), name: "Rap Song", artist: "MC", album: "LP",
                                         genre: "Rap", grouping: "", comment: "", bpm: 120)
        XCTAssertTrue(djPickMood([rapTrack], mood: .workout, genre: "Trap", shuffler: IdentityShuffle()).picked.isEmpty,
                      "Explicit genre 'Trap' must never substring-match a 'Rap' track")
        XCTAssertTrue(djTokenGenreMatches(songGenre: "Trip-Hop", wanted: "Trip Hop"))
        XCTAssertTrue(djTokenGenreMatches(songGenre: "Vocal Jazz", wanted: "Jazz"))
        XCTAssertFalse(djTokenGenreMatches(songGenre: "Rap", wanted: "Trap"))

        // 1. "chill jazz": includes Blue in Green (68 BPM), EXCLUDES Fast Bebop (185 BPM contradicts chill!).
        let chillJazz = djPickMood(parsed.songs, mood: .chill, genre: "Jazz", shuffler: IdentityShuffle())
        XCTAssertEqual(chillJazz.picked.map(\.name), ["Blue in Green"])
        XCTAssertEqual(chillJazz.line(mood: .chill, genre: "Jazz"), "Chill Jazz \u{00B7} 1 song")

        // 2. "workout classical": untagged Cello Suite is NOT guessed as workout;
        //    explicitly tagged/high-BPM Pump Classical IS matched!
        let workoutClassical = djPickMood(parsed.songs, mood: .workout, genre: "Classical", shuffler: IdentityShuffle())
        XCTAssertEqual(workoutClassical.picked.map(\.name), ["Pump Classical"])
        XCTAssertEqual(workoutClassical.taggedMatches, 1)

        // I2: Explicit 3-tier hierarchy with limit == 1:
        // Tier 1 (user Grouping tag) MUST beat Tier 3 (BPM-only) even with lower persistentID!
        let bpmOnlyClassical = DJLibraryMoodSong(persistentID: pid(1), name: "BPM Only", artist: "A", album: "B",
                                                 genre: "Classical", grouping: "", comment: "", bpm: 140)
        let tagClassical = DJLibraryMoodSong(persistentID: pid(2), name: "User Tagged", artist: "A", album: "B",
                                             genre: "Classical", grouping: "workout", comment: "", bpm: nil)
        let hierarchyPick = djPickMood([bpmOnlyClassical, tagClassical], mood: .workout, genre: "Classical",
                                       limit: 1, shuffler: IdentityShuffle())
        XCTAssertEqual(hierarchyPick.picked.map(\.name), ["User Tagged"],
                       "Tier 1 explicit user tag must beat Tier 3 BPM-only match")
        XCTAssertEqual(hierarchyPick.taggedMatches, 1, "taggedMatches counts Tier 1 explicit user tags only")

        // 3. Untagged classical alone fails closed for workout.
        let untaggedOnly = [parsed.songs[3]]
        XCTAssertTrue(djPickMood(untaggedOnly, mood: .workout, genre: "Classical", shuffler: IdentityShuffle()).picked.isEmpty)

        // 4. Mood without explicit genre prioritizes Tier 1 user-tagged songs when over limit.
        let chillAll = djPickMood(parsed.songs, mood: .chill, genre: nil, limit: 1, shuffler: IdentityShuffle())
        XCTAssertEqual(chillAll.picked.map(\.name), ["Tagged Electronic"],
                       "Explicitly grouping-tagged track should be prioritized when limit < eligible")

        // 5. Host end-to-end on .open + .musicApp plays; .spandacMac refuses honestly without running AppleScript.
        let openRC = makeRouting(mode: .musicApp, accepted: false)
        let status = StatusStore()
        let actions = ActionRunner(status: status)
        var playedQueue: AppQueue?
        var seams = DJSeams()
        seams.reader = FixedDJReader(.card(DJCard(kind: .moodMix, genre: "Jazz", mood: .chill)))
        seams.runScript = { _, _ in raw }
        seams.appQueue = AppQueueStore()
        seams.playFirst = { q in playedQueue = q; return true }
        seams.shuffler = IdentityShuffle()

        let host = DJHost(routing: openRC, status: status, actions: actions, seams: seams)
        for ch in "chill jazz" { _ = host.handle(.char(ch)) }
        _ = host.handle(.enter)
        waitHost(host, until: {
            if case .playing = host.model.stage { return true }
            return false
        })
        let drain = DispatchSemaphore(value: 0)
        actions.run("DrainMood") { drain.signal() }
        XCTAssertEqual(drain.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(playedQueue?.tracks.map(\.name), ["Blue in Green"])

        var scriptCalls = 0
        seams.runScript = { _, _ in scriptCalls += 1; return raw }
        let compRC = makeRouting(mode: .source, accepted: true)
        let compHost = DJHost(routing: compRC, status: StatusStore(),
                              actions: ActionRunner(status: StatusStore()), seams: seams)
        for ch in "chill jazz" { _ = compHost.handle(.char(ch)) }
        _ = compHost.handle(.enter)
        waitHost(compHost, until: { compHost.model.stage == .message(djMoodNeedsOpenData) })
        XCTAssertEqual(compHost.model.stage, .message(djMoodNeedsOpenData))
        XCTAssertEqual(scriptCalls, 0)
    }

    func testEraAndMoodAppleScriptsCompileCleanlyWithOsacompile() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dj-osa-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        for (name, body) in [("era", djLibraryEraScript()), ("mood", djLibraryMoodScript())] {
            let wrapped = "tell application \"Music\"\n\(body)\nend tell\n"
            let outPath = dir.appendingPathComponent("\(name).scpt").path
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osacompile")
            p.arguments = ["-o", outPath, "-e", wrapped]
            let errPipe = Pipe()
            p.standardError = errPipe
            try p.run()
            p.waitUntilExit()
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            XCTAssertEqual(p.terminationStatus, 0, "osacompile failed for \(name) script: \(err)")
        }
    }
}
