// The Discover tab's read layer: Apple's own For You rails plus recently played.
// Both endpoints need a Music User Token (403 without), unlike RadioCatalog's
// catalog reads which run on the developer token alone.
//
// Probed live 2026-08-25, full write-up in docs/platform-notes.md. What the
// probes settled, so nobody re-derives it:
//
//  - /v1/me/recommendations returned 17 rails on first probe; a same-day
//    re-probe with the same limit and account returned 10. Rail count is NOT
//    a stable fact — it varies call to call, which is part of why Discover
//    resolves down to a fixed five-slot selection (see selectDiscoverRails)
//    rather than assuming a fixed shape from the feed. Ids were stable across
//    calls, and the response carried `cache-control: private, max-age=600`.
//    Ten minutes is Apple's own hint to its clients, so refresh-on-load with a
//    10 minute cache tracks the real rotation rather than guessing at one.
//    Caching is the caller's job.
//  - "Top Picks for You", the first rail in Music.app's Discover, is NOT in that
//    list. It is composed client side. Its ingredients are here (its station
//    cards live in "Stations for You", its new release in "New Releases for
//    You"), but the rail itself cannot be fetched. Do not go looking again.
//  - The feed carries its own "Recently Played" rail under kind
//    `recently-played`. /v1/me/recent/played returns the same thing with more
//    items and a `?types=` filter, so both are exposed here.
//  - Dead ends already paid for: /v1/me/home 404, catalog/new-releases 400,
//    music-summaries 404 (there is no Replay API), platform=web rejected.
//  - Probed 200 the same day and surfaced since as self-named sections
//    (`DiscoverSection`): /v1/me/library/recently-added,
//    /v1/me/recent/radio-stations, /v1/catalog/{sf}/charts. Their response
//    shapes here follow Apple's documentation, not a recorded probe body.
import Foundation

enum DiscoverFeedError: Error {
    case noToken
    case fetchFailed
    case badResponse
}

/// What a Discover row points at. Rails are deliberately mixed: one rail can hold
/// stations, albums and playlists side by side, and each plays differently.
enum DiscoverItemKind: Equatable {
    case station, album, playlist, song
}

/// Kind-specific metadata, all of it present inline in the recommendations
/// payload (probed live 2026-08-25) so the detail panel costs no extra request.
/// Modelled as an enum rather than a widening set of optionals so an album
/// cannot carry isLive and a station cannot carry a track count.
enum DiscoverItemDetail: Equatable {
    case station(isLive: Bool)
    case album(trackCount: Int?, year: Int?, genre: String?)
    case playlist(description: String?)
    case song

    var kind: DiscoverItemKind {
        switch self {
        case .station:  return .station
        case .album:    return .album
        case .playlist: return .playlist
        case .song:     return .song
        }
    }

    /// nil for a type Apple added that we do not model yet: skip the row rather
    /// than throwing, matching the old DiscoverItemKind(apiType:) behaviour.
    init?(apiType: String, attributes a: [String: Any]) {
        switch apiType {
        case "stations":
            self = .station(isLive: a["isLive"] as? Bool ?? false)
        case "albums":
            self = .album(trackCount: a["trackCount"] as? Int,
                          year: discoverReleaseYear(a["releaseDate"] as? String),
                          genre: (a["genreNames"] as? [String])?.first)
        case "playlists":
            self = .playlist(
                description: (a["description"] as? [String: Any])?["standard"] as? String)
        case "songs":
            self = .song
        default:
            return nil   // Apple can add a type at any time; skip, don't throw
        }
    }
}

/// Apple's releaseDate is "YYYY-MM-DD". Anything else yields nil rather than a
/// zero, which would render as year 0 in the panel.
private func discoverReleaseYear(_ raw: String?) -> Int? {
    guard let raw, raw.count >= 4 else { return nil }
    return Int(raw.prefix(4))
}

