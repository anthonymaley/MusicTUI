// tools/music/Sources/DJ/DJReader.swift
//
// The DJ reader: turns a typed request into a CARD (what the DJ understood),
// or says why it cannot. This file knows nothing about FoundationModels, so
// it compiles on every toolchain and every macOS; the Apple model lives in
// DJAppleBackend.swift behind `#if canImport(FoundationModels)`.
//
// The card is a reading, never a guarantee. Whatever a model returns is
// validated here, in code, before anything downstream may act on it, and the
// box says what it understood ("Playing: ...") the moment it plays.
import Foundation

/// Supported mood/energy profiles the DJ maps honestly onto library genres,
/// user grouping/comment tags, and BPM metadata (when tagged).
enum DJMood: String, CaseIterable, Equatable, Sendable {
    case chill
    case focus
    case lateNight
    case mellow
    case upbeat
    case workout
    case energetic
    case melancholy

    var displayName: String {
        switch self {
        case .chill: return "Chill"
        case .focus: return "Focus"
        case .lateNight: return "Late Night"
        case .mellow: return "Mellow"
        case .upbeat: return "Upbeat"
        case .workout: return "Workout"
        case .energetic: return "Energetic"
        case .melancholy: return "Melancholy"
        }
    }

    /// Parse a model-supplied mood string into a canonical `DJMood` (strict allowlist).
    static func parse(_ raw: String?) -> DJMood? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !trimmed.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { return nil }
        let compact = trimmed.lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
        switch compact {
        case "chill": return .chill
        case "focus": return .focus
        case "latenight": return .lateNight
        case "mellow": return .mellow
        case "upbeat": return .upbeat
        case "workout": return .workout
        case "energetic": return .energetic
        case "melancholy": return .melancholy
        default: return nil
        }
    }
}

