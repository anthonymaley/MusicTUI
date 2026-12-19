// tools/music/Sources/DJ/DJArtistMix.swift
//
// The DJ's artist mix, as pure planning over a catalogue seam. Nothing here
// plays, adds or writes: it reads (artist search results are handed in; an
// artist's first 25 albums and each album's tracks are read through
// `DJCatalogue`) and returns the exact catalogue ids a later Enter queues.
//
// Rulings carried here (sketchbook, Score r3):
// - Exactly ONE artist whose normalized name equals the model's (case
//   insensitive, a leading "The"/"A" ignored) is taken; two of one name, or no
//   exact match, go to a picker of up to 5, and the picker keeps the chosen
//   CATALOGUE id (the name is never resolved a second time).
// - An artist's albums are the first 25 (as search); any failed album read
//   fails the WHOLE mix; songs are de-duplicated by id; a song SpanDAC gave no
//   length is unavailable, dropped and counted; one song per exact title is kept (the first); the mix is a uniformly random
//   50 (or all, when fewer) in shuffled order.
import Foundation

/// Shuffles a list. A seam so tests can fix the order; the real one is random.
protocol DJShuffling {
    func shuffled<T>(_ items: [T]) -> [T]
}

struct DJSystemShuffle: DJShuffling {
    func shuffled<T>(_ items: [T]) -> [T] { items.shuffled() }
}

/// The two reads a mix makes: an artist's albums (`slice.artistAlbums`) and an
/// album's tracks (`slice.containerTracks`). `BridgeMusicProvider` is the real one.
protocol DJCatalogue: CatalogueBrowsing {
    func containerTracks(for item: DiscoverItem) throws -> [DiscoverItem]
}

extension BridgeMusicProvider: DJCatalogue {}

// MARK: - Choosing the artist

enum DJArtistResolution: Equatable {
    /// Exactly one artist's normalized name equals the model's.
    case chosen(CatalogueHit)
    /// Up to 5 artists to pick from.
    case pick([CatalogueHit])
    case none
}

/// Lowercased, trimmed, with a leading "the " or "a " removed. A bare article
/// is a name, not an article.
func djNormalizedArtistName(_ name: String) -> String {
    let lowered = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    for article in ["the ", "a "] where lowered.hasPrefix(article) {
        let rest = lowered.dropFirst(article.count).trimmingCharacters(in: .whitespaces)
        if !rest.isEmpty { return rest }
    }
    return lowered
}

let djArtistPickerLimit = 5

func djResolveArtist(named name: String, in artists: [CatalogueHit]) -> DJArtistResolution {
    guard !artists.isEmpty else { return .none }
    let wanted = djNormalizedArtistName(name)
    let exact = artists.filter { djNormalizedArtistName($0.title) == wanted }
    if exact.count == 1 { return .chosen(exact[0]) }
    return .pick(Array((exact.isEmpty ? artists : exact).prefix(djArtistPickerLimit)))
}

// MARK: - Building the mix

/// A mix, frozen: the catalogue ids in play order and what they came from.
struct DJArtistMix: Equatable {
    static let songLimit = 50
    /// Per-artist album cap for `multiArtistMix` so 2–5 artists stay fast and responsive.
    static let multiArtistAlbumLimit = 10

    let artistName: String
    let artistID: String
    /// Every resolved artist's catalogue ID (length 1 for single-artist, 2–5 for multi-artist).
    var artistIDs: [String] = []
    let ids: [String]
    /// The albums the chosen songs come from.
    let albumCount: Int
    /// The artist (or at least one artist in a multi-artist mix) has more albums than read.
    let moreAlbums: Bool
    /// Songs SpanDAC gave no length, dropped.
    let unavailable: Int
    /// Songs dropped because an earlier one had the exact same title (SpanDAC
    /// refuses a queue holding two).
    var repeatedTitles: Int = 0
    /// The songs behind `ids`, in the same order: what Now's Up Next and album
    /// line are drawn from once the play is kept with its queue token.
    var rows: [MusicRow] = []
    /// Album page limit used per artist when building the mix.
    var albumLimitPerArtist: Int = DiscoverScene.artistAlbumsLimit
    /// True when built from 2+ distinct artists.
    var isMultiArtist: Bool = false

