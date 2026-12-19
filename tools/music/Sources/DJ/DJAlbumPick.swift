// tools/music/Sources/DJ/DJAlbumPick.swift
//
// Plain genre mixes ("jazz fusion", "dub techno") and specific album mixes
// ("mix radiohead in rainbows and king of limbs and play").
//
// - Local Music.app library (`.open` + `.musicApp`): uses a shared fast
//   7-column bulk AppleScript read (`ids, ns, ars, aars, als, gs, idsEnd`)
//   bracketed by a trailing `persistent ID` re-read so library churn fails
//   closed as `.misaligned`.
// - Companion catalogue (`.spandacMac` + iPhone/iPad output): `albumMix` also
//   resolves albums via `DJCatalogue` (`artistAlbums` by resolved artist ID when
//   an artist was named, or unambiguous `browseCatalogue` when no artist was
//   named + `containerTracks`) and builds a balanced round-robin `DJArtistMix`
//   where EVERY requested album contributes a distinct track ID and exact title.
import Foundation

// MARK: - Shared local catalog bulk read

/// One track of the local Music.app library for plain-genre and album-mix reads.
struct DJLibraryCatalogSong: Equatable {
    let persistentID: String
    let name: String
    let artist: String
    let albumArtist: String
    let album: String
    let genre: String

    init(persistentID: String, name: String, artist: String, albumArtist: String = "",
         album: String, genre: String) {
        self.persistentID = persistentID
        self.name = name
        self.artist = artist
        self.albumArtist = albumArtist
        self.album = album
        self.genre = genre
    }

    /// Album owner for artist attribution: prefers `albumArtist` when tagged so
    /// collaborations/guest tracks on an album stay grouped with the album artist.
    var effectiveAlbumArtist: String {
        let trimmed = albumArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? artist : trimmed
    }
}

/// Seven bulk columns of every track in `playlist "Library"`, bracketed by a
/// trailing `persistent ID` re-read (`idsEnd`) so a same-count library reorder
/// or replacement between column reads fails closed as `.misaligned`.
func djLibraryCatalogScript() -> String {
    """
    set astid to AppleScript's text item delimiters
    set fs to (ASCII character 31)
    set rs to (ASCII character 30)
    set lib to playlist "Library"
    set AppleScript's text item delimiters to rs
    set ids to (persistent ID of every track of lib) as text
    set ns to (name of every track of lib) as text
    set ars to (artist of every track of lib) as text
    set aars to (album artist of every track of lib) as text
    set als to (album of every track of lib) as text
    set gs to (genre of every track of lib) as text
    set idsEnd to (persistent ID of every track of lib) as text
    set AppleScript's text item delimiters to astid
    return ids & fs & ns & fs & ars & fs & aars & fs & als & fs & gs & fs & idsEnd
    """
}

struct DJLibraryCatalogRead: Equatable {
    let songs: [DJLibraryCatalogSong]
    let skippedBadIDs: Int
}

/// Seven column blocks of equal row count with matching leading and trailing
/// persistent-ID vectors, or the whole read fails (`.misaligned`).
func djParseLibraryCatalogRead(_ raw: String) throws -> DJLibraryCatalogRead {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let blocks = trimmed.components(separatedBy: String(asFieldSep))
    guard blocks.count == 7 else { throw DJLibraryReadError.misaligned }
    let columns = blocks.map { $0.components(separatedBy: String(asRowSep)) }
    guard let count = columns.first?.count,
          columns.allSatisfy({ $0.count == count }),
          columns[0] == columns[6] else {
        throw DJLibraryReadError.misaligned
    }
    var songs: [DJLibraryCatalogSong] = []
    var bad = 0
    for i in 0..<count {
        let id = columns[0][i].uppercased()
        if id.isEmpty && count == 1 { continue }
        guard id.count == 16, id.allSatisfy(\.isHexDigit) else { bad += 1; continue }
        songs.append(DJLibraryCatalogSong(
            persistentID: id,
            name: columns[1][i],
            artist: columns[2][i],
            albumArtist: columns[3][i],
            album: columns[4][i],
            genre: columns[5][i]
        ))
    }
    return DJLibraryCatalogRead(songs: songs, skippedBadIDs: bad)
}

