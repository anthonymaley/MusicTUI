// tools/music/Sources/DJ/DJMoodPick.swift
//
// Mood and energy requests ("chill late night jazz", "upbeat workout electronic",
// "mellow focus") over MusicTUI's local Music.app library.
//
// Honest metadata matching only: maps each curated `DJMood` onto real track
// genres, user-entered Grouping/Comment tags, and BPM metadata (when tagged).
// Never fabricates audio-analysis scores; explicitly rejects tracks whose tagged
// BPM directly contradicts the requested energy level; fails closed when an
// explicit genre + mood combination has no supporting evidence in the library.
import Foundation

/// Normalize a genre label for exact curated mood comparison: lowercase, expand
/// `&` to `and` (so `"R&B"` == `"r and b"` and `"Drum & Bass"` == `"drum and bass"`),
/// replace punctuation/separators with single spaces (so `"Post-Rock"` == `"post rock"`,
/// `"Hip-Hop"` == `"hip hop"`, `"Lo-Fi"` == `"lo fi"`), never substring-matching
/// distinct genres like `"Rock"` into `"Soft Rock"` or `"Trap"` into `"Rap"`.
func djNormalizeCuratedGenre(_ raw: String) -> String {
    let working = raw
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
        .replacingOccurrences(of: "&", with: " and ")
    var out = ""
    for scalar in working.unicodeScalars {
        if CharacterSet.alphanumerics.contains(scalar) {
            out.unicodeScalars.append(scalar)
        } else if out.last != " " && !out.isEmpty {
            out.append(" ")
        }
    }
    return out.trimmingCharacters(in: .whitespaces)
}

/// Shared directional normalized token-boundary genre comparison used by
/// Plain Genre, Era, and Mood pickers.
/// Matches whole normalized words inside the track's own genre (`paddedSong.contains(paddedWanted)`),
/// so `"jazz fusion"` matches `"Jazz Fusion"` (not generic `"Jazz"`), `"trip hop"` matches
/// `"Trip Hop"` / `"Trip-Hop"`, and `"jazz"` still matches `"Jazz"` and `"Vocal Jazz"`.
func djTokenGenreMatchesNormalized(normalizedSong: String, paddedWanted: String) -> Bool {
    guard !normalizedSong.isEmpty else { return false }
    let paddedSong = " \(normalizedSong) "
    return paddedSong.contains(paddedWanted)
}

/// Token-boundary genre match for era and mood requests: normalizes punctuation
/// (`"Trip-Hop"` == `"trip hop"`) and matches whole normalized words only, so
/// `"Jazz"` matches `"Vocal Jazz"` while `"Trap"` never accidentally matches `"Rap"`.
func djTokenGenreMatches(songGenre: String, wanted: String) -> Bool {
    let want = djNormalizeCuratedGenre(wanted)
    guard !want.isEmpty else { return false }
    return djTokenGenreMatchesNormalized(normalizedSong: djNormalizeCuratedGenre(songGenre),
                                         paddedWanted: " \(want) ")
}

extension DJMood {
    /// Library genres (normalized exact matches / explicit aliases) that genuinely
    /// align with this mood profile. Separated from free-text `djGenreMatches` so
    /// bare `"Rock"` never accidentally matches `"Soft Rock"` or `"Post-Rock"`.
    var genres: [String] {
        switch self {
        case .chill:
            return ["Chill", "Chillout", "Downtempo", "Ambient", "Lo-Fi", "Lounge",
                    "Trip Hop", "Neo-Soul", "Soul", "R&B/Soul", "Bossa Nova", "Jazz",
                    "Vocal Jazz", "Smooth Jazz", "Cool Jazz", "Acoustic"]
        case .focus:
            return ["Ambient", "Classical", "Instrumental", "Post-Rock", "Lo-Fi",
                    "Minimal", "Soundtrack", "Neo-Classical", "Electronic", "Jazz",
                    "Downtempo", "Chillout"]
        case .lateNight:
            return ["Jazz", "Vocal Jazz", "Smooth Jazz", "Cool Jazz", "Ambient",
                    "Downtempo", "Trip Hop", "Soul", "Neo-Soul", "R&B", "R&B/Soul",
                    "Blues", "Lo-Fi", "Chillout", "Deep House"]
        case .mellow:
            return ["Folk", "Acoustic", "Indie Folk", "Jazz", "Vocal Jazz",
                    "Smooth Jazz", "Cool Jazz", "Soul", "Neo-Soul", "R&B/Soul",
                    "Soft Rock", "Singer/Songwriter", "Bossa Nova", "Ambient",
                    "Chill", "Chillout", "Downtempo"]
        case .upbeat:
            return ["Pop", "Funk", "Disco", "Dance", "Indie Pop", "Nu-Disco",
                    "House", "Soul", "R&B/Soul", "Motown", "Ska", "Reggae", "Electronic"]
        case .workout:
            return ["Dance", "Electronic", "House", "Techno", "Drum & Bass", "DnB",
                    "Hip-Hop", "Rap", "Rock", "Hard Rock", "Punk", "Metal", "Pop",
                    "Funk", "Disco"]
        case .energetic:
            return ["Rock", "Alternative", "Indie Rock", "Hard Rock", "Punk", "Metal",
                    "Dance", "Electronic", "House", "Techno", "Drum & Bass", "DnB",
                    "Funk", "Hip-Hop", "Pop"]
        case .melancholy:
            return ["Indie", "Folk", "Indie Folk", "Singer/Songwriter", "Alternative",
                    "Slowcore", "Blues", "Classical", "Ambient", "Acoustic", "Soul",
                    "Trip Hop"]
        }
    }