    /// "Radiohead · 50 songs from 9 albums (3 unavailable skipped)", with
    /// "first 25 albums" (or "first 10 albums per artist") when truncated.
    var line: String {
        var notes: [String] = []
        if moreAlbums {
            notes.append(isMultiArtist
                ? "first \(albumLimitPerArtist) albums per artist"
                : "first \(albumLimitPerArtist) albums")
        }
        if unavailable > 0 { notes.append("\(unavailable) unavailable skipped") }
        if repeatedTitles > 0 { notes.append(djRepeatedTitlesNote(repeatedTitles)) }
        let tail = notes.isEmpty ? "" : " (\(notes.joined(separator: "; ")))"
        return "\(artistName) \u{00B7} \(djCount(ids.count, "song")) from \(djCount(albumCount, "album"))\(tail)"
    }
}

/// Join 1+ artist display names cleanly: `"A"`, `"A & B"`, `"A, B & C"`.
func djJoinArtistNames(_ names: [String]) -> String {
    switch names.count {
    case 0: return ""
    case 1: return names[0]
    case 2: return "\(names[0]) & \(names[1])"
    default:
        return names.dropLast().joined(separator: ", ") + " & " + (names.last ?? "")
    }
}

func djRepeatedTitlesNote(_ n: Int) -> String { "\(djCount(n, "repeated title")) skipped" }

/// SpanDAC's queue preflight refuses two songs with the exact same title (case
/// sensitive, no normalization). Keeps the first of each title, in order.
func djFirstPerTitle<T>(_ items: [T], title: (T) -> String) -> (kept: [T], dropped: Int) {
    var seen = Set<String>()
    let kept = items.filter { seen.insert(title($0)).inserted }
    return (kept, items.count - kept.count)
}

func djCount(_ n: Int, _ noun: String) -> String { "\(n) \(noun)\(n == 1 ? "" : "s")" }

enum DJArtistMixError: Error, Equatable {
    case albumListFailed(detail: String)
    case albumReadFailed(album: String, detail: String)
    case noSongs(artist: String)
    /// Multi-artist mix where exact-title deduplication cannot cover every requested artist.
    case conflictingTitles(artists: String)
    /// The fence turned (the request, the data source or the output moved on).
    case cancelled

    var message: String {
        switch self {
        case .albumListFailed(let detail):
            return "Couldn't read this artist's albums, so nothing is ready: \(detail)"
        case .albumReadFailed(let album, let detail):
            return "Couldn't read '\(album)', so the mix isn't ready and nothing played: \(detail)"
        case .noSongs(let artist):
            return "No playable songs found for \(artist)."
        case .conflictingTitles(let artists):
            return "Couldn't build a mix covering all of \(artists) without repeated titles, so nothing played."
        case .cancelled:
            return djChangedLine
        }
    }
}

/// Classify a container track row for DJ catalogue mix inclusion:
/// - `nil`: non-song item (album/playlist/station) — ignore completely.
/// - `false`: song with null or malformed duration — skip and count in `unavailable`.
/// - `true`: playable song (positive duration, or `.absent` from an older Companion).
func djClassifyCatalogueTrack(_ track: DiscoverItem) -> Bool? {
    guard case .song = track.detail else { return nil }
    switch track.length {
    case .milliseconds(let ms): return ms > 0
    case .absent: return true
    case .null, .malformed: return false
    }
}

/// The words for whatever a read threw.
func djErrorText(_ error: Error) -> String {
    switch error {
    case let e as SourceAppError: return e.message
    case let e as ActionError: return e.message
    case let e as MusicProviderError: return e.errorDescription ?? "\(e)"
    case let e as LocalizedError: return e.errorDescription ?? e.localizedDescription
    default: return error.localizedDescription
    }
}

