// tools/music/Sources/Library/LibraryMembership.swift
//
// Whether catalogue songs are in the person's library: a READ-ONLY, permanent
// API (Option B plan, "Membership: proving absence", B2). The consent prompt's
// counts and the playback planner use it.
//
// Sources, in order:
//   1. Companion on this Mac: `slice.libraryRelations`
//      (`SpanDACLibraryRelations`, built for album cleanup and used here with
//      NO cleanup capability gate). Per id: `[]` absent, `[alias]` owned,
//      `[null]` owned but unresolved, more than one element ambiguous.
//   2. Without Companion: the web API's
//      `GET /v1/catalog/{sf}/songs/{id}?relate=library` with the user token
//      (measured discriminating in the 12-20 probe through MusicKit's data
//      request; one library item for a library song, none for an absent one).
//   3. Otherwise every id is `cantCheck`.
//
// **Title/artist matching is never proof of absence** (the probe's "oh baby"):
// nothing here searches by name, and a read that fails is `cantCheck`, never
// `absent`.
import Foundation

/// One catalogue id's membership.
enum LibraryMembershipStatus: Equatable {
    /// Confirmed not in the library. The only status that counts toward
    /// "Add N songs".
    case absent
    /// In the library. `alias` is Companion's persistent-ID alias when it gave
    /// one (the web API gives a library id, not an alias, so nil there).
    case owned(alias: String?)
    /// In the library, but Companion could not resolve which track.
    case ownedUnresolved
    /// More than one library relation: which one is his is unknown.
    case ambiguous
    /// Could not be read; says why.
    case cantCheck(String)

    var isOwned: Bool {
        if case .owned = self { return true }
        return false
    }
}

/// Reads membership for catalogue ids. Never throws: a failure is
/// `.cantCheck(reason)` for the ids it covers. Every requested id is in the
/// answer.
protocol LibraryMembership {
    func membership(of catalogueIDs: [String]) -> [String: LibraryMembershipStatus]
}

/// `slice.libraryRelations`' answer for one id, classified (pure).
func classifyLibraryRelations(_ aliases: [String?]) -> LibraryMembershipStatus {
    switch aliases.count {
    case 0: return .absent
    case 1: return aliases[0].map { .owned(alias: $0) } ?? .ownedUnresolved
    default: return .ambiguous
    }
}

/// Companion on this Mac. Decoupled from album cleanup: no
/// `offersAlbumCleanup` gate; an older Companion answering `unknown_op` makes
/// every id `cantCheck`.
///
/// Companion takes at most `companionMaxIDsPerCall` ids a call (review B5), so
/// the distinct ids go in batches of `batchSize`. Each batch stands alone: one
/// that fails makes only ITS ids `cantCheck`; the others keep their answers.
struct CompanionLibraryMembership: LibraryMembership {
    let relations: SpanDACLibraryRelationsReading
    var batchSize: Int = companionIDsPerBatch

    func membership(of catalogueIDs: [String]) -> [String: LibraryMembershipStatus] {
        let distinct = orderedDistinct(catalogueIDs)
        guard !distinct.isEmpty else { return [:] }
        var out: [String: LibraryMembershipStatus] = [:]
        for batch in distinct.chunked(batchSize) {
            let rows: [String: [String?]]
            do {
                rows = try relations.relations(catalogueIDs: batch)
            } catch SpanDACLibraryOpError.notOffered {
                out.merge(allCantCheck(batch, "Update \(companionName) to check your library from here."),
                          uniquingKeysWith: { $1 })
                continue
            } catch {
                out.merge(allCantCheck(batch, error.localizedDescription), uniquingKeysWith: { $1 })
                continue
            }
            for id in batch {
                out[id] = rows[id].map(classifyLibraryRelations) ?? .cantCheck("\(companionName) left it out.")
            }
        }
        return out
    }
}

/// The path `RESTLibraryMembership` reads for one id.
func catalogSongLibraryRelationPath(storefront: String, id: String) -> String {
    "/v1/catalog/\(storefront)/songs/\(id)?relate=library"
}

/// The web API's answer for one id, classified (pure). Strict (review B5):
/// anything but exactly the shape asked for is `cantCheck`, never guessed
/// into `absent` or `owned`. Required:
///   - a 2xx with a JSON object and no `errors`;
///   - `data` holding exactly ONE resource, of type `songs`, whose `id` is
///     `requestedID` (another song, an equivalent, or several: can't check);
///   - its `relationships.library` an object with no `next` (a paginated
///     relationship is not the whole answer) and a `data` array whose every
///     element is an object with a non-empty string `id` (and, when it says,
///     type `library-songs`).
/// Then 0 items is `absent`, 1 is `owned`, more is `ambiguous`.
func classifyCatalogSongLibraryRelation(data: Data, status: Int, requestedID: String) -> LibraryMembershipStatus {
    guard (200...299).contains(status) else { return .cantCheck("Apple Music answered \(status).") }
    let unreadable = LibraryMembershipStatus.cantCheck("Apple Music's answer didn't say.")
    guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], json["errors"] == nil,
          let resources = json["data"] as? [Any], resources.count == 1,
          let song = resources[0] as? [String: Any],
          song["type"] as? String == "songs",
          let id = song["id"] as? String, id == requestedID,
          let relationships = song["relationships"] as? [String: Any],
          let library = relationships["library"] as? [String: Any],
          library["next"] == nil,
          let items = library["data"] as? [Any] else {
        return unreadable
    }
    for item in items {
        guard let row = item as? [String: Any], let itemID = row["id"] as? String, !itemID.isEmpty else {
            return unreadable
        }
        if let type = row["type"] {
            guard type as? String == "library-songs" else { return unreadable }
        }
    }
    switch items.count {
    case 0: return .absent
    case 1: return .owned(alias: nil)
    default: return .ambiguous
    }
}

