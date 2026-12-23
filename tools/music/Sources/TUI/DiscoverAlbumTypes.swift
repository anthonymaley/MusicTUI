// tools/music/Sources/TUI/DiscoverAlbumTypes.swift
//
// The album half of that journal. An earlier version played a Discover album
// through a temporary library playlist (the container), and every song that
// added had to be proven ours before it could be removed. These are the
// journal's song type and the types, name gate and wordings the proof
// collector, song guard, end and reconcile share. Nothing here makes a container.
import Foundation

// MARK: K1. Which kind of play-from-here a request or journal entry is

enum DiscoverPlayKind: String, Codable, Equatable {
    case playlistCopy = "playlist_copy"
    case albumContainer = "album_container"
}

// MARK: K2. One song of an album entry (journal, design 4.7)

enum DiscoverAlbumSongState: String, Codable, Equatable {
    case intent, pending, owned, preexisting, uncertain, deleted, kept

    /// `preexisting`, `uncertain`, `deleted` and `kept` never change again.
    var isTerminal: Bool {
        switch self {
        case .preexisting, .uncertain, .deleted, .kept: return true
        case .intent, .pending, .owned: return false
        }
    }
}

struct DiscoverAlbumSong: Codable, Equatable {
    let position: Int              // 1-based within the slice
    let catalogueID: String
    let title: String              // as he was shown it (DiscoverItem.name)
    let artist: String             // DiscoverItem.subtitle ?? ""
    let durationMS: Int?           // .milliseconds(n) -> n, else nil
    var relationsBefore: [Int]     // [R1] at G-a, [R1, R2] after S2
    var entryHex: String?          // e_i, written with E at S7
    var alias: String?             // a_i, once P4 has held
    var cloudStatus: String?       // as read for P7
    var state: DiscoverAlbumSongState
    var p4FirstSeenAt: Double?     // epoch seconds of the first of P4's two reads (CH7)
    var uncertainReason: String?   // diagnostics only (CH7)
    var keptReason: String?        // "loved" | "album" | "playlist" | "couldn't check"
    var keptPlaylist: String?
    var guardStrikes: Int = 0      // unreadable / still / no answer / timeout so far (3 -> kept)
    var toldAtLaunch: Bool = false
    var deletedAt: Double?

    enum CodingKeys: String, CodingKey {
        case position
        case catalogueID = "catalogue_id"
        case title, artist
        case durationMS = "duration_ms"
        case relationsBefore = "relations_before"
        case entryHex = "entry_hex"
        case alias
        case cloudStatus = "cloud_status"
        case state
        case p4FirstSeenAt = "p4_first_seen_at"
        case uncertainReason = "uncertain_reason"
        case keptReason = "kept_reason"
        case keptPlaylist = "kept_playlist"
        case guardStrikes = "guard_strikes"
        case toldAtLaunch = "told_at_launch"
        case deletedAt = "deleted_at"
    }
}

// MARK: K4. The relations op, as the client sees it (W2, W3)

let spandacLibraryRelationsOp = "slice.libraryRelations"

protocol SpanDACLibraryRelationsReading {
    /// slice.status capabilities name ALL of slice.libraryEnsurePlaylist, slice.libraryRelations
    /// and library.catalog_playlist (CH2). Unreadable status = false.
    var offersAlbumCleanup: Bool { get }
    /// Catalogue id -> every relation's alias (nil = unresolved). Throws
    /// SpanDACLibraryOpError.notOffered or .failed(detail); never .outcomeUnknown.
    func relations(catalogueIDs: [String]) throws -> [String: [String?]]
}

// MARK: K6. The song guard's answers and what the deleter made of them (A4 produces, A5 consumes)

enum DiscoverSongGuardAnswer: Equatable {
    case gone, keptLoved, keptAlbum, keptPlaylist(String), spared, deleted, still, unreadable, checked
}

enum DiscoverSongGuardOutcome: Equatable {
    case deleted                              // now `deleted` (deleted, or already gone)
    case kept(reason: String, playlist: String?)
    case spared                               // left `owned`; retried
    case retry(strikes: Int)                  // left `owned`; retried
    case gaveUp                               // third strike: `kept`, "couldn't check"
    case notRun                               // no script: not owned, bad hex, or container not gone
}

// MARK: K8. Bounds. One place, so tests and code agree.

enum DiscoverAlbumTiming {
    static let proofWindow: TimeInterval = 180       // design CHOSEN: [writeSentAt, +180 s]
    static let collectorCadence: TimeInterval = 5    // design CHOSEN
    static let p4MinGap: TimeInterval = 2            // design: two reads at least 2 s apart
    static let p5LateSlack = 2                       // design rev 3: date added in [S, S + 2 s]
    static let guardScriptTimeout: TimeInterval = 10 // design CHOSEN from L0 (1.71-1.74 s)
    static let proofReadTimeout: TimeInterval = 5    // CHOSEN: the shipped scriptTimeout
    static let retryInterval: TimeInterval = 30      // design (spared); CH16 for strikes
    static let guardStrikes = 3                      // design CHOSEN
}

