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
                  description: "Request category.",
                  schema: kind),
            .init(name: "artist",
                  description: "Single named artist (artistMix, or optional for albumMix); else nil.",
                  schema: DynamicGenerationSchema(type: String.self), isOptional: true),
            .init(name: "artists",
                  description: "2 to 5 named artists (multiArtistMix only); else nil.",
                  schema: artists, isOptional: true),
            .init(name: "albums",
                  description: "1 to 5 explicitly named album titles (albumMix only, never invented); else nil.",
                  schema: albums, isOptional: true),
            .init(name: "genre",
                  description: "One named genre (genreMix, genreUnheard, or optional on eraMix/moodMix); else nil.",
                  schema: DynamicGenerationSchema(type: String.self), isOptional: true),
            .init(name: "genres",
                  description: "2 to 5 named genres (genreMix only); else nil.",
                  schema: genres, isOptional: true),
            .init(name: "startYear",
                  description: "4-digit inclusive start year (eraMix only); else nil.",
                  schema: DynamicGenerationSchema(type: Int.self), isOptional: true),
            .init(name: "endYear",
                  description: "4-digit inclusive end year (eraMix only); else nil.",
                  schema: DynamicGenerationSchema(type: Int.self), isOptional: true),
            .init(name: "mood",
                  description: "One mood from the allowed list (moodMix only); else nil.",
                  schema: mood, isOptional: true),
        ])
        return try GenerationSchema(root: card, dependencies: [])
    }
}

@available(macOS 26, *)
struct DJAppleBackend: DJModelBackend {
    static let instructions = """
    Classify one short music request into a card. Never invent fields not in the request.

    Kinds:
    - artistMix: music or albums of ONE artist with NO specific album titles ("play some Miles Davis" -> artist "Miles Davis"; "a mix of Bjork albums" -> artist "Bjork"). Set artist.
    - multiArtistMix: 2 to 5 named artists ("mix of Fouk and Floating Points", "Bonobo and Not Waving"). Set artists.
    - albumMix: 1 to 5 SPECIFIC album titles written by the user, optional artist ("mix radiohead in rainbows and king of limbs" -> artist "Radiohead", albums ["In Rainbows", "King of Limbs"]; "Kind of Blue and Bitches Brew" -> albums ["Kind of Blue", "Bitches Brew"]). Set albums (and artist if named).
    - genreMix: 1 to 5 named genres with NO mood or era ("jazz fusion" -> genre "Jazz Fusion"; "jazz, fusion, rock" -> genres ["Jazz", "Fusion", "Rock"]; "jazz, no wave" -> genres ["Jazz", "No Wave"]).
    - genreUnheard: one genre the user has not heard/played lately ("cool jazz I haven't heard in a while"). Set genre.
    - eraMix: decade/year/range, optional genre ("90s trip hop" -> 1990..1999, genre "Trip Hop"; "80s music" -> 1980..1989). Always include genre if named.
    - moodMix: one mood (chill, focus, lateNight, mellow, upbeat, workout, energetic, melancholy), optional genre — prefer moodMix over genreMix when a mood word is present ("chill late night jazz" -> mood lateNight, genre "Jazz"; "upbeat workout electronic" -> mood workout, genre "Electronic"; "mellow focus" -> mood focus). Always include genre if named.
    - unsupported: similar/like an artist ("like Tribe Called Quest"), exclusions ("not rock", "no country", "without Drake"), artist+era ("90s Radiohead"), >5 items, a single song/playlist, or non-music.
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