struct DiscoverItem: Equatable {
    let id: String
    let name: String
    /// artistName for albums and songs, curatorName for playlists, nil for
    /// stations (which carry neither).
    let subtitle: String?
    /// The https:// share URL. For a station this is the play handle: rewrite
    /// the scheme to music:// and `open` it (see StationPlayback). For an album
    /// or playlist it is NOT a play handle — the scheme rewrite does nothing on
    /// those, measured 2026-08-25.
    let url: String?
    let artworkURL: String?
    let detail: DiscoverItemDetail
    /// The row's length as SpanDAC's `slice.containerTracks` gave it (W2).
    /// `.absent` for every row that did not come from that op.
    var length: RowLength = .absent
    /// A song's own album (Apple's `albumName`, SpanDAC's optional `album`),
    /// so Now draws the album line for a playlist or rail song. nil for every
    /// other kind, and for a song from a SpanDAC that does not send it.
    var album: String? = nil

    var kind: DiscoverItemKind { detail.kind }
}

struct DiscoverRail: Equatable {
    let id: String
    let title: String
    let items: [DiscoverItem]
    /// True for the feed's own recently-played rail. Keyed off the API's `kind`
    /// rather than the display title, which is localized.
    let isRecentlyPlayed: Bool
    /// The API's own content-type flag, e.g. ["albums"]. This is what rail
    /// selection runs on: titles are localized and rotate, flags do not.
    let resourceTypes: [String]
    /// Which self-named section this rail is, or nil for one of Apple's For
    /// You rails. A section never competes for the five curated slots; it is
    /// shown after them, in the order `discoverRootRows` gives.
    var section: DiscoverSection? = nil
}

/// Discover's self-named sections, shown beside the For You rails (the TODO's
/// "Discover second pass", endpoints probed 200 on 2026-08-25).
///
/// **Each data source serves its own.** With the web service, `DiscoverFeed`
/// reads them. With SpanDAC selected as the data source every read is
/// SpanDAC's (Anthony, 2026-09-29: no fallback on either axis), so they come
/// from SpanDAC's own reads (`bridgeDiscoverSectionRails`), one per section
/// SpanDAC advertises; a section SpanDAC does not advertise is absent.
///
/// `allCases` order is the order they are read and stored in, not the display
/// order: `discoverRootRows` shows the charts first, right after Apple's rails,
/// then his own library and listening (Anthony, 2026-10-17).
enum DiscoverSection: CaseIterable, Equatable {
    case recentlyAdded, recentStations, topSongs, topAlbums, topPlaylists

    var title: String {
        switch self {
        case .recentlyAdded:  return "Recently Added"
        case .recentStations: return "Recent Stations"
        case .topSongs:       return "Top Songs"
        case .topAlbums:      return "Top Albums"
        case .topPlaylists:   return "Top Playlists"
        }
    }

    /// Distinct from every For You rail id (Apple's ids carry no colon), so
    /// the scene's scroll and hero state never collide with one.
    var railID: String {
        switch self {
        case .recentlyAdded:  return "section:recently-added"
        case .recentStations: return "section:recent-stations"
        case .topSongs:       return "section:top-songs"
        case .topAlbums:      return "section:top-albums"
        case .topPlaylists:   return "section:top-playlists"
        }
    }

    /// The storefront's charts: the three sections a genre choice re-reads.
    var isChart: Bool {
        switch self {
        case .topSongs, .topAlbums, .topPlaylists: return true
        case .recentlyAdded, .recentStations:      return false
        }
    }

    var resourceTypes: [String] {
        switch self {
        case .recentlyAdded:  return ["albums", "playlists"]
        case .recentStations: return ["stations"]
        case .topSongs:       return ["songs"]
        case .topAlbums:      return ["albums"]
        case .topPlaylists:   return ["playlists"]
        }
    }
}

/// One of the storefront's genres, for the Top charts' genre row
/// (`/v1/catalog/{sf}/genres`, probed 200 with 22 genres on 2026-10-17).
/// nil wherever a genre is optional means "All genres": the storefront's own
/// charts, as Discover shows them by default.
struct DiscoverGenre: Equatable {
    let id: String
    let name: String
}