/// What the DJ understood. Only the fields its kind uses are ever set.
struct DJCard: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case artistMix
        case multiArtistMix
        case albumMix
        case genreMix
        case genreUnheard
        case eraMix
        case moodMix
        case unsupported
    }

    /// The longest artist, album, or genre the DJ will carry, after trimming.
    static let maxFieldLength = 100
    /// Maximum distinct artists in a `multiArtistMix`.
    static let maxArtists = 5
    /// Maximum distinct albums in an `albumMix`.
    static let maxAlbums = 5
    /// Maximum distinct genres in a `genreMix`.
    static let maxGenres = 5
    /// Earliest release year accepted in an `eraMix`.
    static let minYear = 1900
    /// Maximum year span (`endYear - startYear`) accepted in an `eraMix`.
    static let maxYearSpan = 100

    let kind: Kind
    let artist: String?
    let artists: [String]
    let albums: [String]
    let genre: String?
    let genres: [String]
    let startYear: Int?
    let endYear: Int?
    let mood: DJMood?

    init(kind: Kind, artist: String? = nil, artists: [String] = [],
         albums: [String] = [], genre: String? = nil, genres: [String] = [],
         startYear: Int? = nil, endYear: Int? = nil, mood: DJMood? = nil) {
        self.kind = kind
        self.artist = artist
        self.artists = artists
        self.albums = albums
        self.genre = genre
        self.genres = genres
        self.startYear = startYear
        self.endYear = endYear
        self.mood = mood
    }

    /// Unified list of genres for `.genreMix` (whether single `genre` or multi `genres`).
    var resolvedGenres: [String] {
        if !genres.isEmpty { return genres }
        if let genre { return [genre] }
        return []
    }

    static let unsupported = DJCard(kind: .unsupported)

    /// Validate a model's raw output. Anything that is not a well-formed card of
    /// a known kind becomes `.unsupported`; a field the kind does not use is dropped.
    static func validated(_ raw: DJRawCard,
                          currentYear: Int = Calendar(identifier: .gregorian).component(.year, from: Date())) -> DJCard {
        switch raw.kind {
        case Kind.artistMix.rawValue:
            guard let artist = cleanField(raw.artist) else { return .unsupported }
            return DJCard(kind: .artistMix, artist: artist)

        case Kind.multiArtistMix.rawValue:
            // Enforce the schema's raw element bounds (2...maxArtists) BEFORE deduplication
            // so a 1-element array or an oversized >5-element array with duplicates never
            // silently slips past the contract.
            guard let rawArtists = raw.artists,
                  rawArtists.count >= 2, rawArtists.count <= maxArtists else { return .unsupported }
            var unique: [String] = []
            var seen = Set<String>()
            for entry in rawArtists {
                // Reject any malformed, overlong, or control-character artist entry wholesale.
                guard let cleaned = cleanField(entry) else { return .unsupported }
                let norm = djNormalizedArtistName(cleaned)
                if seen.insert(norm).inserted {
                    unique.append(cleaned)
                }
            }
            if unique.count == 1 {
                return DJCard(kind: .artistMix, artist: unique[0])
            }
            return DJCard(kind: .multiArtistMix, artists: unique)

        case Kind.albumMix.rawValue:
            guard let rawAlbums = raw.albums,
                  !rawAlbums.isEmpty, rawAlbums.count <= maxAlbums else { return .unsupported }
            let artist = tryOptionalField(raw.artist)
            guard artist.valid else { return .unsupported }
            var unique: [String] = []
            var seen = Set<String>()
            for entry in rawAlbums {
                guard let cleaned = cleanField(entry) else { return .unsupported }
                // Deduplicate by literal normalized title so "King of Limbs" and
                // "The King of Limbs" collapse while "In Rainbows" and
                // "In Rainbows (Deluxe Edition)" remain distinct when both are requested.
                let norm = djNormalizeAlbumTitleLiteral(cleaned)
                guard !norm.isEmpty else { return .unsupported }
                if seen.insert(norm).inserted {
                    unique.append(cleaned)
                }
            }
            guard !unique.isEmpty else { return .unsupported }
            return DJCard(kind: .albumMix, artist: artist.value, albums: unique)

        case Kind.genreMix.rawValue:
            guard let unique = parseGenreMix(rawGenre: raw.genre, rawGenres: raw.genres) else {
                return .unsupported
            }
            if unique.count == 1 {
                return DJCard(kind: .genreMix, genre: unique[0])
            }
            return DJCard(kind: .genreMix, genres: unique)

        case Kind.genreUnheard.rawValue:
            let g = resolveSingleGenre(rawGenre: raw.genre, rawGenres: raw.genres, required: true)
            guard g.valid, let genre = g.value else { return .unsupported }
            return DJCard(kind: .genreUnheard, genre: genre)

        case Kind.eraMix.rawValue:
            guard let start = raw.startYear, let end = raw.endYear,
                  start >= minYear,
                  start <= end,
                  end <= currentYear + 1,
                  (end - start) <= maxYearSpan
            else { return .unsupported }
            let genre = resolveSingleGenre(rawGenre: raw.genre, rawGenres: raw.genres, required: false)
            guard genre.valid else { return .unsupported }
            return DJCard(kind: .eraMix, genre: genre.value, startYear: start, endYear: end)

        case Kind.moodMix.rawValue:
            guard let mood = DJMood.parse(raw.mood) else { return .unsupported }
            let genre = resolveSingleGenre(rawGenre: raw.genre, rawGenres: raw.genres, required: false)
            guard genre.valid else { return .unsupported }
            return DJCard(kind: .moodMix, genre: genre.value, mood: mood)

        default:
            return .unsupported
        }
    }

    /// Split a single raw genre string on commas (e.g. `"Jazz, Fusion, and Rock"` ->
    /// `["Jazz", "Fusion", "Rock"]`), rejecting control chars before trimming,
    /// empty segments, or empty normalized values. Non-comma names (`"Rhythm and Blues"`,
    /// `"Drum & Bass"`) stay intact.
    private static func expandRawGenreEntry(_ raw: String) -> [String]? {
        guard !raw.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            return nil
        }
        guard let cleaned = cleanField(raw) else { return nil }
        if !cleaned.contains(",") {
            guard !djNormalizeCuratedGenre(cleaned).isEmpty else { return nil }
            return [cleaned]
        }
        let parts = cleaned.split(separator: ",", omittingEmptySubsequences: false).map { part -> String in
            var s = part.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = s.lowercased()
            if lower.hasPrefix("and ") {
                s = String(s.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if lower.hasPrefix("& ") {
                s = String(s.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return s
        }
        var out: [String] = []
        for p in parts {
            guard let cleanPart = cleanField(p),
                  !djNormalizeCuratedGenre(cleanPart).isEmpty else { return nil }
            out.append(cleanPart)
        }
        return out.isEmpty ? nil : out
    }

    /// Unified multi-genre parser for `.genreMix`: expands comma-packed strings in
    /// BOTH `rawGenre` and `rawGenres`, reconciles equivalent scalar+array outputs,
    /// enforces raw `1...maxGenres` BEFORE deduplication, and rejects malformed fields.
    private static func parseGenreMix(rawGenre: String?, rawGenres: [String]?) -> [String]? {
        var expandedFromArray: [String]? = nil
        if let rawGenres {
            guard !rawGenres.isEmpty, rawGenres.count <= maxGenres else { return nil }
            var items: [String] = []
            for entry in rawGenres {
                guard let parts = expandRawGenreEntry(entry) else { return nil }
                items.append(contentsOf: parts)
                guard items.count <= maxGenres else { return nil }
            }
            expandedFromArray = items
        }

        var expandedFromScalar: [String]? = nil
        if let rawGenre {
            let opt = tryOptionalField(rawGenre)
            guard opt.valid else { return nil }
            if let scalarText = opt.value {
                guard let parts = expandRawGenreEntry(scalarText),
                      parts.count <= maxGenres else { return nil }
                expandedFromScalar = parts
            }
        }

        var combined: [String]
        switch (expandedFromArray, expandedFromScalar) {
        case (let arr?, let scalar?):
            // When the model fills both `genre` and `genres`, require `scalar` to be
            // an exact normalized subset of `arr` (e.g. `genre: "Jazz"` with
            // `genres: ["Jazz", "Rock"]`, or `genre: "Jazz, Rock"` with `["Jazz", "Rock"]`).
            // Contradictory outputs like `genre: "Jazz Fusion"` + `genres: ["Jazz", "Fusion"]`
            // or `genre: "Rock"` + `genres: ["Jazz", "Soul"]` fail closed.
            let arrNorms = Set(arr.map(djNormalizeCuratedGenre))
            let scalarNorms = Set(scalar.map(djNormalizeCuratedGenre))
            guard scalarNorms.isSubset(of: arrNorms) else { return nil }
            combined = arr
        case (let arr?, nil):
            combined = arr
        case (nil, let scalar?):
            combined = scalar
        case (nil, nil):
            return nil
        }

        var unique: [String] = []
        var seen = Set<String>()
        for entry in combined {
            let norm = djNormalizeCuratedGenre(entry)
            guard !norm.isEmpty else { return nil }
            if seen.insert(norm).inserted {
                unique.append(entry)
            }
        }
        return unique.isEmpty ? nil : unique
    }

    /// Resolve a single genre qualifier for kinds that only support one genre
    /// (`genreUnheard`, `eraMix`, `moodMix`). Never silently discards a populated
    /// `raw.genres` field: fails closed if >1 distinct genre is supplied or if
    /// `raw.genre` and `raw.genres` disagree.
    private static func resolveSingleGenre(rawGenre: String?, rawGenres: [String]?,
                                           required: Bool) -> (valid: Bool, value: String?) {
        let hasNonEmptyGenres = rawGenres.map { !$0.isEmpty } ?? false
        let scalarOpt = tryOptionalField(rawGenre)
        guard scalarOpt.valid else { return (false, nil) }
        if !hasNonEmptyGenres && scalarOpt.value == nil {
            return required ? (false, nil) : (true, nil)
        }
        guard let parsed = parseGenreMix(rawGenre: rawGenre, rawGenres: hasNonEmptyGenres ? rawGenres : nil),
              parsed.count == 1 else {
            return (false, nil)
        }
        return (true, parsed[0])
    }

    /// Optional text field: `nil` or blank is absent (valid); non-blank must pass `cleanField`
    /// so control characters or overlong strings fail closed instead of silently vanishing.
    private static func tryOptionalField(_ raw: String?) -> (valid: Bool, value: String?) {
        guard let raw else { return (true, nil) }
        if raw.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
            return (false, nil)
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return (true, nil) }
        guard trimmed.count <= maxFieldLength else { return (false, nil) }
        return (true, trimmed)
    }

    /// Trimmed, nonempty, bounded, and free of control characters (an escape
    /// sequence or newline in a field must never reach the screen or a script).
    static func cleanField(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.count <= maxFieldLength,
              !trimmed.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { return nil }
        return trimmed
    }
}

/// A model's output before validation: strings and bounds exactly as it produced them.
struct DJRawCard: Equatable, Sendable {
    var kind: String
    var artist: String?
    var artists: [String]?
    var albums: [String]?
    var genre: String?
    var genres: [String]?
    var startYear: Int?
    var endYear: Int?
    var mood: String?

    init(kind: String, artist: String? = nil, artists: [String]? = nil,
         albums: [String]? = nil, genre: String? = nil, genres: [String]? = nil,
         startYear: Int? = nil, endYear: Int? = nil, mood: String? = nil) {
        self.kind = kind
        self.artist = artist
        self.artists = artists
        self.albums = albums
        self.genre = genre
        self.genres = genres
        self.startYear = startYear
        self.endYear = endYear
        self.mood = mood
    }
}

/// Why the DJ cannot read at all. Five distinct states, each with its own words.
enum DJUnavailable: CaseIterable, Hashable, Sendable {
    case notThisMac
    case appleIntelligenceOff
    case modelNotReady
    case unsupportedLanguage
    case builtWithoutDJ

    var message: String {
        switch self {
        case .notThisMac:
            return "The DJ needs a Mac that supports Apple Intelligence, running macOS 26 or later."
        case .appleIntelligenceOff:
            return "Apple Intelligence is off. Turn it on in System Settings, Apple Intelligence & Siri."
        case .modelNotReady:
            return "Apple's on-device model is still downloading or getting ready. Try again in a few minutes."
        case .unsupportedLanguage:
            return "The DJ does not support this language or region yet."
        case .builtWithoutDJ:
            return "This build of music was made without the DJ."
        }
    }
}

/// The result of one read.
enum DJReading: Equatable, Sendable {
    case card(DJCard)
    case unavailable(DJUnavailable)
    /// A transient failure of one read (the model errored); the text is for the user.
    case failed(String)
}

/// Reads a request into a card. Async: callers never block their own thread
/// (the TUI input loop in particular) waiting on a model.
protocol DJReader: Sendable {
    func read(_ prompt: String) async -> DJReading
}

// MARK: - The model seam

enum DJBackendError: Error, Equatable, Sendable {
    case unavailable(DJUnavailable)
    /// The model declined the request (a guardrail, a refusal): same as unsupported.
    case unsupportedPrompt
    case failed(String)
}

/// The one thing that talks to a model. The real one is Apple's on-device
/// model (DJAppleBackend.swift); tests script it.
protocol DJModelBackend: Sendable {
    /// Nil when the model can be asked right now.
    func currentAvailability() -> DJUnavailable?
    func classify(_ prompt: String) async throws -> DJRawCard
}

/// A reader whose model is unavailable for a fixed reason. Used when the DJ is
/// compiled out, or the OS is too old for the model.
struct DJUnavailableReader: DJReader {
    let reason: DJUnavailable
    init(_ reason: DJUnavailable) { self.reason = reason }
    func read(_ prompt: String) async -> DJReading { .unavailable(reason) }
}

/// The reader everything real goes through: availability, prompt guard, one
/// model call, code-side validation, and the similarity and negation guard.
struct DJBackedReader: DJReader {
    static let maxPromptLength = 400

    let backend: DJModelBackend
    init(backend: DJModelBackend) { self.backend = backend }

    func read(_ prompt: String) async -> DJReading {
        if let reason = backend.currentAvailability() { return .unavailable(reason) }

        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= Self.maxPromptLength else { return .card(.unsupported) }

        let raw: DJRawCard
        do {
            raw = try await backend.classify(trimmed)
        } catch let error as DJBackendError {
            switch error {
            case .unavailable(let reason): return .unavailable(reason)
            case .unsupportedPrompt: return .card(.unsupported)
            case .failed(let text): return .failed(text)
            }
        } catch {
            return .failed(error.localizedDescription)
        }

        var card = DJCard.validated(raw)
        // Defence in depth: check similarity and negation BEFORE residual genre
        // recovery so prompts like "90s no rock" or "90s music, not rock" fail
        // closed immediately instead of having "no rock" treated as a genre.
        if card.kind != .unsupported, DJRequestPhrases.isSimilarityOrNegation(trimmed, card: card) {
            return .card(.unsupported)
        }
        // Defence in depth against small models hallucinating album titles not
        // written by the user (e.g. "a mix of Radiohead albums" -> ["In Rainbows", "Kid A"],
        // or "a mix of Metallica albums" -> artist "Metallica", albums ["Metallica"]):
        // fail closed unless every returned album title is independently grounded in the prompt.
        if card.kind == .albumMix,
           !card.albums.allSatisfy({
               djAlbumMentionedInPrompt(album: $0, artist: card.artist,
                                        albumCount: card.albums.count, prompt: trimmed)
           }) {
            return .card(.unsupported)
        }
        // Defence in depth against small models truncating a 6+ genre list down to 5:
        // count non-framing comma items (and trailing "X and Y" conjunctions while
        // preserving compound genres like "Rhythm and Blues" / "Drum & Bass").
        if card.kind == .genreMix, djEstimatedPromptGenreListCount(trimmed) > DJCard.maxGenres {
            return .card(.unsupported)
        }
        // Defence in depth for small on-device models dropping optional `genre` on
        // era requests like "90s trip hop": recover residual genre words from the
        // prompt so an era+genre request never silently degrades to a generic decade mix,
        // and fail closed if an overly long complex qualifier cannot be resolved.
        if card.kind == .eraMix, card.genre == nil {
            switch djAnalyzeResidualEraGenre(from: trimmed) {
            case .pureEra:
                break
            case .genre(let recovered):
                card = DJCard(kind: .eraMix, genre: recovered,
                              startYear: card.startYear, endYear: card.endYear)
            case .tooComplex:
                return .card(.unsupported)
            }
        }
        // Defence in depth for small on-device models on mood requests: always reject
        // multi-genre mood prompts (even if the model retained one genre, e.g. "chill
        // jazz and soul" -> genre "Jazz"), and recover a dropped single recognized genre
        // when `card.genre == nil` while leaving pure mood/activity prompts untouched.
        if card.kind == .moodMix {
            switch djAnalyzeResidualMoodGenre(from: trimmed) {
            case .pureMood:
                break
            case .genre(let recovered):
                if card.genre == nil {
                    card = DJCard(kind: .moodMix, genre: recovered, mood: card.mood)
                }
            case .multiGenreUnsupported:
                return .card(.unsupported)
            }
        }
        return .card(card)
    }
}

/// Normalize text for prompt grounding: diacritic/case-folded, `&` -> `and`,
/// apostrophes collapsed (`"don't"` == `"dont"`), other punctuation -> single space.
private func djPromptGroundingText(_ raw: String) -> String {
    let folded = raw
        .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        .replacingOccurrences(of: "æ", with: "ae")
        .replacingOccurrences(of: "œ", with: "oe")
        .replacingOccurrences(of: "ß", with: "ss")
        .replacingOccurrences(of: "&", with: " and ")
    var out = ""
    for scalar in folded.unicodeScalars {
        if scalar == "'" || scalar == "\u{2019}" { continue }
        if CharacterSet.alphanumerics.contains(scalar) {
            out.unicodeScalars.append(scalar)
        } else if out.last != " " && !out.isEmpty {
            out.append(" ")
        }
    }
    return out.trimmingCharacters(in: .whitespaces)
}

/// Strip a leading `"the "` or `"a "` when a non-empty remainder exists, matching
/// `djNormalizeAlbumTitleLiteral`.
private func djStripLeadingAlbumArticle(_ normalized: String) -> String {
    for article in ["the ", "a "] where normalized.hasPrefix(article) {
        let rest = normalized.dropFirst(article.count).trimmingCharacters(in: .whitespaces)
        if !rest.isEmpty { return rest }
    }
    return normalized
}

/// Count non-overlapping whole-token occurrences of `needle` inside `paddedHaystack`
/// (where `paddedHaystack` has leading and trailing spaces).
private func djCountWholeTokenOccurrences(needle: String, in paddedHaystack: String) -> Int {
    guard !needle.isEmpty else { return 0 }
    let pattern = " \(needle) "
    var count = 0
    var searchStart = paddedHaystack.startIndex
    while searchStart < paddedHaystack.endIndex,
          let r = paddedHaystack.range(of: pattern, range: searchStart..<paddedHaystack.endIndex) {
        count += 1
        // Step back one index so adjacent occurrences sharing a separating space
        // (" metallica metallica ") both match!
        searchStart = paddedHaystack.index(before: r.upperBound)
    }
    return count
}

/// True iff `album` is explicitly and independently grounded in the user's `prompt`
/// (blocking both hallucinated titles on `"a mix of Radiohead albums"` and self-titled
/// artist-name echoes on `"a mix of Metallica albums"`, while allowing explicit requests
/// like `"play Metallica's self-titled album"`, `"play Metallica Metallica"`, and
/// leading-article omissions like `"play Radiohead Moon Shaped Pool"`).
func djAlbumMentionedInPrompt(album: String, artist: String? = nil,
                              albumCount: Int = 1, prompt: String) -> Bool {
    let albumNorm = djPromptGroundingText(album)
    if albumNorm.isEmpty {
        let trimmedAlbum = album.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmedAlbum.isEmpty else { return false }
        return prompt.lowercased().contains(trimmedAlbum)
    }
    let paddedPrompt = " \(djPromptGroundingText(prompt)) "
    let hasSelfTitled = paddedPrompt.contains(" self titled ")
    let strippedAlbum = djStripLeadingAlbumArticle(albumNorm)
    let candidates = strippedAlbum == albumNorm ? [albumNorm] : [albumNorm, strippedAlbum]

    let artistNorm = artist.map(djPromptGroundingText) ?? ""
    let strippedArtist = artistNorm.isEmpty ? "" : djStripLeadingAlbumArticle(artistNorm)
    let matchesArtist = !artistNorm.isEmpty &&
        (albumNorm == artistNorm || strippedAlbum == strippedArtist)

    // Explicit possessive/non-possessive self-titled request ("play Metallica's self-titled album").
    if matchesArtist, hasSelfTitled,
       paddedPrompt.contains(" \(artistNorm) ") || paddedPrompt.contains(" \(artistNorm)s ") {
        return true
    }

    guard let matched = candidates.first(where: { paddedPrompt.contains(" \($0) ") }) else {
        return false
    }
    let occurrences = djCountWholeTokenOccurrences(needle: matched, in: paddedPrompt)

    // When the returned album echoes the artist name, require independent mention
    // beyond the single artist token ("Metallica Metallica" or "self-titled").
    if matchesArtist, occurrences < 2, !hasSelfTitled {
        return false
    }
    // Even if the model omitted `artist`, reject a single-album echo in generic
    // plural artist-albums constructions ("a mix of Radiohead albums",
    // "play albums by Metallica", "a mix of albums from Metallica").
    if albumCount == 1, !hasSelfTitled, occurrences == 1 {
        let genericArtistAlbumPatterns = [
            " \(matched) albums ",
            " albums by \(matched) ",
            " albums from \(matched) ",
            " albums of \(matched) ",
        ]
        if genericArtistAlbumPatterns.contains(where: { paddedPrompt.contains($0) }) {
            return false
        }
    }
    return true
}

/// Outcome of analyzing residual words on a `moodMix` card whose model output
/// left `genre == nil`.
enum DJResidualMoodAnalysis: Equatable {
    case pureMood
    case genre(String)
    case multiGenreUnsupported
}

/// Known normalized music genres eligible for deterministic residual recovery when
/// a small on-device model returns `moodMix(genre: nil)` for prompts like
/// `"chill late night jazz"` or `"late night R&B"`.
private let djKnownMoodRecoveryGenres: Set<String> = [
    // Curated mood genres + broad Apple Music genres (normalized with `&` -> `and`)
    "ambient", "acoustic", "alternative", "alternative rock", "alt rock",
    "afrobeat", "americana", "art rock", "baroque", "bebop", "black metal",
    "bluegrass", "blues", "blues rock", "bossa nova", "breakbeat", "chamber pop",
    "classic rock", "classical", "cool jazz", "country", "dance", "death metal",
    "deep house", "disco", "dream pop", "drum and bass", "dnb", "dub", "dubstep",
    "electronic", "electronica", "electropop", "folk", "folk rock", "funk",
    "fusion", "garage rock", "gospel", "grunge", "hard rock", "heavy metal",
    "hip hop", "holiday", "house", "idm", "indie", "indie folk", "indie pop",
    "indie rock", "instrumental", "j pop", "jazz", "jazz fusion", "jazz rock",
    "jungle", "k pop", "latin", "lo fi", "lounge", "metal", "metalcore",
    "minimal", "motown", "neo classical", "neo soul", "new wave", "no wave",
    "nu disco", "opera", "pop", "post punk", "post rock", "progressive rock",
    "psychedelic", "punk", "punk rock", "r and b", "r and b soul", "rap", "reggae",
    "rhythm and blues", "rock", "rock and roll", "shoegaze", "singer songwriter",
    "ska", "slowcore", "smooth jazz", "soft rock", "soul", "soundtrack",
    "soundtracks", "synth pop", "synthwave", "tech house", "techno", "trance",
    "trip hop", "uk garage", "vocal jazz", "world",
]

/// Human-friendly display forms for recovered ampersand/abbreviated genres.
private let djMoodRecoveryDisplayNames: [String: String] = [
    "r and b": "R&B",
    "r and b soul": "R&B/Soul",
    "drum and bass": "Drum & Bass",
    "rhythm and blues": "Rhythm & Blues",
    "rock and roll": "Rock & Roll",
    "lo fi": "Lo-Fi",
    "hip hop": "Hip-Hop",
    "neo soul": "Neo-Soul",
    "post rock": "Post-Rock",
    "post punk": "Post-Punk",
    "nu disco": "Nu-Disco",
]

/// Count recognized genres inside a single residual phrase joined by `" and "`
/// (preserving compound genres like `"rhythm and blues"` / `"drum and bass"`).
/// Returns `nil` if the phrase cannot be partitioned cleanly into recognized genres.
private func djRecognizedGenreCount(in phrase: String) -> Int? {
    if djKnownMoodRecoveryGenres.contains(phrase) { return 1 }
    let tokens = phrase.split(separator: " ").map(String.init)
    guard tokens.count >= 3 else { return nil }
    for idx in 1..<(tokens.count - 1) where tokens[idx] == "and" {
        let left = tokens[0..<idx].joined(separator: " ")
        let right = tokens[(idx + 1)...].joined(separator: " ")
        if djKnownMoodRecoveryGenres.contains(left),
           let rightCount = djRecognizedGenreCount(in: right) {
            return 1 + rightCount
        }
    }
    return nil
}

/// Analyze residual words on a `moodMix` prompt when the small on-device model
/// left `genre == nil`:
/// - `.genre(String)` when exactly one recognized genre remains (`"chill late night jazz"`,
///   `"late night R&B"`, `"workout drum & bass"`).
/// - `.multiGenreUnsupported` when 2+ recognized genres remain (`"chill jazz, rock"`,
///   `"chill late night jazz and soul"`) so multi-genre mood prompts fail closed instead
///   of silently playing unrestricted mood music.
/// - `.pureMood` for pure mood or activity prompts (`"mellow focus"`, `"sad rainy day songs"`).
func djAnalyzeResidualMoodGenre(from prompt: String) -> DJResidualMoodAnalysis {
    let moodPhrases = [
        "late night", "after hours", "feel good", "high energy", "laid back",
        "deep work", "low key", "slow burn", "good vibes", "chill out",
        "wind down", "turn up", "get pumped", "late at night",
    ]
    let moodAndFillerWords: Set<String> = [
        // Mood words (intentionally excludes real genres like acoustic, instrumental, dance)
        "chill", "chilled", "chilling", "chillout", "relax", "relaxed", "relaxing",
        "calm", "calming", "focus", "focused", "study", "studying", "work", "working",
        "coding", "concentration", "midnight", "night", "nighttime", "nocturne", "3am",
        "mellow", "gentle", "soft", "easy", "quiet", "warm", "cozy", "downtempo",
        "upbeat", "happy", "party", "sunny", "bright", "uplifting",
        "workout", "gym", "run", "running", "cardio", "training", "pump", "pumped",
        "hiit", "exercise", "energetic", "energy", "hype", "fast", "driving", "intense",
        "melancholy", "melancholic", "sad", "moody", "wistful", "somber", "rainy",
        "gloomy", "vibe", "vibes", "mood", "moods", "late",
        // Conversational filler
        "play", "me", "some", "a", "an", "the", "of", "from", "for", "to", "in",
        "on", "with", "at", "music", "songs", "tracks", "tunes", "mix", "playlist",
        "stuff", "something", "anything", "please", "pls", "thanks", "thank", "you",
        "hey", "dj", "ok", "okay", "give", "put", "queue", "start", "let", "lets",
        "want", "need", "good", "great", "nice", "random", "pure", "my", "session",
        "time", "listening",
    ]

    var residualClauses: [String] = []
    for rawClause in prompt.split(separator: ",") {
        var text = " \(djPromptGroundingText(String(rawClause))) "
        for phrase in moodPhrases {
            text = text.replacingOccurrences(of: " \(phrase) ", with: " ")
        }
        let tokens = text.split(separator: " ").map(String.init)
        var words: [String] = []
        for (i, token) in tokens.enumerated() {
            // Preserve the compound genre "soft rock" while still stripping standalone mood word "soft".
            if token == "soft", i + 1 < tokens.count, tokens[i + 1] == "rock" {
                words.append(token)
                continue
            }
            if !moodAndFillerWords.contains(token) {
                words.append(token)
            }
        }
        // Trim boundary conjunctions left when stripping adjacent mood words ("chill and mellow jazz")
        // without collapsing interior conjunctions between two genres ("jazz and soul").
        while words.first == "and" { words.removeFirst() }
        while words.last == "and" { words.removeLast() }
        if !words.isEmpty {
            residualClauses.append(words.joined(separator: " "))
        }
    }
    guard !residualClauses.isEmpty else { return .pureMood }

    var recognizedGenres: [String] = []
    var totalGenres = 0
    var hasUnknownClause = false
    for clause in residualClauses {
        if let count = djRecognizedGenreCount(in: clause) {
            totalGenres += count
            recognizedGenres.append(clause)
        } else {
            hasUnknownClause = true
        }
    }
    // Fail closed once 2+ recognized genres are present, even alongside unknown
    // framing clauses ("yo, chill jazz, rock" or "chill jazz, rock, cheers").
    if totalGenres >= 2 { return .multiGenreUnsupported }
    guard !hasUnknownClause, totalGenres == 1, recognizedGenres.count == 1 else {
        return .pureMood
    }
    let key = recognizedGenres[0]
    return .genre(djMoodRecoveryDisplayNames[key] ?? key)
}

/// Convenience wrapper returning the single recovered genre string (or `nil` for
/// pure mood / unsupported multi-genre prompts).
func djRecoverResidualMoodGenre(from prompt: String) -> String? {
    if case .genre(let g) = djAnalyzeResidualMoodGenre(from: prompt) { return g }
    return nil
}

/// Estimate the number of distinct list items in a comma-separated genre prompt
/// for truncation defense (`> DJCard.maxGenres`). Excludes standalone polite /
/// framing segments (`"please"`, `"hey dj"`, `"play"`) and preserves compound
/// genre names (`"rhythm and blues"`, `"drum and bass"`, `"rock and roll"`).
private func djEstimatedPromptGenreListCount(_ prompt: String) -> Int {
    guard prompt.contains(",") else { return 1 }
    let framing: Set<String> = [
        "please", "pls", "thanks", "thank you", "play", "play me", "give me",
        "mix", "playlist", "hey", "hey dj", "dj", "ok", "okay", "music", "songs",
    ]
    let compoundAndGenres: Set<String> = [
        "rhythm and blues", "rhythm & blues", "drum and bass", "drum & bass",
        "rock and roll", "rock & roll", "r & b", "r and b",
    ]
    let trailingSuffixes = [
        " thank you", " please", " pls", " thanks",
        " playlist", " music", " songs", " mix",
    ]
    let outerPunct = CharacterSet(charactersIn: ".!?;:\"'")
    let rawParts = prompt.split(separator: ",")
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: outerPunct) }
        .filter { !$0.isEmpty }
    let contentParts = rawParts.filter { !framing.contains($0.lowercased()) }
    var count = 0
    for (idx, part) in contentParts.enumerated() {
        var lower = part.lowercased()
        // On the final content segment, strip recognized trailing polite/framing words
        // before checking compound genre names or splitting an "X and Y" / "X & Y"
        // conjunction (e.g. "blues and reggae, please" -> 2, "rhythm and blues please" -> 1).
        if idx == contentParts.count - 1 {
            var stripped = true
            while stripped {
                stripped = false
                for suffix in trailingSuffixes where lower.hasSuffix(suffix) {
                    lower = String(lower.dropLast(suffix.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .trimmingCharacters(in: outerPunct)
                    stripped = true
                }
            }
            if lower.isEmpty || framing.contains(lower) { continue }
            if !lower.hasPrefix("and "), !lower.hasPrefix("& "),
               !compoundAndGenres.contains(lower) {
                if let r = lower.range(of: " and ") ?? lower.range(of: " & ") {
                    let left = String(lower[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
                    let right = String(lower[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                    if !left.isEmpty, !right.isEmpty, !framing.contains(left), !framing.contains(right) {
                        count += 2
                        continue
                    }
                }
            }
        }
        count += 1
    }
    return count
}

/// Outcome of analyzing residual non-era words on an `eraMix` card whose model
/// output left `genre == nil`.
enum DJResidualEraAnalysis: Equatable {
    case pureEra
    case genre(String)
    case tooComplex
}

/// Convenience wrapper returning the recovered residual genre string (or `nil`
/// for pure era / unrecoverable prompts).
func djExtractResidualEraGenre(from prompt: String) -> String? {
    if case .genre(let g) = djAnalyzeResidualEraGenre(from: prompt) { return g }
    return nil
}

/// Analyze non-era words left in an `eraMix` prompt when the on-device model
/// returns `genre: nil`:
/// - `.pureEra` for ordinary/conversational decade prompts (`"80s music"`,
///   `"play something from the 90s"`, `"give me a random 80s mix"`,
///   `"90s greatest hits"`, `"90s music I grew up with"`).
/// - `.genre(String)` for concise dropped genre qualifiers (`"90s trip hop"`,
///   `"70s jazz fusion"`, `"'90s drum & bass"`, `"90s classic rock"`).
/// - `.tooComplex` when >5 non-filler words remain so an unparsed qualifier
///   fails closed instead of silently playing unrestricted decade music.
func djAnalyzeResidualEraGenre(from prompt: String) -> DJResidualEraAnalysis {
    let eraPatterns: [NSRegularExpression] = [
        // "early 90s", "mid-90s", "late 1980s", "late nineties"
        try! NSRegularExpression(
            pattern: #"\b(?:early|mid|late)[-\s]+(?:'?\d{2}'?s|(?:19|20)\d{2}'?s|twenties|thirties|forties|fifties|sixties|seventies|eighties|nineties|noughties|aughts)\b"#,
            options: [.caseInsensitive]
        ),
        // "90s", "'90s", "90's"
        try! NSRegularExpression(
            pattern: #"(?<![a-zA-Z0-9])'?\d{2}'?s\b"#,
            options: [.caseInsensitive]
        ),
        // "1990s", "1990's", "1994", "2000s"
        try! NSRegularExpression(
            pattern: #"\b(?:19|20)\d{2}'?s?\b"#,
            options: [.caseInsensitive]
        ),
        // Spelled-out decades
        try! NSRegularExpression(
            pattern: #"\b(?:twenties|thirties|forties|fifties|sixties|seventies|eighties|nineties|noughties|aughts)\b"#,
            options: [.caseInsensitive]
        ),
    ]
    let fillerWords: Set<String> = [
        // Request framing & generic qualifiers
        "play", "playing", "put", "on", "give", "me", "make", "build", "create",
        "spin", "queue", "start", "please", "pls", "just", "some", "any",
        "something", "anything", "everything", "random", "all", "only", "pure",
        "good", "great", "greatest", "best", "top", "favorite", "favourite",
        "throwback", "throwbacks", "nostalgia", "nostalgic", "oldies",
        // Pronouns, prepositions & conversational filler
        "i", "you", "we", "us", "my", "our", "your", "that", "this", "those", "these",
        "the", "a", "an", "of", "from", "in", "during", "around", "between",
        "to", "through", "thru", "for", "at", "by", "as", "about", "into", "out",
        "back", "then", "when", "up",
        "grew", "used", "listen", "listening", "listened", "loved", "love",
        "heard", "hear", "want", "need", "feel", "feeling",
        "is", "are", "was", "were", "be", "been", "have", "has", "had",
        "do", "does", "did", "can", "could", "would", "should", "will",
        // Generic music nouns
        "music", "songs", "song", "tracks", "track", "tunes", "tune", "records", "albums",
        "mix", "playlist", "stuff", "things", "hits", "classics", "era", "decade",
        "years", "year", "vibes", "vibe", "jams", "library",
    ]
    let edgeConnectors: Set<String> = ["and", "&", "+", "or", "with"]
    let outerPunct = CharacterSet(charactersIn: ".,!?;:\"'()[]-–—")

    var working = prompt
        .replacingOccurrences(of: "\u{2018}", with: "'")
        .replacingOccurrences(of: "\u{2019}", with: "'")
        .replacingOccurrences(of: "\u{2013}", with: "-")
        .replacingOccurrences(of: "\u{2014}", with: "-")
    for regex in eraPatterns {
        let range = NSRange(working.startIndex..., in: working)
        working = regex.stringByReplacingMatches(in: working, range: range, withTemplate: " ")
    }

    var tokens: [String] = []
    for rawTok in working.split(whereSeparator: \.isWhitespace) {
        let tok = String(rawTok).trimmingCharacters(in: outerPunct)
        guard !tok.isEmpty else { continue }
        let lower = tok.lowercased()
        if fillerWords.contains(lower) { continue }
        let hasAlnum = tok.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) })
        if hasAlnum || tok == "&" || tok == "+" {
            tokens.append(tok)
        }
    }
    while let first = tokens.first, edgeConnectors.contains(first.lowercased()) {
        tokens.removeFirst()
    }
    while let last = tokens.last, edgeConnectors.contains(last.lowercased()) {
        tokens.removeLast()
    }
    if tokens.isEmpty { return .pureEra }
    guard tokens.count <= 5 else { return .tooComplex }
    let joined = tokens.joined(separator: " ")
    guard let cleaned = DJCard.cleanField(joined) else { return .tooComplex }
    return .genre(cleaned)
}

/// Phrases that mean "similar to" or "not": things the DJ has no data for.
/// Phrase-based on purpose: bare words ("no", "like", "but", "skip") are inside
/// real artist names (No Doubt, Nothing But Thieves, Skip James).
enum DJRequestPhrases {
    private static let contextualNegationPattern: NSRegularExpression =
        try! NSRegularExpression(pattern: #"(?:,\s*(not|no)|\band\s+not)\b"#, options: [.caseInsensitive])
    /// Bare `no <word>` or `not <word>` on era/genre/mood cards (which never name
    /// artists like `"No Doubt"`): catches `"90s no rock"`, `"90s not pop"`,
    /// `"jazz no \"rock\""`, and Unicode `"no Électro"`, while preserving the real
    /// genre `"no wave"` and unheard-genre phrasing `"have not heard/played/listened"`.
    private static let bareGenreEraNegationPattern: NSRegularExpression =
        try! NSRegularExpression(pattern: #"\b(no|not)\s+["'“‘(\[]*([\p{L}\p{N}]+)"#, options: [.caseInsensitive])

    private static let patterns: [NSRegularExpression] = [
        // similarity
        #"\b(sounds?|sounded) like\b"#,
        #"\bsimilar to\b"#,
        #"\b(mix|playlist|vibe|mood|songs?|music|stuff|tracks?|something|anything|artists?|bands?|more|things?) like\b"#,
        #"\breminds? me of\b"#,
        #"\bin the (style|vein) of\b"#,
        #"\bakin to\b"#,
        // negation
        #"\b(anything|everything|all|any music|any songs?) (but|except|besides)\b"#,
        #"\bbut not\b"#,
        #"\b(except|excluding|without|avoid|other than)\b"#,
        #"\b(don'?t|do not) (want|play|like)\b"#,
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    static func isSimilarityOrNegation(_ prompt: String, card: DJCard? = nil) -> Bool {
        let collapsed = prompt
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let range = NSRange(collapsed.startIndex..., in: collapsed)
        if patterns.contains(where: { $0.firstMatch(in: collapsed, range: range) != nil }) {
            return true
        }
        // Bare `no <X>` / `not <X>` on non-artist/non-album cards (e.g. `"90s no rock"`,
        // `"90s not pop"`): allow only the real genre `"no wave"` and `genreUnheard`
        // phrasing (`"not heard"`, `"not played"`, `"not listened"`, `"not spun"`).
        if let kind = card?.kind,
           kind == .eraMix || kind == .genreMix || kind == .genreUnheard || kind == .moodMix {
            let bareMatches = bareGenreEraNegationPattern.matches(in: collapsed, range: range)
            for m in bareMatches {
                guard let kwRange = Range(m.range(at: 1), in: collapsed),
                      let nextRange = Range(m.range(at: 2), in: collapsed) else { return true }
                let kw = collapsed[kwRange].lowercased()
                let next = collapsed[nextRange].lowercased()
                if kw == "no" && next == "wave" {
                    if kind == .genreMix {
                        let hasNoWave = card?.resolvedGenres.contains { djNormalizeCuratedGenre($0) == "no wave" } ?? false
                        if hasNoWave { continue }
                    } else {
                        continue
                    }
                }
                if kind == .genreUnheard, kw == "not",
                   ["heard", "played", "listened", "spun"].contains(next) { continue }
                return true
            }
        }
        // Contextual negation (`", not ..."`, `", no ..."`, `"and not ..."`): refuse
        // unless the text starting at `"not"`/`"no"` is a complete validated artist
        // name on the card (e.g. `"Radiohead, No Doubt and Portishead"`, `"Bonobo and Not Waving"`).
        let matches = contextualNegationPattern.matches(in: collapsed, range: range)
        guard !matches.isEmpty else { return false }
        let namedArtists: [String]
        switch card?.kind {
        case .artistMix:      namedArtists = card?.artist.map { [$0.lowercased()] } ?? []
        case .multiArtistMix: namedArtists = card?.artists.map { $0.lowercased() } ?? []
        case .albumMix:       namedArtists = card?.albums.map { $0.lowercased() } ?? []
        case .genreMix:       namedArtists = card?.resolvedGenres.map { $0.lowercased() } ?? []
        default:              namedArtists = []
        }
        for m in matches {
            guard let swiftRange = Range(m.range, in: collapsed) else { return true }
            let matchedPrefix = collapsed[swiftRange].lowercased()
            let restStart: String.Index
            if matchedPrefix.hasPrefix(",") {
                restStart = collapsed.index(after: swiftRange.lowerBound)
            } else {
                // `"and not"` -> advance past `"and"` to start at `"not"`
                restStart = collapsed.index(swiftRange.lowerBound, offsetBy: 3)
            }
            let candidateTail = collapsed[restStart...]
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            let matchesArtist = namedArtists.contains { name in
                guard candidateTail.hasPrefix(name) else { return false }
                let tail = candidateTail.dropFirst(name.count)
                return tail.isEmpty
                    || tail.hasPrefix(",")
                    || tail.hasPrefix(" and ")
                    || tail.hasPrefix(" & ")
                    || tail == " please"
                    || tail == " pls"
                    || tail == " music"
                    || tail == " songs"
                    || tail == " mix"
            }
            if !matchesArtist { return true }
        }
        return false
    }
}

// MARK: - The factory

enum DJReaders {
    /// The reader the app uses. Building one never contacts a model.
    static func makeDefault() -> DJReader {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            return DJBackedReader(backend: DJAppleBackend())
        }
        return DJUnavailableReader(.notThisMac)
        #else
        return DJUnavailableReader(.builtWithoutDJ)
        #endif
    }
}