    /// Precomputed immutable normalized genre sets per mood (built once; never
    /// recomputed per library track).
    private static let cachedNormalizedGenres: [DJMood: Set<String>] = Dictionary(
        uniqueKeysWithValues: DJMood.allCases.map { mood in
            (mood, Set(mood.genres.map(djNormalizeCuratedGenre)))
        }
    )

    /// Precomputed immutable normalized tag keywords per mood (built once).
    private static let cachedNormalizedKeywords: [DJMood: [String]] = Dictionary(
        uniqueKeysWithValues: DJMood.allCases.map { mood in
            (mood, mood.tagKeywords.map(djNormalizeCuratedGenre).filter { !$0.isEmpty })
        }
    )

    var normalizedGenres: Set<String> {
        Self.cachedNormalizedGenres[self] ?? []
    }

    var normalizedTagKeywords: [String] {
        Self.cachedNormalizedKeywords[self] ?? []
    }

    /// Case-insensitive tag phrases matched against user Grouping / Comment fields.
    var tagKeywords: [String] {
        switch self {
        case .chill:      return ["chill", "chillout", "relax", "relaxed", "calm", "laid back", "downtempo"]
        case .focus:      return ["focus", "study", "work", "coding", "deep work", "concentration", "instrumental"]
        case .lateNight:  return ["late night", "midnight", "after hours", "nocturne", "night", "3am"]
        case .mellow:     return ["mellow", "gentle", "soft", "easy", "acoustic", "quiet", "warm"]
        case .upbeat:     return ["upbeat", "happy", "feel good", "party", "sunny", "bright", "dance"]
        case .workout:    return ["workout", "gym", "run", "running", "cardio", "training", "pump", "hiit"]
        case .energetic:  return ["energetic", "energy", "high energy", "hype", "fast", "driving", "intense"]
        case .melancholy: return ["melancholy", "melancholic", "sad", "moody", "wistful", "somber", "rainy"]
        }
    }

    /// Preferred BPM range when a track actually carries a non-zero BPM tag.
    var targetBPMRange: ClosedRange<Int> {
        switch self {
        case .chill, .mellow, .lateNight, .melancholy: return 40...112
        case .focus:                                   return 40...126
        case .upbeat, .workout, .energetic:            return 110...220
        }
    }

    /// Hard BPM ceiling/floor: a track explicitly tagged outside these bounds
    /// directly contradicts the requested energy level and is excluded.
    var acceptableBPMRange: ClosedRange<Int> {
        switch self {
        case .chill, .mellow, .lateNight, .melancholy: return 30...118
        case .focus:                                   return 30...135
        case .upbeat, .workout, .energetic:            return 100...240
        }
    }

    /// True only when the track's own normalized genre is an exact member of this
    /// mood's curated genre allowlist (never bidirectional substring matching).
    func matchesCuratedGenre(_ trackGenre: String) -> Bool {
        let norm = djNormalizeCuratedGenre(trackGenre)
        guard !norm.isEmpty else { return false }
        return normalizedGenres.contains(norm)
    }
}

/// One track of the library as the mood read returns it.
struct DJLibraryMoodSong: Equatable {
    let persistentID: String
    let name: String
    let artist: String
    let album: String
    let genre: String
    let grouping: String
    let comment: String
    /// Non-zero BPM when tagged (1...400); nil when untagged (`0`) or unreadable.
    let bpm: Int?
}

