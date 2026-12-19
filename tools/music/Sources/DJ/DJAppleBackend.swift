// tools/music/Sources/DJ/DJAppleBackend.swift
//
// The Apple on-device model behind the DJ reader. Wholly inside
// `#if canImport(FoundationModels)` and `@available(macOS 26, *)`: the package
// floor stays macOS 14, the framework is weak-linked, and on a toolchain
// without the module this file compiles to nothing (the factory in
// DJReader.swift then reports "built without the DJ").
#if canImport(FoundationModels)
import Foundation
import FoundationModels

// The card schema is built at runtime (DynamicGenerationSchema), not with the
// `@Generable` / `@Guide` macros: Homebrew's `swift build` on a Tahoe runner
// (Xcode 26.6) could not load the FoundationModelsMacros plugin, so the macro
// form failed to compile there (v3.26.0's arm64_tahoe bottle). Same fields,
// same choices and descriptions as the macro version it replaces.
@available(macOS 26, *)
enum DJModelSchema {
    static let kinds = ["artistMix", "multiArtistMix", "albumMix", "genreMix", "genreUnheard", "eraMix", "moodMix", "unsupported"]
    static let moods = DJMood.allCases.map(\.rawValue)

    static func make() throws -> GenerationSchema {
        let kind = DynamicGenerationSchema(name: "DJModelKind", anyOf: kinds)
        let mood = DynamicGenerationSchema(name: "DJModelMood", anyOf: moods)
        let artists = DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(type: String.self),
                                              minimumElements: 2, maximumElements: DJCard.maxArtists)
        let albums = DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(type: String.self),
                                             minimumElements: 1, maximumElements: DJCard.maxAlbums)
        let genres = DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(type: String.self),
                                             minimumElements: 1, maximumElements: DJCard.maxGenres)
        let card = DynamicGenerationSchema(name: "DJModelCard", properties: [
            .init(name: "kind",
                  description: "artistMix: a mix of one named artist's albums. multiArtistMix: a mix combining 2 to 5 named artists. albumMix: a mix of 1 to 5 specifically named albums (optionally by one named artist). genreMix: music of 1 to 5 named genres (e.g. 'jazz fusion', 'jazz, fusion, rock'). genreUnheard: music of one genre the user has not heard or played lately. eraMix: music from a decade, year, or year range (optionally within one genre). moodMix: music matching one supported mood or energy profile (optionally within one genre). unsupported: anything else, including music similar to or like an artist, anything excluded or negated, artist+era combinations, or non-music requests.",
                  schema: kind),
            .init(name: "artist",
                  description: "The single artist named by the user, spelled as normally known. Required for artistMix; optional for albumMix ONLY if the user named an artist; otherwise leave nil.",
                  schema: DynamicGenerationSchema(type: String.self), isOptional: true),
            .init(name: "artists",
                  description: "The 2 to 5 artists named by the user, in order. Only for multiArtistMix; otherwise leave nil.",
                  schema: artists, isOptional: true),
            .init(name: "albums",
                  description: "The 1 to 5 specific album titles named by the user, in order (e.g. [\"In Rainbows\", \"King of Limbs\"]). Only for albumMix; otherwise leave nil.",
                  schema: albums, isOptional: true),
            .init(name: "genre",
                  description: "One short common genre name such as Jazz, Jazz Fusion, or Trip Hop. Required for genreUnheard; used for single-genre genreMix; optional for eraMix and moodMix ONLY if the user named a genre (NEVER omit genre when a prompt names both an era and a genre like '90s trip hop'); otherwise leave nil.",
                  schema: DynamicGenerationSchema(type: String.self), isOptional: true),
            .init(name: "genres",
                  description: "The 1 to 5 genre names named by the user, in order (e.g. [\"Jazz\", \"Fusion\", \"Rock\"]). Use for genreMix when multiple genres are named; otherwise leave nil.",
                  schema: genres, isOptional: true),
            .init(name: "startYear",
                  description: "Four-digit inclusive start year (e.g. 1990 for 90s, 1994 for 1994). Required for eraMix; otherwise leave nil.",
                  schema: DynamicGenerationSchema(type: Int.self), isOptional: true),
            .init(name: "endYear",
                  description: "Four-digit inclusive end year (e.g. 1999 for 90s, 1994 for 1994). Required for eraMix; otherwise leave nil.",
                  schema: DynamicGenerationSchema(type: Int.self), isOptional: true),
            .init(name: "mood",
                  description: "One supported mood/energy profile: chill, focus, lateNight, mellow, upbeat, workout, energetic, or melancholy. Only for moodMix; otherwise leave nil.",
                  schema: mood, isOptional: true),
        ])
        return try GenerationSchema(root: card, dependencies: [])
    }
}