// MARK: K10. The AppleScript name gate (section 1.5)

/// Every variable an album-cleanup script may assign (CHOSEN). Two-word camelCase,
/// so none can be a Music.app or AppleScript term.
let discoverAlbumScriptVariables: Set<String> = [
    "beforeIDList", "beforeIDText",                                        // B-script
    "fieldSep", "songHits", "hitCount", "songRef", "titleText", "artistText",
    "lengthText", "addedValue", "addedText", "cloudText",                  // P-read
    "userLists", "liveHolds", "plRef", "plSmart", "plIDText", "plNameText",
    "plHitCount", "lovedFlag", "albumLovedFlag", "stateText", "currentSongID",
    "afterHits",                                                           // G-script
    "foundText",                                                           // F-script
]

/// Never a variable: measured failures first, then terms these scripts touch.
let discoverAppleScriptReservedNames: Set<String> = [
    "active", "left", "right", "name", "id", "index", "count", "class", "kind", "state",
    "position", "duration", "start", "finish", "rating", "loved", "favorited", "album",
    "artist", "track", "tracks", "playlist", "playlists", "source", "volume", "time",
    "date", "year", "size", "result", "text", "item", "items", "first", "last", "front",
    "back", "beginning", "end", "every", "some", "contents", "version", "selection",
    "current", "smart", "shuffle", "repeat", "mode", "genre", "location", "container",
    "added", "played", "cloud", "status", "special", "persistent", "description",
]

private let discoverAppleScriptSetPattern = try! NSRegularExpression(
    pattern: #"\bset\s+([A-Za-z_][A-Za-z0-9_]*)\s+to\b"#)
private let discoverAppleScriptRepeatPattern = try! NSRegularExpression(
    pattern: #"\brepeat\s+with\s+([A-Za-z_][A-Za-z0-9_]*)\s+in\b"#)

/// Names a script assigns: `set X to` (not `set AppleScript's …`) and `repeat with X in`.
func appleScriptAssignedNames(_ script: String) -> Set<String> {
    let whole = NSRange(script.startIndex..., in: script)
    var names = Set<String>()
    for pattern in [discoverAppleScriptSetPattern, discoverAppleScriptRepeatPattern] {
        for match in pattern.matches(in: script, range: whole) {
            guard let range = Range(match.range(at: 1), in: script) else { continue }
            names.insert(String(script[range]))
        }
    }
    return names
}

/// `'T1'`, `'T1' and 'T2'`, `'T1', 'T2' and 'T3'` …
func discoverAlbumJoinedList(_ items: [String]) -> String {
    switch items.count {
    case 0: return ""
    case 1: return items[0]
    default: return items.dropLast().joined(separator: ", ") + " and " + items[items.count - 1]
    }
}

/// The label a kept song carries in the end line (CH26's stored reasons).
func discoverAlbumKeptLabel(reason: String?, playlist: String?) -> String {
    switch reason {
    case "loved": return "loved"
    case "album": return "album loved"
    case "playlist": return playlist.map { "in '\($0)'" } ?? "in a playlist"
    default: return "couldn't check"
    }
}

/// `Kept 'T1' (loved) and 'T2' (in 'House') from 'A'; removed the other N.`
/// With N = 0: `Kept 'T1' (loved) from 'A'.` `kept` are the songs in state
/// `kept`, in album order; each is labelled by its `keptReason` / `keptPlaylist`.
func discoverAlbumKeptText(kept: [DiscoverAlbumSong], album: String, removed: Int) -> String {
    let items = kept.map { "'\($0.title)' (\(discoverAlbumKeptLabel(reason: $0.keptReason, playlist: $0.keptPlaylist)))" }
    let head = "Kept \(discoverAlbumJoinedList(items)) from '\(album)'"
    return removed > 0 ? head + "; removed the other \(removed)." : head + "."
}

/// One title: `… left 'T' from 'A' … it added it.`; more: `… 'T1' and 'T2' … it added them.`
func discoverAlbumLeftText(titles: [String], album: String) -> String {
    let list = discoverAlbumJoinedList(titles.map { "'\($0)'" })
    let pronoun = titles.count == 1 ? "it" : "them"
    return "MusicTUI left \(list) from '\(album)' in your library because it couldn't prove it added \(pronoun)."
}

func discoverAlbumAllRemovedText(album: String) -> String {
    "Removed the songs '\(album)' added."
}