/// Run the catalog library read under `DJLibraryTiming.timeoutSeconds`.
func djReadLibraryForCatalog(run: (String, TimeInterval) throws -> String) throws -> DJLibraryCatalogRead {
    let raw: String
    do {
        raw = try run(djLibraryCatalogScript(), DJLibraryTiming.timeoutSeconds)
    } catch let error as AppleScriptBackend.ScriptError {
        if case .timeout = error { throw DJLibraryReadError.timedOut }
        throw DJLibraryReadError.failed(djErrorText(error))
    } catch {
        throw DJLibraryReadError.failed(djErrorText(error))
    }
    return try djParseLibraryCatalogRead(raw)
}

/// Build an app-owned persistent-ID queue from picked catalog songs (fail closed on any bad ID).
/// Display metadata (`name`, `artist`, `album`, `title`) is sanitized via `DJBoxModel.clean`
/// so control characters can never reach Up Next or Now Playing; playback uses `persistentID`.
func djOpenCatalogQueue(_ songs: [DJLibraryCatalogSong], title: String) -> AppQueue? {
    djBuildPersistentIDQueue(
        items: songs.map { ($0.persistentID, DJBoxModel.clean($0.name),
                            DJBoxModel.clean($0.artist), DJBoxModel.clean($0.album)) },
        title: DJBoxModel.clean(title)
    )
}

// MARK: - Plain genre mix (1 to 5 genres)

struct DJPlainGenrePick: Equatable {
    /// Frozen queue order: eligible songs uniformly sampled up to `limit`, shuffled.
    let picked: [DJLibraryCatalogSong]
    /// Total eligible songs before the limit.
    let eligible: Int

    func line(genre: String) -> String {
        djPlainGenreLine(genre: genre, songs: picked.count)
    }
}

func djGenreMixTitle(genres: [String]) -> String {
    djJoinArtistNames(genres.map { DJBoxModel.clean($0) }.filter { !$0.isEmpty })
}

func djPlainGenreLine(genre: String, songs: Int) -> String {
    "\(DJBoxModel.clean(genre)) \u{00B7} \(djCount(songs, "song"))"
}

func djGenreMixLine(genres: [String], songs: Int) -> String {
    "\(djGenreMixTitle(genres: genres)) \u{00B7} \(djCount(songs, "song"))"
}

/// Filter library tracks to a single `genre` using directional whole-token matching
/// (`"jazz fusion"` matches `"Jazz Fusion"`, not generic `"Jazz"`), then take a
/// uniformly random `limit` tracks in shuffled order.
func djPickPlainGenre(_ songs: [DJLibraryCatalogSong], genre: String,
                      limit: Int = djGenreSongLimit, shuffler: DJShuffling) -> DJPlainGenrePick {
    let want = djNormalizeCuratedGenre(genre)
    guard !want.isEmpty else { return DJPlainGenrePick(picked: [], eligible: 0) }
    let paddedWant = " \(want) "
    let eligible = songs.filter { song in
        djTokenGenreMatchesNormalized(normalizedSong: djNormalizeCuratedGenre(song.genre),
                                      paddedWanted: paddedWant)
    }
    let ordered = eligible.sorted { $0.persistentID < $1.persistentID }
    let taken = Array(shuffler.shuffled(ordered).prefix(max(0, limit)))
    return DJPlainGenrePick(picked: taken, eligible: eligible.count)
}

enum DJMultiGenrePickResult: Equatable {
    case picked(songs: [DJLibraryCatalogSong])
    case missingGenre(String)
}