/// Reads the artist's first 25 albums and every album's tracks and returns the
/// mix. `isCurrent` is asked before every read; false stops reading at once.
/// Sequential reads, stopping at the first failure.
func djBuildArtistMix(artist: CatalogueHit, catalogue: DJCatalogue, shuffler: DJShuffling,
                      isCurrent: () -> Bool) throws -> DJArtistMix {
    guard isCurrent() else { throw DJArtistMixError.cancelled }
    let page: ArtistAlbums
    do {
        page = try catalogue.artistAlbums(artistID: artist.id, limit: DiscoverScene.artistAlbumsLimit)
    } catch {
        throw DJArtistMixError.albumListFailed(detail: djErrorText(error))
    }

    var seen = Set<String>()
    var songs: [(id: String, album: String, albumTitle: String, artist: String, title: String)] = []
    var unavailable = 0
    for album in page.albums.prefix(DiscoverScene.artistAlbumsLimit) {
        guard isCurrent() else { throw DJArtistMixError.cancelled }
        let tracks: [DiscoverItem]
        do {
            tracks = try catalogue.containerTracks(for: DiscoverItem(
                id: album.id, name: album.title, subtitle: album.subtitle, url: nil, artworkURL: nil,
                detail: .album(trackCount: nil, year: nil, genre: nil)))
        } catch {
            throw DJArtistMixError.albumReadFailed(album: album.title, detail: djErrorText(error))
        }
        for track in tracks where seen.insert(track.id).inserted {
            guard let playable = djClassifyCatalogueTrack(track) else { continue }
            if !playable { unavailable += 1; continue }
            songs.append((track.id, album.id, album.title, track.subtitle ?? artist.title, track.name))
        }
    }
    guard isCurrent() else { throw DJArtistMixError.cancelled }
    guard !songs.isEmpty else { throw DJArtistMixError.noSongs(artist: artist.title) }

    // One song per exact title, the first in album order, before the sample.
    let (distinct, repeated) = djFirstPerTitle(songs, title: \.title)

    // A full shuffle, then the first 50: uniform over every subset of 50.
    let chosen = Array(shuffler.shuffled(distinct).prefix(DJArtistMix.songLimit))
    return DJArtistMix(artistName: artist.title, artistID: artist.id, artistIDs: [artist.id],
                       ids: chosen.map(\.id),
                       albumCount: Set(chosen.map(\.album)).count,
                       moreAlbums: page.more || page.albums.count > DiscoverScene.artistAlbumsLimit,
                       unavailable: unavailable, repeatedTitles: repeated,
                       rows: chosen.map { MusicRow(id: $0.id, title: $0.title, artist: $0.artist,
                                                   album: $0.albumTitle, kind: .song) })
}