struct DJMoodPick: Equatable {
    /// Frozen queue order, up to `limit`, shuffled.
    let picked: [DJLibraryMoodSong]
    /// Total eligible songs before the limit.
    let eligible: Int
    /// How many eligible songs matched an explicit user Grouping/Comment tag (Tier 1).
    let taggedMatches: Int

    func line(mood: DJMood, genre: String?) -> String {
        djMoodLine(mood: mood, genre: genre, songs: picked.count)
    }
}

func djMoodTitle(mood: DJMood, genre: String?) -> String {
    if let genre, !genre.isEmpty { return "\(mood.displayName) \(genre)" }
    return mood.displayName
}

func djMoodLine(mood: DJMood, genre: String?, songs: Int) -> String {
    if let genre, !genre.isEmpty {
        return "\(mood.displayName) \(genre) \u{00B7} \(djCount(songs, "song"))"
    }
    return "\(mood.displayName) (library genres & tags) \u{00B7} \(djCount(songs, "song"))"
}

/// Case-insensitive word-boundary match of any mood keyword inside `text`.
func djMoodTextMatches(_ text: String, keywords: [String]) -> Bool {
    let normalizedKeywords = keywords.map(djNormalizeCuratedGenre).filter { !$0.isEmpty }
    return djMoodTextMatchesNormalized(text, normalizedKeywords: normalizedKeywords)
}

/// Fast path taking pre-normalized keywords (`DJMood.normalizedTagKeywords`).
private func djMoodTextMatchesNormalized(_ text: String, normalizedKeywords: [String]) -> Bool {
    let normalized = djNormalizeCuratedGenre(text)
    guard !normalized.isEmpty else { return false }
    let padded = " \(normalized) "
    for kw in normalizedKeywords {
        if padded.contains(" \(kw) ") { return true }
    }
    return false
}

/// Select library tracks honestly matching `mood` (and optional `genre`).
///
/// Evidence hierarchy (strictly from the track's own metadata; never inferred
/// from the user's requested genre string):
/// - Tier 1: Explicit user Grouping/Comment tag match (`taggedMatches`).
/// - Tier 2: Track's own genre is in the mood's exact curated genre allowlist.
/// - Tier 3 (explicit `genre` requests only): Track matches the requested genre
///   via token-boundary `djTokenGenreMatches` and carries an explicit BPM tag
///   inside `mood.targetBPMRange`.
/// Tracks whose explicit BPM lies outside `mood.acceptableBPMRange` are always
/// excluded regardless of genre or tags. Selection fills up to `limit` in Tier 1
/// -> Tier 2 -> Tier 3 order, then shuffles the final chosen queue.
func djPickMood(_ songs: [DJLibraryMoodSong], mood: DJMood, genre: String?,
                limit: Int = djGenreSongLimit, shuffler: DJShuffling) -> DJMoodPick {
    var tier1Tags: [DJLibraryMoodSong] = []
    var tier2Genres: [DJLibraryMoodSong] = []
    var tier3BPM: [DJLibraryMoodSong] = []
    let curatedSet = mood.normalizedGenres
    let keywords = mood.normalizedTagKeywords
    let acceptableBPM = mood.acceptableBPMRange
    let targetBPM = mood.targetBPMRange
    let normalizedRequestedGenre = genre.map(djNormalizeCuratedGenre)
    let paddedRequestedGenre = normalizedRequestedGenre.flatMap { $0.isEmpty ? nil : " \($0) " }

    for song in songs {
        // Explicit BPM contradiction always excludes the track.
        if let bpm = song.bpm, !acceptableBPM.contains(bpm) { continue }

        let normSongGenre = djNormalizeCuratedGenre(song.genre)
        if let paddedWant = paddedRequestedGenre {
            guard djTokenGenreMatchesNormalized(normalizedSong: normSongGenre, paddedWanted: paddedWant) else { continue }
        } else if genre != nil {
            continue
        }

        let tagMatch = djMoodTextMatchesNormalized(song.grouping, normalizedKeywords: keywords)
            || djMoodTextMatchesNormalized(song.comment, normalizedKeywords: keywords)
        let curatedGenreMatch = !normSongGenre.isEmpty && curatedSet.contains(normSongGenre)
        let bpmInBand = song.bpm.map { targetBPM.contains($0) } ?? false

        if tagMatch {
            tier1Tags.append(song)
        } else if curatedGenreMatch {
            tier2Genres.append(song)
        } else if genre != nil, bpmInBand {
            tier3BPM.append(song)
        }
    }

    let eligible = tier1Tags.count + tier2Genres.count + tier3BPM.count
    let cap = max(0, limit)

    var chosen: [DJLibraryMoodSong] = []
    chosen.reserveCapacity(min(eligible, cap))
    for tier in [tier1Tags, tier2Genres, tier3BPM] {
        guard chosen.count < cap else { break }
        let sorted = tier.sorted { $0.persistentID < $1.persistentID }
        let remaining = cap - chosen.count
        if sorted.count <= remaining {
            chosen.append(contentsOf: sorted)
        } else {
            chosen.append(contentsOf: shuffler.shuffled(sorted).prefix(remaining))
        }
    }
    let finalOrder = shuffler.shuffled(chosen)
    return DJMoodPick(picked: finalOrder, eligible: eligible, taggedMatches: tier1Tags.count)
}

