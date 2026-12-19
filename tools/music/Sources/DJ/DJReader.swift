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
        case genreUnheard
        case eraMix
        case moodMix
        case unsupported
    }

    /// The longest artist or genre the DJ will carry, after trimming.
    static let maxFieldLength = 100
    /// Maximum distinct artists in a `multiArtistMix`.
    static let maxArtists = 5
    /// Earliest release year accepted in an `eraMix`.
    static let minYear = 1900
    /// Maximum year span (`endYear - startYear`) accepted in an `eraMix`.
    static let maxYearSpan = 100

    let kind: Kind
    let artist: String?
    let artists: [String]
    let genre: String?
    let startYear: Int?
    let endYear: Int?
    let mood: DJMood?

    init(kind: Kind, artist: String? = nil, artists: [String] = [],
         genre: String? = nil, startYear: Int? = nil, endYear: Int? = nil,
         mood: DJMood? = nil) {
        self.kind = kind
        self.artist = artist
        self.artists = artists
        self.genre = genre
        self.startYear = startYear
        self.endYear = endYear
        self.mood = mood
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

        case Kind.genreUnheard.rawValue:
            guard let genre = cleanField(raw.genre) else { return .unsupported }
            return DJCard(kind: .genreUnheard, genre: genre)

        case Kind.eraMix.rawValue:
            guard let start = raw.startYear, let end = raw.endYear,
                  start >= minYear,
                  start <= end,
                  end <= currentYear + 1,
                  (end - start) <= maxYearSpan
            else { return .unsupported }
            let genre = tryOptionalGenre(raw.genre)
            guard genre.valid else { return .unsupported }
            return DJCard(kind: .eraMix, genre: genre.value, startYear: start, endYear: end)

        case Kind.moodMix.rawValue:
            guard let mood = DJMood.parse(raw.mood) else { return .unsupported }
            let genre = tryOptionalGenre(raw.genre)
            guard genre.valid else { return .unsupported }
            return DJCard(kind: .moodMix, genre: genre.value, mood: mood)

        default:
            return .unsupported
        }
    }

    /// Optional genre field: `nil` or blank is absent (valid); non-blank must pass `cleanField`
    /// so control characters or overlong strings fail closed instead of silently vanishing.
    private static func tryOptionalGenre(_ raw: String?) -> (valid: Bool, value: String?) {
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
    private static func cleanField(_ value: String?) -> String? {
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
    var genre: String?
    var startYear: Int?
    var endYear: Int?
    var mood: String?

    init(kind: String, artist: String? = nil, artists: [String]? = nil,
         genre: String? = nil, startYear: Int? = nil, endYear: Int? = nil,
         mood: String? = nil) {
        self.kind = kind
        self.artist = artist
        self.artists = artists
        self.genre = genre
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

        let card = DJCard.validated(raw)
        // Defence in depth: the model is told to refuse these, but a returned
        // card for a "like X" or "not X" request is exactly the misread this DJ
        // cannot honour, so code refuses it too (while preserving comma-separated
        // artist lists containing real artist names like "No Doubt" / "Not Waving").
        if card.kind != .unsupported, DJRequestPhrases.isSimilarityOrNegation(trimmed, card: card) {
            return .card(.unsupported)
        }
        return .card(card)
    }
}

/// Phrases that mean "similar to" or "not": things the DJ has no data for.
/// Phrase-based on purpose: bare words ("no", "like", "but", "skip") are inside
/// real artist names (No Doubt, Nothing But Thieves, Skip James).
enum DJRequestPhrases {
    private static let contextualNegationPattern: NSRegularExpression =
        try! NSRegularExpression(pattern: #"(?:,\s*(not|no)|\band\s+not)\b"#, options: [.caseInsensitive])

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
        // Contextual negation (`", not ..."`, `", no ..."`, `"and not ..."`): refuse
        // unless the text starting at `"not"`/`"no"` is a complete validated artist
        // name on the card (e.g. `"Radiohead, No Doubt and Portishead"`, `"Bonobo and Not Waving"`).
        let matches = contextualNegationPattern.matches(in: collapsed, range: range)
        guard !matches.isEmpty else { return false }
        let namedArtists: [String]
        switch card?.kind {
        case .artistMix:      namedArtists = card?.artist.map { [$0.lowercased()] } ?? []
        case .multiArtistMix: namedArtists = card?.artists.map { $0.lowercased() } ?? []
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