/// Reads each resolved artist's first `multiArtistAlbumLimit` albums and builds
/// a balanced round-robin mix of up to 50 songs covering EVERY requested artist.
/// Fails closed if any artist read fails, yields zero playable songs, or cannot
/// be represented under SpanDAC's exact-title uniqueness rule.
func djBuildMultiArtistMix(artists: [CatalogueHit], catalogue: DJCatalogue, shuffler: DJShuffling,
                           isCurrent: () -> Bool) throws -> DJArtistMix {
    var uniqueArtists: [CatalogueHit] = []
    var seenArtistIDs = Set<String>()
    for a in artists where seenArtistIDs.insert(a.id).inserted {
        uniqueArtists.append(a)
    }
    if uniqueArtists.count == 1 {
        return try djBuildArtistMix(artist: uniqueArtists[0], catalogue: catalogue,
                                    shuffler: shuffler, isCurrent: isCurrent)
    }
    guard !uniqueArtists.isEmpty else {
        throw DJArtistMixError.noSongs(artist: "")
    }

    typealias CandidateSong = (id: String, album: String, albumTitle: String, artist: String, title: String)
    var buckets: [[CandidateSong]] = []
    var anyMoreAlbums = false
    var seenUnavailableIDs = Set<String>()
    var unavailable = 0

    for artist in uniqueArtists {
        guard isCurrent() else { throw DJArtistMixError.cancelled }
        let page: ArtistAlbums
        do {
            page = try catalogue.artistAlbums(artistID: artist.id, limit: DJArtistMix.multiArtistAlbumLimit)
        } catch {
            throw DJArtistMixError.albumListFailed(detail: djErrorText(error))
        }
        if page.more || page.albums.count > DJArtistMix.multiArtistAlbumLimit { anyMoreAlbums = true }

        var seenInArtist = Set<String>()
        var artistSongs: [CandidateSong] = []
        for album in page.albums.prefix(DJArtistMix.multiArtistAlbumLimit) {
            guard isCurrent() else { throw DJArtistMixError.cancelled }
            let tracks: [DiscoverItem]
            do {
                tracks = try catalogue.containerTracks(for: DiscoverItem(
                    id: album.id, name: album.title, subtitle: album.subtitle, url: nil, artworkURL: nil,
                    detail: .album(trackCount: nil, year: nil, genre: nil)))
            } catch {
                throw DJArtistMixError.albumReadFailed(album: album.title, detail: djErrorText(error))
            }
            for track in tracks where seenInArtist.insert(track.id).inserted {
                guard let playable = djClassifyCatalogueTrack(track) else { continue }
                if !playable {
                    if seenUnavailableIDs.insert(track.id).inserted { unavailable += 1 }
                    continue
                }
                artistSongs.append((track.id, album.id, album.title, track.subtitle ?? artist.title, track.name))
            }
        }
        guard isCurrent() else { throw DJArtistMixError.cancelled }
        guard !artistSongs.isEmpty else { throw DJArtistMixError.noSongs(artist: artist.title) }
        buckets.append(shuffler.shuffled(artistSongs))
    }

    let joinedName = djJoinArtistNames(uniqueArtists.map(\.title))

    // Step 1: Guarantee EVERY requested artist has at least one song in the queue
    // under SpanDAC's exact-title uniqueness rule. Genuine collaborations (same
    // track `id` present in multiple artists' buckets) share one slot and satisfy
    // all participating artists; distinct track IDs must hold distinct exact titles.
    // Because artist count <= 5, a UInt8 coverage bitmask tracks exactly which
    // artists each track ID covers, and pruning keys on `(title, coverageMask)` so
    // a solo track never prunes a same-titled collaboration track.
    var artistMaskByTrackID: [String: UInt8] = [:]
    for (i, bucket) in buckets.enumerated() {
        let bit: UInt8 = 1 << UInt8(i)
        for song in bucket {
            artistMaskByTrackID[song.id, default: 0] |= bit
        }
    }

    struct CoveragePruneKey: Hashable {
        let title: String
        let mask: UInt8
    }

    var reserved: [CandidateSong] = []
    var reservedTrackIDs = Set<String>()
    var reservedTitles = Set<String>()
    // Order artists by fewest candidates first for fast deterministic search.
    let searchOrder = (0..<buckets.count).sorted { buckets[$0].count < buckets[$1].count }

    func coverArtists(_ depth: Int) -> Bool {
        if depth == searchOrder.count { return true }
        let idx = searchOrder[depth]
        // First check if an already-reserved collaboration track (same track id) covers this artist.
        if buckets[idx].contains(where: { reservedTrackIDs.contains($0.id) }) {
            return coverArtists(depth + 1)
        }
        // Otherwise pick a track whose exact title does not collide with any reserved track.
        // Only prune candidates with BOTH identical title AND identical artist-coverage mask.
        var tried = Set<CoveragePruneKey>()
        for candidate in buckets[idx] {
            let mask = artistMaskByTrackID[candidate.id] ?? 0
            guard !reservedTrackIDs.contains(candidate.id),
                  !reservedTitles.contains(candidate.title),
                  tried.insert(CoveragePruneKey(title: candidate.title, mask: mask)).inserted else { continue }
            reserved.append(candidate)
            reservedTrackIDs.insert(candidate.id)
            reservedTitles.insert(candidate.title)
            if coverArtists(depth + 1) { return true }
            reserved.removeLast()
            reservedTrackIDs.remove(candidate.id)
            reservedTitles.remove(candidate.title)
        }
        return false
    }

    guard coverArtists(0) else {
        throw DJArtistMixError.conflictingTitles(artists: joinedName)
    }

    // Step 2: Fill remaining slots up to `songLimit` (50) via balanced round-robin
    // across all artists, tracking global track IDs and exact titles.
    var seenTrackIDs = reservedTrackIDs
    var seenTitles = reservedTitles
    var repeatedTitles = 0
    var cursors = Array(repeating: 0, count: buckets.count)
    var chosen = reserved

    while chosen.count < DJArtistMix.songLimit {
        var advanced = false
        for i in 0..<buckets.count where chosen.count < DJArtistMix.songLimit {
            while cursors[i] < buckets[i].count {
                let candidate = buckets[i][cursors[i]]
                cursors[i] += 1
                guard seenTrackIDs.insert(candidate.id).inserted else { continue }
                guard seenTitles.insert(candidate.title).inserted else {
                    repeatedTitles += 1
                    continue
                }
                chosen.append(candidate)
                advanced = true
                break
            }
        }
        if !advanced { break }
    }

    let finalChosen = shuffler.shuffled(chosen)
    return DJArtistMix(
        artistName: joinedName,
        artistID: uniqueArtists[0].id,
        artistIDs: uniqueArtists.map(\.id),
        ids: finalChosen.map(\.id),
        albumCount: Set(finalChosen.map(\.album)).count,
        moreAlbums: anyMoreAlbums,
        unavailable: unavailable,
        repeatedTitles: repeatedTitles,
        rows: finalChosen.map { MusicRow(id: $0.id, title: $0.title, artist: $0.artist,
                                         album: $0.albumTitle, kind: .song) },
        albumLimitPerArtist: DJArtistMix.multiArtistAlbumLimit,
        isMultiArtist: true
    )
}