/// The chart sections for one genre, titled with it ("Top Songs · Jazz") so
/// the headings say what changed. Ids stay distinct from the all-genre
/// sections', so a scroll or hero state keyed on one never lands on the other.
/// Empty charts are dropped, as `loadDiscoverSections` drops them: Apple
/// serves no playlist chart for a genre (probed 2026-10-17), so Top Playlists
/// is simply absent under one.
func discoverGenreChartRails(songs: [DiscoverItem], albums: [DiscoverItem], playlists: [DiscoverItem],
                             genre: DiscoverGenre) -> [DiscoverRail] {
    let charts: [(DiscoverSection, [DiscoverItem])] = [(.topSongs, songs), (.topAlbums, albums), (.topPlaylists, playlists)]
    return charts.compactMap { section, items in
        guard !items.isEmpty else { return nil }
        return DiscoverRail(id: "\(section.railID):genre-\(genre.id)",
                            title: "\(section.title) \u{00B7} \(genre.name)",
                            items: items, isRecentlyPlayed: false,
                            resourceTypes: section.resourceTypes, section: section)
    }
}

// MARK: - Display model (pure, so the scene's layout is testable without a network)

/// A flattened Discover row. Rails become headers; items and View all are selectable.
enum DiscoverDisplayRow: Equatable {
    case header(String)
    case item(DiscoverItem)
    case viewAll(DiscoverRail)
    /// The row above the Top charts naming the genre they show; Enter opens
    /// the genre list. nil: All genres.
    case genre(DiscoverGenre?)
    /// One entry in the genre list. nil: All genres.
    case genreChoice(DiscoverGenre?)
}

/// What the cursor is on. `.viewAll` is not a DiscoverItem, so a DiscoverItem?
/// selection would return nil there and Enter would silently do nothing.
/// Modelling both cases means every selectable row has an action and a footer
/// hint by construction, and a future row type is a compile error in both
/// switches rather than a no-op.
enum DiscoverSelection: Equatable {
    case item(DiscoverItem)
    case viewAll(DiscoverRail)
    case genre(DiscoverGenre?)
    case genreChoice(DiscoverGenre?)
}

/// Music.app's Discover leads with Top Picks and then Recently Played. Top Picks is
/// not fetchable at all, so the closest honest thing is to lead with the row the
/// user actually recognizes rather than leaving it wherever the feed put it.
/// Stable otherwise: relative order is preserved on both sides of the split.
func orderedDiscoverRails(_ rails: [DiscoverRail]) -> [DiscoverRail] {
    rails.filter(\.isRecentlyPlayed) + rails.filter { !$0.isRecentlyPlayed }
}

func discoverDisplayRows(rails: [DiscoverRail], perRail: Int) -> [DiscoverDisplayRow] {
    let cap = max(1, perRail)
    return rails.flatMap { rail -> [DiscoverDisplayRow] in
        let items = rail.items.prefix(cap)
        // An empty rail is a bare heading with nothing under it, which reads as
        // a bug rather than as an empty state.
        guard !items.isEmpty else { return [] }
        var rows: [DiscoverDisplayRow] = [.header(rail.title)] + items.map { DiscoverDisplayRow.item($0) }
        // Only when there is genuinely more to see; otherwise it is needless
        // navigation to a screen showing the same rows.
        if rail.items.count > cap { rows.append(.viewAll(rail)) }
        return rows
    }
}

/// Discover's top level: the rails and sections at four items each. The Top
/// charts come straight after Apple's own rails, above Recently Added and
/// Recent Stations, so the genre row is found without scrolling to the end
/// (Anthony, 2026-10-17). With genres they sit under a "Charts by Genre"
/// heading and the row that names what they show; with none (a SpanDAC that
/// does not serve them, a failed read) there is no heading or row.
func discoverRootRows(rails: [DiscoverRail], genres: [DiscoverGenre], genre: DiscoverGenre?,
                      perRail: Int = 4) -> [DiscoverDisplayRow] {
    let isChart: (DiscoverRail) -> Bool = { $0.section?.isChart ?? false }
    let apple = discoverDisplayRows(rails: rails.filter { $0.section == nil }, perRail: perRail)
    let charts = discoverDisplayRows(rails: rails.filter(isChart), perRail: perRail)
    let sections = discoverDisplayRows(rails: rails.filter { $0.section != nil && !isChart($0) }, perRail: perRail)
    guard !genres.isEmpty else { return apple + charts + sections }
    return apple + [.header("Charts by Genre"), .genre(genre)] + charts + sections
}