/// Pick a balanced mix across 1–5 requested genres from the local Music.app library.
///
/// - Uses directional whole-token matching (`djTokenGenreMatchesNormalized`) per genre.
/// - Fails closed with `.missingGenre` if ANY requested genre has zero matching songs.
/// - For 1 genre, behaves identically to `djPickPlainGenre`.
/// - For 2–5 genres, reserves 1 track per genre (smallest bucket first, preferring
///   tracks matching fewer genres so rare genres like `Fusion` are never starved by
///   hybrid-tagged tracks), then fills remaining slots up to `limit` via balanced
///   round-robin across all requested genres with track-ID deduplication, and shuffles
///   the final queue order.
func djPickMultiGenre(_ songs: [DJLibraryCatalogSong], genres: [String],
                      limit: Int = djGenreSongLimit, shuffler: DJShuffling) -> DJMultiGenrePickResult {
    guard !genres.isEmpty else { return .missingGenre("") }
    if genres.count == 1 {
        let single = djPickPlainGenre(songs, genre: genres[0], limit: limit, shuffler: shuffler)
        guard !single.picked.isEmpty else { return .missingGenre(genres[0]) }
        return .picked(songs: single.picked)
    }

    let indexedSongs = songs.map { (song: $0, normGenre: djNormalizeCuratedGenre($0.genre)) }
    var rawBuckets: [[DJLibraryCatalogSong]] = []
    var genreHitCountByID: [String: Int] = [:]
    for genre in genres {
        let want = djNormalizeCuratedGenre(genre)
        guard !want.isEmpty else { return .missingGenre(genre) }
        let paddedWant = " \(want) "
        let matching = indexedSongs
            .filter { djTokenGenreMatchesNormalized(normalizedSong: $0.normGenre, paddedWanted: paddedWant) }
            .map(\.song)
            .sorted { $0.persistentID < $1.persistentID }
        guard !matching.isEmpty else { return .missingGenre(genre) }
        for s in matching { genreHitCountByID[s.persistentID, default: 0] += 1 }
        rawBuckets.append(shuffler.shuffled(matching))
    }

    let cap = max(0, limit)
    guard cap > 0 else { return .picked(songs: []) }

    var chosen: [DJLibraryCatalogSong] = []
    var usedIDs = Set<String>()

    // Step 1: Reserve 1 song per genre (smallest buckets first), preferring tracks
    // that belong only to this genre so shared hybrid tracks remain available if needed.
    let reserveOrder = (0..<rawBuckets.count).sorted { rawBuckets[$0].count < rawBuckets[$1].count }
    for idx in reserveOrder where chosen.count < cap {
        let bucket = rawBuckets[idx]
        if let preferred = bucket.first(where: { !usedIDs.contains($0.persistentID) && (genreHitCountByID[$0.persistentID] ?? 1) == 1 }) {
            usedIDs.insert(preferred.persistentID)
            chosen.append(preferred)
        } else if let anyUnused = bucket.first(where: { !usedIDs.contains($0.persistentID) }) {
            usedIDs.insert(anyUnused.persistentID)
            chosen.append(anyUnused)
        }
        // If every song in this bucket is already in `usedIDs` (e.g. a single hybrid track
        // matching two requested genres), that song is already in `chosen` and covers it.
    }

    // Step 2: Balanced round-robin fill up to `cap`, deduplicating by persistentID.
    var cursors = Array(repeating: 0, count: rawBuckets.count)
    var madeProgress = true
    while chosen.count < cap && madeProgress {
        madeProgress = false
        for i in 0..<rawBuckets.count where chosen.count < cap {
            while cursors[i] < rawBuckets[i].count {
                let candidate = rawBuckets[i][cursors[i]]
                cursors[i] += 1
                if usedIDs.insert(candidate.persistentID).inserted {
                    chosen.append(candidate)
                    madeProgress = true
                    break
                }
            }
        }
    }

    return .picked(songs: shuffler.shuffled(chosen))
}

// MARK: - Album title normalization & matching

private let djAlbumEditionPattern: NSRegularExpression = try! NSRegularExpression(
    pattern: #"\s*(?:\([^)]*\b(?:deluxe|super deluxe|remaster(?:ed)?|anniversary|expanded|bonus tracks?(?: edition)?|edition)\b[^)]*\)|\[[^\]]*\b(?:deluxe|super deluxe|remaster(?:ed)?|anniversary|expanded|bonus tracks?(?: edition)?|edition)\b[^\]]*\])\s*$"#,
    options: [.caseInsensitive]
)