@available(macOS 26, *)
struct DJAppleBackend: DJModelBackend {
    static let instructions = """
    You read one short music request and fill in a card. You never answer the request and you never play anything.

    Choose the kind:
    - artistMix: a mix of the albums or music OF one named artist or band ("a mix of Radiohead albums", "play some Miles Davis"). Set artist to that name.
    - multiArtistMix: a mix combining 2 to 5 explicitly named artists ("mix of Fouk and Floating Points", "Radiohead, Portishead and Massive Attack"). Set artists to those names.
    - albumMix: a mix of 1 to 5 specifically named albums, optionally by one named artist ("mix radiohead in rainbows and king of limbs and play" -> artist "Radiohead", albums ["In Rainbows", "King of Limbs"]; "play Kind of Blue and Bitches Brew" -> artist nil, albums ["Kind of Blue", "Bitches Brew"]). Set albums to those album titles, and artist ONLY if named.
    - genreMix: music of 1 to 5 named genres ("jazz fusion" -> genre "Jazz Fusion"; "jazz, fusion, rock" -> genres ["Jazz", "Fusion", "Rock"]; "play jazz and soul" -> genres ["Jazz", "Soul"]). For one genre set genre (or genres); for 2 to 5 genres set genres to each separate genre name.
    - genreUnheard: music of one genre the user explicitly says they have not heard or played in a while ("cool jazz I haven't heard in a while", "some old house I haven't played lately"). Set genre to the genre name.
    - eraMix: music from a specific decade, year, or year range, optionally with one genre ("90s trip hop" -> startYear 1990, endYear 1999, genre "Trip Hop"; "1970s jazz fusion" -> 1970..1979, genre "Jazz Fusion"; "80s music" -> 1980..1989, genre nil; "1994" -> 1994..1994, genre nil). IMPORTANT: whenever the prompt includes a genre alongside a decade or year (like "90s trip hop"), you MUST set genre to that genre.
    - moodMix: music for a mood or energy level, optionally with one genre ("chill late night jazz" -> mood lateNight or chill, genre "Jazz"; "upbeat workout electronic" -> mood workout, genre "Electronic"; "mellow focus" -> mood focus, genre nil). Only use moods from: chill, focus, lateNight, mellow, upbeat, workout, energetic, melancholy.
    - unsupported: everything else. Always choose unsupported when the request asks for music LIKE, SIMILAR TO, or in the style of an artist ("like Tribe Called Quest", "similar to Radiohead", "sounds like Bonobo"), when it excludes or negates something ("anything but jazz", "not rock", "no country", "without Drake"), when it asks for a specific artist constrained to an era ("90s Radiohead"), when it asks for more than 5 artists, albums, or genres, when it names a specific single song or playlist rather than a mix/album/era/mood/genre, or when it is not a music request.

    Never invent an artist, album, genre, year, or mood that the request does not contain. When unsure, choose unsupported.
    """

    func currentAvailability() -> DJUnavailable? {
        let model = SystemLanguageModel.default
        switch model.availability {
        case .available:
            return model.supportsLocale(Locale.current) ? nil : .unsupportedLanguage
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible: return .notThisMac
            case .appleIntelligenceNotEnabled: return .appleIntelligenceOff
            case .modelNotReady: return .modelNotReady
            @unknown default: return .modelNotReady
            }
        }
    }

    static func decode(_ card: GeneratedContent) throws -> DJRawCard {
        DJRawCard(kind: try card.value(String.self, forProperty: "kind"),
                  artist: try card.value(String?.self, forProperty: "artist"),
                  artists: try card.value([String]?.self, forProperty: "artists"),
                  albums: try card.value([String]?.self, forProperty: "albums"),
                  genre: try card.value(String?.self, forProperty: "genre"),
                  genres: try card.value([String]?.self, forProperty: "genres"),
                  startYear: try card.value(Int?.self, forProperty: "startYear"),
                  endYear: try card.value(Int?.self, forProperty: "endYear"),
                  mood: try card.value(String?.self, forProperty: "mood"))
    }

    func classify(_ prompt: String) async throws -> DJRawCard {
        let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: Self.instructions)
        do {
            let response = try await session.respond(to: prompt, schema: try DJModelSchema.make())
            return try Self.decode(response.content)
        } catch let error as LanguageModelSession.GenerationError {
            switch error {
            case .unsupportedLanguageOrLocale: throw DJBackendError.unavailable(.unsupportedLanguage)
            case .assetsUnavailable: throw DJBackendError.unavailable(.modelNotReady)
            case .guardrailViolation, .refusal: throw DJBackendError.unsupportedPrompt
            default: throw DJBackendError.failed("The DJ could not read that: \(error.localizedDescription)")
            }
        }
    }
}
#endif