/// Indices of the rows a cursor may land on. Headers are not selectable.
///
/// Deliberately an exhaustive switch rather than "anything that is not a
/// header": a new row case must be an explicit decision here, at the point
/// selectability is decided, not only in discoverSelection where it is projected.
/// Those two must agree, and a deny-list lets them drift silently.
func selectableDiscoverIndices(_ rows: [DiscoverDisplayRow]) -> [Int] {
    rows.enumerated().compactMap { i, row in
        switch row {
        case .header:      return nil
        case .item:        return i
        case .viewAll:     return i
        case .genre:       return i
        case .genreChoice: return i
        }
    }
}

/// Project the cursor onto what it is actually pointing at.
func discoverSelection(rows: [DiscoverDisplayRow], cursor: Int) -> DiscoverSelection? {
    let selectable = selectableDiscoverIndices(rows)
    guard cursor >= 0, cursor < selectable.count else { return nil }
    switch rows[selectable[cursor]] {
    case .item(let item):      return .item(item)
    case .viewAll(let r):      return .viewAll(r)
    case .genre(let g):        return .genre(g)
    case .genreChoice(let g):  return .genreChoice(g)
    case .header:              return nil
    }
}

/// What `DiscoverScene` reads a feed through. Two providers stand behind it:
/// `DiscoverFeed` (Apple's web service, needs both tokens) and
/// `BridgeDiscoverFeed` (the Bridge app, needs neither). WHICH one a read uses
/// is the routing coordinator's decision, made per read.
protocol DiscoverFeedReading {
    func rails(limit: Int) throws -> [DiscoverRail]
    func tracks(for item: DiscoverItem) throws -> [DiscoverItem]
    /// The self-named sections (`DiscoverSection`), read AFTER the rails and
    /// shown when they land: the curated rails never wait on them. Never
    /// throws; a section that could not be read is absent.
    func sectionRails() -> [DiscoverRail]
    /// The storefront's genres for the Top charts' genre row. Never throws:
    /// empty means no genre row.
    func genres() -> [DiscoverGenre]
    /// The chart sections for one genre (`discoverGenreChartRails`). Never
    /// throws: empty means none could be read.
    func genreChartRails(genre: DiscoverGenre) -> [DiscoverRail]
}

extension DiscoverFeedReading {
    /// No sections: what every feed but the web service's serves.
    func sectionRails() -> [DiscoverRail] { [] }
    /// No genres, so no genre row: what every feed but the web service's serves.
    func genres() -> [DiscoverGenre] { [] }
    func genreChartRails(genre: DiscoverGenre) -> [DiscoverRail] { [] }
}

final class DiscoverFeed: DiscoverFeedReading {
    private let storefront: String
    private let token: () -> String?
    private let fetch: (String) -> Data?
    private let base = "https://api.music.apple.com"
    /// The ONE deadline every section read shares, from the moment section
    /// loading starts (`sectionRails`). See `defaultSectionDeadline`.
    private let sectionDeadline: TimeInterval

    /// Six seconds for all the sections together, from the start of section
    /// loading. A judgment, not a measurement: the curated rails are already
    /// on screen by then (the scene never makes them wait), so this bounds how
    /// late a section may still arrive and how long `music discover` waits.
    /// Recently Added is the longest chain, two round trips in a row (the
    /// list, then its catalogue lookups), so six seconds leaves about three per
    /// hop, where each `fetch` alone may otherwise wait up to twenty.
    static let defaultSectionDeadline: TimeInterval = 6