/// Literal normalized album title (preserves parentheticals/editions, folds case
/// and punctuation, strips a leading `"the "` or `"a "` when non-empty remainder
/// exists, and falls back to lowercased trimmed text for punctuation-only titles
/// like `"( )"`). Used as Pass 1 before edition folding.
func djNormalizeAlbumTitleLiteral(_ raw: String) -> String {
    let working = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !working.isEmpty else { return "" }
    let norm = djNormalizeCuratedGenre(working)
    if norm.isEmpty {
        return working.lowercased()
    }
    for article in ["the ", "a "] where norm.hasPrefix(article) {
        let rest = norm.dropFirst(article.count).trimmingCharacters(in: .whitespaces)
        if !rest.isEmpty { return rest }
    }
    return norm
}

/// Normalize an album title with trailing unambiguous edition suffixes removed:
/// - strips trailing parenthetical/bracketed edition/remaster tags (word-boundary
///   matched: `deluxe`, `remaster`/`remastered`, `anniversary`, `expanded`,
///   `bonus track(s)`, `edition`) when a non-empty base title remains, so
///   `"In Rainbows (Deluxe Edition)"` matches `"In Rainbows"` while
///   `"In Rainbows (Disk 2)"` and `"Kid A Mnesia"` stay distinct;
/// - applies `djNormalizeAlbumTitleLiteral`.
func djNormalizeAlbumTitle(_ raw: String) -> String {
    var working = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !working.isEmpty else { return "" }
    while true {
        let range = NSRange(working.startIndex..., in: working)
        guard let match = djAlbumEditionPattern.firstMatch(in: working, range: range),
              let swiftRange = Range(match.range, in: working) else { break }
        let stripped = String(working[..<swiftRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { break }
        working = stripped
    }
    return djNormalizeAlbumTitleLiteral(working)
}

/// True when `raw` explicitly carries a trailing edition qualifier (e.g.
/// `"(Deluxe Edition)"`, `"[Remastered]"`). Explicit edition requests must
/// match literally and never silently fall back to an unqualified edition.
func djAlbumHasEditionQualifier(_ raw: String) -> Bool {
    djNormalizeAlbumTitle(raw) != djNormalizeAlbumTitleLiteral(raw)
}
/// Human-readable sanitized title for an album mix (strips terminal control scalars):
/// - with artist: `"Radiohead: In Rainbows & The King of Limbs"`
/// - without artist: `"In Rainbows & The King of Limbs"`
func djAlbumMixTitle(artist: String?, albums: [String]) -> String {
    let cleanAlbums = albums.map { DJBoxModel.clean($0) }.filter { !$0.isEmpty }
    let joined = djJoinArtistNames(cleanAlbums)
    if let artist {
        let cleanArtist = DJBoxModel.clean(artist)
        if !cleanArtist.isEmpty { return "\(cleanArtist): \(joined)" }
    }
    return joined
}

func djAlbumMixLine(artist: String?, albums: [String], songs: Int) -> String {
    "\(djAlbumMixTitle(artist: artist, albums: albums)) \u{00B7} \(djCount(songs, "song"))"
}

// MARK: - Local Music.app album mix

enum DJAlbumPickResult: Equatable {
    case picked(songs: [DJLibraryCatalogSong], matchedAlbums: [String])
    case missingAlbum(album: String, artist: String?)
    case ambiguousAlbum(album: String)
}

/// Pick a balanced mix across 1–5 requested albums from the local Music.app library.
///
/// Matching guarantees:
/// - Never substitutes a different album via partial/substring containment:
///   prefers literal normalized equality first, then edition-stripped equality.
/// - With `artist`: matches albums whose `albumArtist` (or track `artist` when
///   `albumArtist` is empty) equals the normalized artist name, keeping guest /
///   collaboration tracks on that album intact.
/// - Without `artist`: fails closed as `.ambiguousAlbum` if multiple distinct
///   album artists have an album with that title (never pools unrelated artists).
/// - Fails closed with `.missingAlbum` if ANY requested album has zero matches.
/// - Guarantees every requested album is represented whenever `limit >= albums.count`.
func djPickAlbumMix(_ songs: [DJLibraryCatalogSong], artist: String?, albums: [String],
                    limit: Int = djGenreSongLimit, shuffler: DJShuffling) -> DJAlbumPickResult {
    guard !albums.isEmpty else { return .missingAlbum(album: "", artist: artist) }
    let artistScoped: [DJLibraryCatalogSong]
    if let artist, !artist.isEmpty {
        let wantExact = djNormalizedArtistName(artist)
        artistScoped = songs.filter { song in
            let aa = song.albumArtist.trimmingCharacters(in: .whitespacesAndNewlines)
            if !aa.isEmpty {
                return djNormalizedArtistName(aa) == wantExact
            }
            return djNormalizedArtistName(song.artist) == wantExact
        }
    } else {
        artistScoped = songs
    }

    var matchedBuckets = Array<[DJLibraryCatalogSong]?>(repeating: nil, count: albums.count)
    var matchedTitles = Array<String?>(repeating: nil, count: albums.count)
    var usedIDs = Set<String>()

    // Order-independent two-phase allocation:
    // Phase 1: literal matches (explicitly edition-qualified requests first,
    // then unqualified literal requests) so an unqualified fallback never steals
    // tracks belonging to an explicitly requested edition in the same prompt.
    // Phase 2: edition-stripped fallback for remaining unqualified requests.
    let qualifiedIndices = albums.indices.filter { djAlbumHasEditionQualifier(albums[$0]) }
    let unqualifiedIndices = albums.indices.filter { !djAlbumHasEditionQualifier(albums[$0]) }

    func claimMatches(_ indices: [Int], fallbackEdition: Bool) -> DJAlbumPickResult? {
        for idx in indices where matchedBuckets[idx] == nil {
            let requested = albums[idx]
            let candidates: [DJLibraryCatalogSong]
            if fallbackEdition {
                let reqEdition = djNormalizeAlbumTitle(requested)
                candidates = artistScoped.filter { djNormalizeAlbumTitle($0.album) == reqEdition }
            } else {
                let reqLiteral = djNormalizeAlbumTitleLiteral(requested)
                candidates = artistScoped.filter { djNormalizeAlbumTitleLiteral($0.album) == reqLiteral }
            }
            let sorted = candidates.sorted { $0.persistentID < $1.persistentID }
            let available = sorted.filter { !usedIDs.contains($0.persistentID) }
            guard !available.isEmpty else { continue }
            if artist == nil {
                let owners = Set(available.map { djNormalizedArtistName($0.effectiveAlbumArtist) }.filter { !$0.isEmpty })
                if owners.count > 1 {
                    return .ambiguousAlbum(album: requested)
                }
            }
            for song in available { usedIDs.insert(song.persistentID) }
            let canonical = DJBoxModel.clean(djMostCommonTitle(available.map(\.album)) ?? requested)
            matchedTitles[idx] = canonical.isEmpty ? requested : canonical
            matchedBuckets[idx] = shuffler.shuffled(available)
        }
        return nil
    }

    if let err = claimMatches(qualifiedIndices, fallbackEdition: false) { return err }
    if let err = claimMatches(unqualifiedIndices, fallbackEdition: false) { return err }
    if let err = claimMatches(unqualifiedIndices, fallbackEdition: true) { return err }

    var buckets: [[DJLibraryCatalogSong]] = []
    var finalTitles: [String] = []
    for idx in albums.indices {
        guard let bucket = matchedBuckets[idx], let title = matchedTitles[idx] else {
            return .missingAlbum(album: albums[idx], artist: artist)
        }
        buckets.append(bucket)
        finalTitles.append(title)
    }

    let cap = max(0, limit)
    guard cap > 0 else { return .picked(songs: [], matchedAlbums: finalTitles) }

    // Balanced round-robin across all requested album buckets up to `cap`.
    var chosen: [DJLibraryCatalogSong] = []
    chosen.reserveCapacity(min(cap, buckets.reduce(0) { $0 + $1.count }))
    var cursors = Array(repeating: 0, count: buckets.count)
    var madeProgress = true
    while chosen.count < cap && madeProgress {
        madeProgress = false
        for i in 0..<buckets.count where chosen.count < cap {
            let c = cursors[i]
            if c < buckets[i].count {
                chosen.append(buckets[i][c])
                cursors[i] = c + 1
                madeProgress = true
            }
        }
    }
    return .picked(songs: shuffler.shuffled(chosen), matchedAlbums: finalTitles)
}

private func djMostCommonTitle(_ titles: [String]) -> String? {
    var counts: [String: Int] = [:]
    var order: [String] = []
    for t in titles where !t.isEmpty {
        if counts[t] == nil { order.append(t) }
        counts[t, default: 0] += 1
    }
    return order.max { (counts[$0] ?? 0) < (counts[$1] ?? 0) }
}

// MARK: - Companion catalogue album mix

enum DJAlbumMixError: Error, Equatable {
    case albumNotFound(album: String, artist: String?, truncatedAt: Int? = nil)
    case ambiguousAlbum(album: String)
    case albumReadFailed(album: String, detail: String)
    case noSongs(album: String)
    case conflictingTitles(label: String)
    case cancelled

    var message: String {
        switch self {
        case .albumNotFound(let album, let artist, let truncatedAt):
            let cleanAlbum = DJBoxModel.clean(album)
            if let truncatedAt, let artist, !artist.isEmpty {
                let cleanArtist = DJBoxModel.clean(artist)
                return "No album matching '\(cleanAlbum)' found in \(cleanArtist)'s first \(truncatedAt) albums."
            }
            return djNoAlbumFound(album: album, artist: artist)
        case .ambiguousAlbum(let album):
            return djAmbiguousAlbum(album: album)
        case .albumReadFailed(let album, let detail):
            return "Couldn't read '\(DJBoxModel.clean(album))', so the mix isn't ready and nothing played: \(detail)"
        case .noSongs(let album):
            return "No playable songs found on '\(DJBoxModel.clean(album))'."
        case .conflictingTitles(let label):
            return "Couldn't build a mix covering all of \(DJBoxModel.clean(label)) without repeated titles, so nothing played."
        case .cancelled:
            return djChangedLine
        }
    }
}

/// Resolve 1–5 requested albums over `DJCatalogue`:
/// - When `artist` was resolved (with its catalogue ID), matches ONLY inside
///   that artist's own `artistAlbums(artistID:)` page so two identically named
///   artists can never cross-contaminate.
/// - When `artist == nil`, resolves each album via `browseCatalogue` and fails
///   closed as `.ambiguousAlbum` if multiple distinct artists have an exact
///   normalized title match.
/// - Requires normalized title equality (literal first, then edition-stripped) —
///   never substitutes another album via substring containment.
/// - Guarantees EVERY requested album contributes a distinct track ID and exact
///   title under SpanDAC's exact-title uniqueness rule.
func djBuildCatalogueAlbumMix(artist: CatalogueHit?, albums: [String],
                              catalogue: DJCatalogue, shuffler: DJShuffling,
                              isCurrent: () -> Bool) throws -> DJArtistMix {
    guard !albums.isEmpty else {
        throw DJAlbumMixError.albumNotFound(album: "", artist: artist?.title)
    }
    guard isCurrent() else { throw DJAlbumMixError.cancelled }

    var artistAlbumList: [CatalogueHit] = []
    var artistAlbumsTruncatedAt: Int? = nil
    if let artist {
        do {
            let page = try catalogue.artistAlbums(artistID: artist.id, limit: DiscoverScene.artistAlbumsLimit)
            artistAlbumList = page.albums
            if page.more { artistAlbumsTruncatedAt = page.albums.count }
        } catch {
            throw DJAlbumMixError.albumReadFailed(album: artist.title, detail: djErrorText(error))
        }
        guard isCurrent() else { throw DJAlbumMixError.cancelled }
    }

    // For no-artist Companion requests, fetch each requested album's search hits once.
    var searchHitsByIndex: [Int: [CatalogueHit]] = [:]
    if artist == nil {
        for (idx, requested) in albums.enumerated() {
            guard isCurrent() else { throw DJAlbumMixError.cancelled }
            let search: CatalogueSearchResults
            do {
                search = try catalogue.browseCatalogue(term: requested, limit: DJHost.searchLimit)
            } catch {
                throw DJAlbumMixError.albumReadFailed(album: requested, detail: djErrorText(error))
            }
            guard isCurrent() else { throw DJAlbumMixError.cancelled }
            searchHitsByIndex[idx] = search.albums
        }
    }

    // Order-independent two-phase allocation (mirrors local library):
    // Phase 1: literal matches (explicitly qualified first, then unqualified).
    // Phase 2: edition-stripped fallback for remaining unqualified requests.
    var resolvedSlots = Array<CatalogueHit?>(repeating: nil, count: albums.count)
    var seenAlbumIDs = Set<String>()
    let qualifiedIndices = albums.indices.filter { djAlbumHasEditionQualifier(albums[$0]) }
    let unqualifiedIndices = albums.indices.filter { !djAlbumHasEditionQualifier(albums[$0]) }

    func resolveCatalogueSlots(_ indices: [Int], fallbackEdition: Bool) throws {
        for idx in indices where resolvedSlots[idx] == nil {
            guard isCurrent() else { throw DJAlbumMixError.cancelled }
            let requested = albums[idx]
            let pool = artist != nil ? artistAlbumList : (searchHitsByIndex[idx] ?? [])
            let candidates = matchingAlbumHits(requested: requested, in: pool,
                                               excluding: seenAlbumIDs, fallbackEdition: fallbackEdition)
            guard !candidates.isEmpty else { continue }
            if artist == nil {
                let owners = Set(candidates.compactMap { $0.subtitle.map(djNormalizedArtistName) }.filter { !$0.isEmpty })
                if owners.count > 1 {
                    throw DJAlbumMixError.ambiguousAlbum(album: requested)
                }
            }
            let chosen = candidates[0]
            seenAlbumIDs.insert(chosen.id)
            resolvedSlots[idx] = chosen
        }
    }

    try resolveCatalogueSlots(qualifiedIndices, fallbackEdition: false)
    try resolveCatalogueSlots(unqualifiedIndices, fallbackEdition: false)
    try resolveCatalogueSlots(unqualifiedIndices, fallbackEdition: true)

    var resolvedAlbums: [CatalogueHit] = []
    for idx in albums.indices {
        guard let hit = resolvedSlots[idx] else {
            throw DJAlbumMixError.albumNotFound(album: albums[idx], artist: artist?.title,
                                                truncatedAt: artist != nil ? artistAlbumsTruncatedAt : nil)
        }
        resolvedAlbums.append(hit)
    }

    typealias CandidateSong = (id: String, album: String, albumTitle: String, artist: String, title: String)
    var buckets: [[CandidateSong]] = []
    var seenUnavailableIDs = Set<String>()
    var unavailable = 0

    for album in resolvedAlbums {
        guard isCurrent() else { throw DJAlbumMixError.cancelled }
        let tracks: [DiscoverItem]
        do {
            tracks = try catalogue.containerTracks(for: DiscoverItem(
                id: album.id, name: album.title, subtitle: album.subtitle, url: nil, artworkURL: nil,
                detail: .album(trackCount: nil, year: nil, genre: nil)))
        } catch {
            throw DJAlbumMixError.albumReadFailed(album: album.title, detail: djErrorText(error))
        }
        var seenInAlbum = Set<String>()
        var albumSongs: [CandidateSong] = []
        for track in tracks where seenInAlbum.insert(track.id).inserted {
            guard let playable = djClassifyCatalogueTrack(track) else { continue }
            if !playable {
                if seenUnavailableIDs.insert(track.id).inserted { unavailable += 1 }
                continue
            }
            let credit = track.subtitle ?? album.subtitle ?? artist?.title ?? ""
            albumSongs.append((track.id, album.id, album.title, credit, track.name))
        }
        guard isCurrent() else { throw DJAlbumMixError.cancelled }
        guard !albumSongs.isEmpty else { throw DJAlbumMixError.noSongs(album: album.title) }
        buckets.append(shuffler.shuffled(albumSongs))
    }

    let label = djAlbumMixTitle(artist: artist?.title, albums: resolvedAlbums.map(\.title))

    // Guarantee EVERY requested album contributes its OWN distinct track ID and
    // exact title under SpanDAC's exact-title uniqueness rule (so `albumCount`
    // is strictly equal to `resolvedAlbums.count`, never satisfied by a shared
    // track ID credited to only one album). Pruning keys on `(title, overlapMask)`
    // so a shared-ID track never falsely prunes a distinct-ID track with the same title.
    var albumMaskByTrackID: [String: UInt8] = [:]
    for (i, bucket) in buckets.enumerated() {
        let bit: UInt8 = 1 << UInt8(i)
        for song in bucket {
            albumMaskByTrackID[song.id, default: 0] |= bit
        }
    }

    struct CoveragePruneKey: Hashable {
        let title: String
        let mask: UInt8
    }

    var reserved: [CandidateSong] = []
    var reservedTrackIDs = Set<String>()
    var reservedTitles = Set<String>()
    let searchOrder = (0..<buckets.count).sorted { buckets[$0].count < buckets[$1].count }

    func coverAlbums(_ depth: Int) -> Bool {
        if depth == searchOrder.count { return true }
        let idx = searchOrder[depth]
        var tried = Set<CoveragePruneKey>()
        for candidate in buckets[idx] {
            let mask = albumMaskByTrackID[candidate.id] ?? 0
            guard !reservedTrackIDs.contains(candidate.id),
                  !reservedTitles.contains(candidate.title),
                  tried.insert(CoveragePruneKey(title: candidate.title, mask: mask)).inserted else { continue }
            reserved.append(candidate)
            reservedTrackIDs.insert(candidate.id)
            reservedTitles.insert(candidate.title)
            if coverAlbums(depth + 1) { return true }
            reserved.removeLast()
            reservedTrackIDs.remove(candidate.id)
            reservedTitles.remove(candidate.title)
        }
        return false
    }

    guard coverAlbums(0) else {
        throw DJAlbumMixError.conflictingTitles(label: label)
    }

    // Balanced round-robin fill up to `DJArtistMix.songLimit`, enforcing exact-title uniqueness.
    var chosen = reserved
    var usedIDs = reservedTrackIDs
    var seenTitles = reservedTitles
    var cursors = Array(repeating: 0, count: buckets.count)
    var repeatedTitles = 0

    var madeProgress = true
    while chosen.count < DJArtistMix.songLimit && madeProgress {
        madeProgress = false
        for i in 0..<buckets.count where chosen.count < DJArtistMix.songLimit {
            while cursors[i] < buckets[i].count {
                let candidate = buckets[i][cursors[i]]
                cursors[i] += 1
                guard usedIDs.insert(candidate.id).inserted else { continue }
                guard seenTitles.insert(candidate.title).inserted else {
                    repeatedTitles += 1
                    continue
                }
                chosen.append(candidate)
                madeProgress = true
                break
            }
        }
    }

    let finalOrder = shuffler.shuffled(chosen)
    return DJArtistMix(
        artistName: label,
        artistID: artist?.id ?? resolvedAlbums[0].id,
        artistIDs: artist.map { [$0.id] } ?? [],
        ids: finalOrder.map(\.id),
        albumCount: Set(finalOrder.map(\.album)).count,
        moreAlbums: false,
        unavailable: unavailable,
        repeatedTitles: repeatedTitles,
        rows: finalOrder.map { MusicRow(id: $0.id,
                                        title: DJBoxModel.clean($0.title),
                                        artist: DJBoxModel.clean($0.artist),
                                        album: DJBoxModel.clean($0.albumTitle),
                                        kind: .song) }
    )
}

private func matchingAlbumHits(requested: String, in hits: [CatalogueHit],
                               excluding usedIDs: Set<String>,
                               fallbackEdition: Bool) -> [CatalogueHit] {
    let eligible = hits.filter { $0.kind == .album && !usedIDs.contains($0.id) }
    if fallbackEdition {
        let reqEdition = djNormalizeAlbumTitle(requested)
        return eligible.filter { djNormalizeAlbumTitle($0.title) == reqEdition }
    }
    let reqLiteral = djNormalizeAlbumTitleLiteral(requested)
    return eligible.filter { djNormalizeAlbumTitleLiteral($0.title) == reqLiteral }
}