// MARK: - The bulk read (MusicTUI's own data)

/// Nine bulk columns of every track in `playlist "Library"`, bracketed by a
/// trailing `persistent ID` re-read (`idsEnd`) so a same-count library reorder
/// or replacement between column reads fails closed as `.misaligned`.
func djLibraryMoodScript() -> String {
    """
    set astid to AppleScript's text item delimiters
    set fs to (ASCII character 31)
    set rs to (ASCII character 30)
    set lib to playlist "Library"
    set AppleScript's text item delimiters to rs
    set ids to (persistent ID of every track of lib) as text
    set ns to (name of every track of lib) as text
    set ars to (artist of every track of lib) as text
    set als to (album of every track of lib) as text
    set gs to (genre of every track of lib) as text
    set grps to (grouping of every track of lib) as text
    set cmts to (comment of every track of lib) as text
    set bpms to (bpm of every track of lib) as text
    set idsEnd to (persistent ID of every track of lib) as text
    set AppleScript's text item delimiters to astid
    return ids & fs & ns & fs & ars & fs & als & fs & gs & fs & grps & fs & cmts & fs & bpms & fs & idsEnd
    """
}

struct DJLibraryMoodRead: Equatable {
    let songs: [DJLibraryMoodSong]
    let skippedBadIDs: Int
}

/// Nine column blocks of equal row count with matching leading and trailing
/// persistent-ID vectors, or the whole read fails (`.misaligned`).
func djParseLibraryMoodRead(_ raw: String) throws -> DJLibraryMoodRead {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let blocks = trimmed.components(separatedBy: String(asFieldSep))
    guard blocks.count == 9 else { throw DJLibraryReadError.misaligned }
    let columns = blocks.map { $0.components(separatedBy: String(asRowSep)) }
    guard let count = columns.first?.count,
          columns.allSatisfy({ $0.count == count }),
          columns[0] == columns[8] else {
        throw DJLibraryReadError.misaligned
    }
    var songs: [DJLibraryMoodSong] = []
    var bad = 0
    for i in 0..<count {
        let id = columns[0][i].uppercased()
        if id.isEmpty && count == 1 { continue }
        guard id.count == 16, id.allSatisfy(\.isHexDigit) else { bad += 1; continue }
        songs.append(DJLibraryMoodSong(
            persistentID: id,
            name: columns[1][i],
            artist: columns[2][i],
            album: columns[3][i],
            genre: columns[4][i],
            grouping: columns[5][i],
            comment: columns[6][i],
            bpm: djParseBPM(columns[7][i])
        ))
    }
    return DJLibraryMoodRead(songs: songs, skippedBadIDs: bad)
}

private func djParseBPM(_ token: String) -> Int? {
    let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !t.isEmpty, t.allSatisfy(\.isNumber), let value = Int(t), (1...400).contains(value) else {
        return nil
    }
    return value
}

/// Run the mood library read under `DJLibraryTiming.timeoutSeconds`.
func djReadLibraryForMood(run: (String, TimeInterval) throws -> String) throws -> DJLibraryMoodRead {
    let raw: String
    do {
        raw = try run(djLibraryMoodScript(), DJLibraryTiming.timeoutSeconds)
    } catch let error as AppleScriptBackend.ScriptError {
        if case .timeout = error { throw DJLibraryReadError.timedOut }
        throw DJLibraryReadError.failed(djErrorText(error))
    } catch {
        throw DJLibraryReadError.failed(djErrorText(error))
    }
    return try djParseLibraryMoodRead(raw)
}

/// Build an app-owned persistent-ID queue from picked mood songs (fail closed on any bad ID).
func djOpenMoodQueue(_ songs: [DJLibraryMoodSong], title: String) -> AppQueue? {
    djBuildPersistentIDQueue(items: songs.map { ($0.persistentID, $0.name, $0.artist, $0.album) }, title: title)
}