    init(storefront: String, token: @escaping () -> String?, fetch: @escaping (String) -> Data?,
         sectionDeadline: TimeInterval = DiscoverFeed.defaultSectionDeadline) {
        self.storefront = storefront
        self.token = token
        self.fetch = fetch
        self.sectionDeadline = sectionDeadline
    }

    /// Apple's For You rails, empty ones dropped. The sections are a separate
    /// read (`sectionRails`), so these never wait on them.
    func rails(limit: Int = 30) throws -> [DiscoverRail] {
        let root = try json(at: "/v1/me/recommendations?limit=\(limit)")
        let rows = root["data"] as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard let id = row["id"] as? String,
                  let a = row["attributes"] as? [String: Any] else { return nil }
            let contents = ((row["relationships"] as? [String: Any])?["contents"]
                            as? [String: Any])?["data"] as? [[String: Any]] ?? []
            let items = decodeItems(contents)
            // A rail with nothing in it is an empty heading, not a row.
            guard !items.isEmpty else { return nil }
            return DiscoverRail(
                id: id,
                title: (a["title"] as? [String: Any])?["stringForDisplay"] as? String ?? "",
                items: items,
                isRecentlyPlayed: (a["kind"] as? String) == "recently-played",
                resourceTypes: (a["resourceTypes"] as? [String]) ?? [])
        }
    }

    /// The mixed recently-played rail: stations, albums and playlists, newest
    /// first. Matches Music.app's own Recently Played row.
    func recentlyPlayed(limit: Int = 20) throws -> [DiscoverItem] {
        let root = try json(at: "/v1/me/recent/played?limit=\(limit)")
        return decodeItems(root["data"] as? [[String: Any]] ?? [])
    }

    // MARK: - Sections

    /// Items per chart. Apple's own default (documented: default 20, max 200).
    static let chartLimit = 20
    /// Recently played stations. 10 is the endpoint's default page.
    static let recentStationsLimit = 10

    /// Every section this feed could read within `sectionDeadline`, empty
    /// ones dropped, in `DiscoverSection` order.
    ///
    /// The three reads (Recently Added, Recent Stations, the charts) run at
    /// once and share ONE deadline from this call's start. A read that has
    /// not finished by then is simply absent: its result, should it land
    /// later, is discarded. A read that fails is absent too, because a
    /// missing "Top Albums" is a smaller wrong than no Discover at all.
    func sectionRails() -> [DiscoverRail] {
        loadDiscoverSections(deadline: sectionDeadline) { [self] in
            [
                { (try? self.recentlyAdded()).map { [.recentlyAdded: $0] } ?? [:] },
                { (try? self.recentStations()).map { [.recentStations: $0] } ?? [:] },
                {
                    guard let charts = try? self.charts() else { return [:] }
                    return [.topSongs: charts.songs, .topAlbums: charts.albums, .topPlaylists: charts.playlists]
                },
            ]
        }
    }

    /// What he added to his library most recently, newest first, as CATALOGUE
    /// items.
    ///
    /// The endpoint answers with LIBRARY resources (`library-albums`,
    /// `library-playlists`, ids like `l.NWqWi1m`, and a library album's
    /// `playParams` carries no catalogue id: Apple's documented example). Every
    /// Discover drill-in and play runs on catalogue ids, so each row is
    /// resolved to its catalogue counterpart through the documented `catalog`
    /// relationship, one batched request per resource type. A row with no
    /// known counterpart (his own playlists, an upload) is DROPPED, never
    /// guessed at: a row whose Enter opens nothing is worse than a shorter rail.
    func recentlyAdded() throws -> [DiscoverItem] {
        let root = try json(at: "/v1/me/library/recently-added")
        let rows = root["data"] as? [[String: Any]] ?? []
        func ids(_ type: String) -> [String] {
            rows.compactMap { ($0["type"] as? String) == type ? $0["id"] as? String : nil }
        }
        // The two lookups run at once: they are one hop of the section's
        // shared deadline, not two.
        var albums: [String: [String: Any]] = [:]
        var playlists: [String: [String: Any]] = [:]
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) { [self] in
            albums = catalogCounterparts(library: "albums", catalogType: "albums", ids: ids("library-albums"))
        }
        DispatchQueue.global().async(group: group) { [self] in
            playlists = catalogCounterparts(library: "playlists", catalogType: "playlists",
                                            ids: ids("library-playlists"))
        }
        group.wait()
        let resolved: [[String: Any]] = rows.compactMap { row in
            guard let id = row["id"] as? String, let type = row["type"] as? String else { return nil }
            switch type {
            case "library-albums":    return albums[id]
            case "library-playlists": return playlists[id]
            default:                  return nil
            }
        }
        return decodeItems(resolved)
    }

    /// Library id -> its catalogue resource, for those that have one. The
    /// catalogue resource's own attributes are used when it carries them; when
    /// it is only an identifier, the library row's attributes (name, artist,
    /// artwork) stand in, under the CATALOGUE id and type. Any failure is an
    /// empty map: the rows simply do not resolve.
    private func catalogCounterparts(library collection: String, catalogType: String,
                                     ids: [String]) -> [String: [String: Any]] {
        guard !ids.isEmpty else { return [:] }
        let list = ids.map { $0.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: ".-_"))) ?? $0 }
            .joined(separator: ",")
        guard let root = try? json(at: "/v1/me/library/\(collection)?ids=\(list)&include=catalog") else { return [:] }
        var out: [String: [String: Any]] = [:]
        for row in root["data"] as? [[String: Any]] ?? [] {
            guard let libraryID = row["id"] as? String,
                  let catalog = (((row["relationships"] as? [String: Any])?["catalog"]
                                  as? [String: Any])?["data"] as? [[String: Any]])?.first,
                  let catalogID = catalog["id"] as? String else { continue }
            let attributes = (catalog["attributes"] as? [String: Any]) ?? (row["attributes"] as? [String: Any])
            guard let attributes else { continue }
            out[libraryID] = ["id": catalogID, "type": (catalog["type"] as? String) ?? catalogType,
                              "attributes": attributes]
        }
        return out
    }

    /// Stations he played recently, newest first. Catalogue stations with
    /// their share URL, so Enter plays them exactly as a For You station does.
    func recentStations() throws -> [DiscoverItem] {
        let root = try json(at: "/v1/me/recent/radio-stations?limit=\(Self.recentStationsLimit)")
        return decodeItems(root["data"] as? [[String: Any]] ?? []).filter { $0.kind == .station }
    }

    /// The storefront's top charts, one request for all three. The response
    /// maps each requested type to an ARRAY of charts; the first chart of each
    /// type with anything in it is the one shown.
    func charts(genreID: String? = nil) throws -> (songs: [DiscoverItem], albums: [DiscoverItem], playlists: [DiscoverItem]) {
        let genre = genreID.map { "&genre=\($0)" } ?? ""
        let root = try json(at: "/v1/catalog/\(storefront)/charts?types=songs,albums,playlists&limit=\(Self.chartLimit)\(genre)")
        let results = root["results"] as? [String: Any] ?? [:]
        func chart(_ type: String, _ kind: DiscoverItemKind) -> [DiscoverItem] {
            for chart in results[type] as? [[String: Any]] ?? [] {
                let items = decodeItems(chart["data"] as? [[String: Any]] ?? []).filter { $0.kind == kind }
                if !items.isEmpty { return items }
            }
            return []
        }
        return (chart("songs", .song), chart("albums", .album), chart("playlists", .playlist))
    }

    /// The storefront's genres, in Apple's order. The root genre ("Music",
    /// the only one with no `parentId`) is left out: the genre row's own "All
    /// genres" stands for it. Probed 2026-10-17: 22 genres for `us`, one page.
    func genres() -> [DiscoverGenre] {
        guard let root = try? json(at: "/v1/catalog/\(storefront)/genres?limit=200") else { return [] }
        return (root["data"] as? [[String: Any]] ?? []).compactMap { row in
            guard let id = row["id"] as? String,
                  let a = row["attributes"] as? [String: Any],
                  let name = a["name"] as? String,
                  a["parentId"] != nil else { return nil }
            return DiscoverGenre(id: id, name: name)
        }
    }

    /// One genre's Top charts, read in one request like the storefront's own.
    func genreChartRails(genre: DiscoverGenre) -> [DiscoverRail] {
        guard let charts = try? charts(genreID: genre.id) else { return [] }
        return discoverGenreChartRails(songs: charts.songs, albums: charts.albums,
                                       playlists: charts.playlists, genre: genre)
    }

    /// The tracks on an album or playlist, for a read-only drill-in. Both live
    /// under `relationships.tracks` and both answer to the developer token
    /// alone (verified 2026-08-25).
    ///
    /// Returns empty for a station without spending a request: stations have no
    /// tracks relationship (the API 400s with "No relationship found matching
    /// 'tracks'"). Their nearest equivalent is the next-tracks feed, which is a
    /// POST that advances the station, so it does not belong behind a browse key.
    func tracks(for item: DiscoverItem) throws -> [DiscoverItem] {
        let collection: String
        switch item.kind {
        case .album: collection = "albums"
        case .playlist: collection = "playlists"
        case .station, .song: return []
        }
        let root = try json(at: "/v1/catalog/\(storefront)/\(collection)/\(item.id)?include=tracks")
        let rows = root["data"] as? [[String: Any]] ?? []
        let tracks = ((rows.first?["relationships"] as? [String: Any])?["tracks"]
                      as? [String: Any])?["data"] as? [[String: Any]] ?? []
        return decodeItems(tracks)
    }

    // MARK: - Parsing

    private func decodeItems(_ rows: [[String: Any]]) -> [DiscoverItem] {
        rows.compactMap { row in
            guard let id = row["id"] as? String,
                  let type = row["type"] as? String,
                  let a = row["attributes"] as? [String: Any],
                  let name = a["name"] as? String,
                  let detail = DiscoverItemDetail(apiType: type, attributes: a)
            else { return nil }
            var item = DiscoverItem(
                id: id,
                name: name,
                subtitle: (a["artistName"] as? String) ?? (a["curatorName"] as? String),
                url: a["url"] as? String,
                artworkURL: (a["artwork"] as? [String: Any])?["url"] as? String,
                detail: detail)
            if case .song = detail { item.album = a["albumName"] as? String }
            return item
        }
    }

    private func json(at path: String) throws -> [String: Any] {
        guard token() != nil else { throw DiscoverFeedError.noToken }
        guard let data = fetch(base + path) else { throw DiscoverFeedError.fetchFailed }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DiscoverFeedError.badResponse
        }
        return root
    }
}