/// The web API with the user token. One read per id (the measured form; a
/// batched `songs?ids=` form is not used until measured). An id that is not a
/// catalogue song id (`isCatalogueSongID`) is `cantCheck` with no request.
struct RESTLibraryMembership: LibraryMembership {
    let storefront: String
    let get: (String) throws -> (Data, Int)

    init(storefront: String, get: @escaping (String) throws -> (Data, Int)) {
        self.storefront = storefront
        self.get = get
    }

    /// Over a real backend; nil without a user token (the relation needs it).
    init?(api: RESTAPIBackend) {
        guard api.userToken != nil else { return nil }
        self.init(storefront: api.storefront, get: { path in try syncRun { try await api.get(path) } })
    }

    func membership(of catalogueIDs: [String]) -> [String: LibraryMembershipStatus] {
        var out: [String: LibraryMembershipStatus] = [:]
        for id in orderedDistinct(catalogueIDs) {
            // Review round 2, B2: an id that is not a catalogue song id is
            // never put in a request path; it can't be checked.
            guard isCatalogueSongID(id) else {
                out[id] = .cantCheck("That isn't an Apple Music song id.")
                continue
            }
            do {
                let (data, status) = try get(catalogSongLibraryRelationPath(storefront: storefront, id: id))
                out[id] = classifyCatalogSongLibraryRelation(data: data, status: status, requestedID: id)
            } catch {
                out[id] = .cantCheck(error.localizedDescription)
            }
        }
        return out
    }
}

/// No way to check: every id is `cantCheck(reason)`.
struct UncheckableLibraryMembership: LibraryMembership {
    let reason: String
    func membership(of catalogueIDs: [String]) -> [String: LibraryMembershipStatus] {
        allCantCheck(orderedDistinct(catalogueIDs), reason)
    }
}

/// The membership source to use: Companion when there is one, else the web
/// API with a user token, else none.
func makeLibraryMembership(companion: SpanDACLibraryRelationsReading?, api: RESTAPIBackend?) -> LibraryMembership {
    if let companion { return CompanionLibraryMembership(relations: companion) }
    if let api, let rest = RESTLibraryMembership(api: api) { return rest }
    return UncheckableLibraryMembership(reason: "MusicTUI can't check your library without \(companionName) "
                                        + "or Apple Music sign-in.")
}

/// The counts a prompt, a refusal and the planner use, over DISTINCT ids (a
/// song repeated in an album is one song to add).
struct LibraryMembershipSummary: Equatable {
    /// The ids in the order asked, duplicates kept.
    let ids: [String]
    let statuses: [String: LibraryMembershipStatus]

    init(ids: [String], statuses: [String: LibraryMembershipStatus]) {
        self.ids = ids
        var filled = statuses
        for id in ids where filled[id] == nil { filled[id] = .cantCheck("Not read.") }
        self.statuses = filled
    }

    init(ids: [String], membership: LibraryMembership) {
        self.init(ids: ids, statuses: membership.membership(of: ids))
    }

    /// A summary of `count` songs all owned / all absent: for surfaces with
    /// nothing to look up (a station, a library row) and for tests.
    static func allOwned(_ count: Int) -> LibraryMembershipSummary {
        let ids = (0..<count).map { "owned-\($0)" }
        return LibraryMembershipSummary(ids: ids, statuses: Dictionary(uniqueKeysWithValues: ids.map {
            ($0, LibraryMembershipStatus.owned(alias: nil)) }))
    }

    private var distinct: [String] { orderedDistinct(ids) }

    /// Confirmed absent, in order: what an add would send.
    var absentIDs: [String] { distinct.filter { statuses[$0] == .absent } }
    var absentCount: Int { absentIDs.count }
    var ownedCount: Int { distinct.filter { statuses[$0]?.isOwned == true }.count }
    var ownedUnresolvedCount: Int { distinct.filter { statuses[$0] == .ownedUnresolved }.count }
    var ambiguousCount: Int { distinct.filter { statuses[$0] == .ambiguous }.count }
    var unreadableCount: Int {
        distinct.filter { if case .cantCheck = statuses[$0] { return true }; return false }.count
    }
    /// Shown as "N can't be checked" and never added: owned-unresolved,
    /// ambiguous and unreadable.
    var cantCheckCount: Int { ownedUnresolvedCount + ambiguousCount + unreadableCount }
    var isEmpty: Bool { ids.isEmpty }
}

// MARK: - Helpers

func orderedDistinct(_ ids: [String]) -> [String] {
    var seen = Set<String>()
    return ids.filter { seen.insert($0).inserted }
}

private func allCantCheck(_ ids: [String], _ reason: String) -> [String: LibraryMembershipStatus] {
    Dictionary(uniqueKeysWithValues: ids.map { ($0, LibraryMembershipStatus.cantCheck(reason)) })
}

extension SourceAppClient {
    /// Membership through THIS client's Companion (its relations read).
    func libraryMembership() -> LibraryMembership {
        CompanionLibraryMembership(relations: libraryRelations())
    }
}
