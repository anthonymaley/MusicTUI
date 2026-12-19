// tools/music/Sources/DJ/DJEraPick.swift
//
// Era / decade requests ("90s trip hop", "1970s jazz", "80s music", "1994")
// over MusicTUI's local Music.app library.
//
// Uses a dedicated, timed, bulk-column AppleScript read (one `of every track`
// per column, joined by record separator) bracketed by a trailing `persistent ID`
// re-read (`idsEnd`) so same-count library churn fails closed as `.misaligned`.
// Year 0 (untagged) and unreadable years stay distinct and are never fabricated.
import Foundation

/// A track's release year as read from Music.app's library.
enum DJYear: Equatable {
    case year(Int)
    /// Music.app reported `0` (no year tag on the track).
    case missing
    /// Non-integer or out-of-range value: never treated as a valid year.
    case unreadable
}

/// One track of the library as the era read returns it.
struct DJLibraryEraSong: Equatable {
    let persistentID: String
    let name: String
    let artist: String
    let album: String
    let genre: String
    let year: DJYear
}

struct DJEraPick: Equatable {
    /// Frozen queue order: eligible songs uniformly sampled up to `limit`, shuffled.
    let picked: [DJLibraryEraSong]
    /// Total eligible songs before the limit.
    let eligible: Int
    /// In-scope songs with no year tag (`0`).
    let missingYear: Int
    /// In-scope songs whose year field could not be read.
    let unreadableYear: Int

    func line(startYear: Int, endYear: Int, genre: String?) -> String {
        djEraLine(startYear: startYear, endYear: endYear, genre: genre,
                  songs: picked.count, unreadableYear: unreadableYear)
    }
}

/// Human-readable label for a validated year range:
/// - `1990...1999` -> `"1990s"`
/// - `1994...1994` -> `"1994"`
/// - `1995...1999` -> `"1995–1999"`
func djEraLabel(startYear: Int, endYear: Int) -> String {
    if startYear == endYear { return "\(startYear)" }
    if startYear % 10 == 0 && endYear == startYear + 9 { return "\(startYear)s" }
    return "\(startYear)\u{2013}\(endYear)"
}

func djEraTitle(startYear: Int, endYear: Int, genre: String?) -> String {
    let era = djEraLabel(startYear: startYear, endYear: endYear)
    if let genre, !genre.isEmpty { return "\(era) \(genre)" }
    return era
}

func djEraLine(startYear: Int, endYear: Int, genre: String?, songs: Int, unreadableYear: Int = 0) -> String {
    let title = djEraTitle(startYear: startYear, endYear: endYear, genre: genre)
    let tail = unreadableYear > 0 ? " (\(unreadableYear) with an unreadable year skipped)" : ""
    return "\(title) \u{00B7} \(djCount(songs, "song"))\(tail)"
}

/// Filter library tracks to `startYear...endYear` (and optional `genre` via
/// token-boundary `djTokenGenreMatches`), then take a uniformly random `limit`
/// tracks in shuffled order.
func djPickEra(_ songs: [DJLibraryEraSong], startYear: Int, endYear: Int, genre: String?,
               limit: Int = djGenreSongLimit, shuffler: DJShuffling) -> DJEraPick {
    var eligible: [DJLibraryEraSong] = []
    var missingYear = 0
    var unreadableYear = 0
    for song in songs {
        if let genre, !djTokenGenreMatches(songGenre: song.genre, wanted: genre) { continue }
        switch song.year {
        case .year(let y):
            if (startYear...endYear).contains(y) { eligible.append(song) }
        case .missing:
            missingYear += 1
        case .unreadable:
            unreadableYear += 1
        }
    }
    let ordered = eligible.sorted { $0.persistentID < $1.persistentID }
    let taken = Array(shuffler.shuffled(ordered).prefix(max(0, limit)))
    return DJEraPick(picked: taken, eligible: eligible.count,
                     missingYear: missingYear, unreadableYear: unreadableYear)
}

// MARK: - The bulk read (MusicTUI's own data)

/// Seven bulk columns of every track in `playlist "Library"`, bracketed by a
/// trailing `persistent ID` re-read (`idsEnd`) so a same-count library reorder
/// or replacement between column reads fails closed as `.misaligned`.
func djLibraryEraScript() -> String {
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
    set yrs to (year of every track of lib) as text
    set idsEnd to (persistent ID of every track of lib) as text
    set AppleScript's text item delimiters to astid
    return ids & fs & ns & fs & ars & fs & als & fs & gs & fs & yrs & fs & idsEnd
    """
}

struct DJLibraryEraRead: Equatable {
    let songs: [DJLibraryEraSong]
    let skippedBadIDs: Int
}

/// Seven column blocks of equal row count with matching leading and trailing
/// persistent-ID vectors, or the whole read fails (`.misaligned`).
func djParseLibraryEraRead(_ raw: String) throws -> DJLibraryEraRead {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let blocks = trimmed.components(separatedBy: String(asFieldSep))
    guard blocks.count == 7 else { throw DJLibraryReadError.misaligned }
    let columns = blocks.map { $0.components(separatedBy: String(asRowSep)) }
    guard let count = columns.first?.count,
          columns.allSatisfy({ $0.count == count }),
          columns[0] == columns[6] else {
        throw DJLibraryReadError.misaligned
    }
    var songs: [DJLibraryEraSong] = []
    var bad = 0
    for i in 0..<count {
        let id = columns[0][i].uppercased()
        if id.isEmpty && count == 1 { continue }
        guard id.count == 16, id.allSatisfy(\.isHexDigit) else { bad += 1; continue }
        songs.append(DJLibraryEraSong(
            persistentID: id,
            name: columns[1][i],
            artist: columns[2][i],
            album: columns[3][i],
            genre: columns[4][i],
            year: djParseYear(columns[5][i])
        ))
    }
    return DJLibraryEraRead(songs: songs, skippedBadIDs: bad)
}

private func djParseYear(_ token: String) -> DJYear {
    let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !t.isEmpty, t.allSatisfy(\.isNumber), let value = Int(t) else { return .unreadable }
    if value == 0 { return .missing }
    guard (1000...9999).contains(value) else { return .unreadable }
    return .year(value)
}

/// Run the era library read under `DJLibraryTiming.timeoutSeconds`.
func djReadLibraryForEra(run: (String, TimeInterval) throws -> String) throws -> DJLibraryEraRead {
    let raw: String
    do {
        raw = try run(djLibraryEraScript(), DJLibraryTiming.timeoutSeconds)
    } catch let error as AppleScriptBackend.ScriptError {
        if case .timeout = error { throw DJLibraryReadError.timedOut }
        throw DJLibraryReadError.failed(djErrorText(error))
    } catch {
        throw DJLibraryReadError.failed(djErrorText(error))
    }
    return try djParseLibraryEraRead(raw)
}

/// Build an app-owned persistent-ID queue from picked era songs (fail closed on any bad ID).
func djOpenEraQueue(_ songs: [DJLibraryEraSong], title: String) -> AppQueue? {
    djBuildPersistentIDQueue(items: songs.map { ($0.persistentID, $0.name, $0.artist, $0.album) }, title: title)
}