/// The feed's real fetch: a GET with both tokens, blocking up to `timeout`;
/// nil without both tokens, on transport failure or on timeout. The body is
/// returned whatever the HTTP status, as before. A timed-out request is
/// cancelled and its late callback dropped (`blockingTransportFetch`).
/// `transport` and `onLateCallback` are test seams; shipped code uses
/// URLSession.shared.
func makeDiscoverFeedFetch(transport: @escaping StationPageTransport = urlSessionStationPageTransport,
                           timeout: TimeInterval = 20,
                           onLateCallback: @escaping () -> Void = {},
                           developerToken: @escaping () -> String?,
                           userToken: @escaping () -> String?) -> (String) -> Data? {
    return { urlString in
        guard let url = URL(string: urlString),
              let dev = developerToken(),
              let user = userToken() else { return nil }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(dev)", forHTTPHeaderField: "Authorization")
        req.setValue(user, forHTTPHeaderField: "Music-User-Token")
        return blockingTransportFetch(req, transport: transport, timeout: timeout,
                                      onLateCallback: onLateCallback)?.data
    }
}

/// Wired against the real AuthManager. nil when either token is missing —
/// callers hide the Discover tab rather than showing an error surface, the same way
/// makeCatalog() degrades to favorites-only.
func makeDiscoverFeed() -> DiscoverFeed? {
    let auth = AuthManager()
    guard (try? auth.requireDeveloperToken()) != nil, auth.userToken() != nil else { return nil }
    return DiscoverFeed(
        storefront: auth.storefront(),
        token: { AuthManager().userToken() },
        fetch: makeDiscoverFeedFetch(developerToken: { try? AuthManager().requireDeveloperToken() },
                                     userToken: { AuthManager().userToken() }))
}

/// Whether the Discover tab opens at all.
///
/// The door follows the DATA selection, not the output (score: data route and
/// output, step 5). The WEB SERVICE needs a user token (both its endpoints are
/// /v1/me/), so with MusicTUI's own data no sign-in means no tab, exactly as
/// before. SpanDAC on this Mac reads the feed with no keys, so once a person
/// has accepted SpanDAC as the data source the door is open, whatever the
/// output is. A blocked output (C-REPAIR) reads MusicTUI's own data, so it
/// needs the sign-in like open data does. A later change of data source is
/// answered by the scene itself, in words.
///
/// Pure and out here so the door is testable: as a guard inside the shell it
/// could be reverted with every scene-level test still green (Codex S2).
/// `hasUserToken` is only asked when the selection does not already open the
/// door, so SpanDAC data never reads the token file.
func discoverTabAdmitted(selection: EffectiveSelection, hasUserToken: @autoclosure () -> Bool) -> Bool {
    if case .consistent(.spandacMac, _) = selection { return true }
    return hasUserToken()
}

/// Tab goes one screen on, Shift-Tab one back; any other key is not a cycle.
func tabStep(_ key: KeyPress) -> Int? {
    switch key {
    case .char("\t"): return 1
    case .shiftTab: return -1
    default: return nil
    }
}

/// The screen Tab (`step` 1) or Shift-Tab (-1) goes to: the next one in `tabs`
/// that opens, round the end. Without this, Tab from Now stopped at a Discover
/// that needs a sign-in, every time. Nil when no other screen opens.
func tabToCycleTo(from active: SceneID, step: Int, in tabs: [SceneID], opens: (SceneID) -> Bool) -> SceneID? {
    guard let start = tabs.firstIndex(of: active) else { return nil }
    for hop in 1..<max(1, tabs.count) {
        let id = tabs[((start + step * hop) % tabs.count + tabs.count) % tabs.count]
        if opens(id) { return id }
    }
    return nil
}

// MARK: - Section loading, shared by both data sources

/// One section read: what it found, keyed by section. Empty when it failed.
typealias DiscoverSectionRead = () -> [DiscoverSection: [DiscoverItem]]

/// Discover's sections, read under ONE shared deadline from this call's start,
/// for whichever data source supplies `plan`.
///
/// `plan` runs first, inside the deadline (SpanDAC's capability read lives
/// there), and returns the reads to make; they then run at once. A read that
/// has not finished when the deadline passes is simply absent: its result,
/// should it land later, is discarded. A read that failed is absent too,
/// because a missing "Top Albums" is a smaller wrong than no Discover at all.
/// The result is in `DiscoverSection` order, empty sections dropped.
func loadDiscoverSections(deadline: TimeInterval,
                          plan: @escaping () -> [DiscoverSectionRead]) -> [DiscoverRail] {
    let lock = NSLock()
    var found: [DiscoverSection: [DiscoverItem]] = [:]
    var open = true   // false once the deadline has passed: late results are dropped
    func record(_ results: [DiscoverSection: [DiscoverItem]]) {
        lock.lock(); defer { lock.unlock() }
        guard open else { return }
        found.merge(results) { first, _ in first }
    }
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async {
        for read in plan() {
            group.enter()
            DispatchQueue.global().async { record(read()); group.leave() }
        }
        group.leave()
    }
    _ = group.wait(timeout: .now() + deadline)
    lock.lock()
    open = false
    let landed = found
    lock.unlock()
    return DiscoverSection.allCases.compactMap { section in
        guard let items = landed[section], !items.isEmpty else { return nil }
        return DiscoverRail(id: section.railID, title: section.title, items: items,
                            isRecentlyPlayed: false, resourceTypes: section.resourceTypes,
                            section: section)
    }
}
