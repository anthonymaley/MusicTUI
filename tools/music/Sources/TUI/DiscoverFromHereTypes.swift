// tools/music/Sources/TUI/DiscoverFromHereTypes.swift
//
// Shared types: a Discover row's length on the wire, and the journal an earlier
// version kept of the library copies it made, which recovery
// (`DiscoverLegacyRecovery`) reads and finishes. Nothing here makes a copy.
import Foundation

// MARK: K1. The row's length, as the wire gave it

/// What a `slice.containerTracks` row said about its length (W2).
enum RowLength: Equatable { case absent, null, milliseconds(Int), malformed }

/// Reads `row["duration_ms"]`. Key absent -> `.absent`; JSON null -> `.null`;
/// a number that is not a boolean, is exactly integral and is > 0 ->
/// `.milliseconds(n)`; anything else (boolean, string, fraction, zero,
/// negative) -> `.malformed`.
func rowLength(inWireRow row: [String: Any]) -> RowLength {
    guard let value = row["duration_ms"] else { return .absent }
    if value is NSNull { return .null }
    // A JSON `true` bridges to NSNumber and would read as 1; refuse it by type.
    if CFGetTypeID(value as AnyObject) == CFBooleanGetTypeID() { return .malformed }
    guard let ms = value as? Int, ms > 0 else { return .malformed }
    return .milliseconds(ms)
}

// MARK: K3. A library copy, as Companion names it (W3)

let spandacCatalogPlaylistCapability = "library.catalog_playlist"

struct CatalogPlaylistCopy: Equatable {
    let alias: String?
    var hex: String? { alias.flatMap(persistentIDHex(fromAlias:)) }
}

// MARK: K4. The journal (design section 5)

enum DiscoverCopyState: String, Codable, Equatable {
    case intent, owned, listening, uncertain, closed, preexisting
}

struct DiscoverCopyEntry: Codable, Equatable {
    let txn: String              // UUID string
    let playlistID: String       // "pl.…"
    let title: String            // the playlist's name as he was shown it
    var state: DiscoverCopyState
    var hex: String?             // sixteen uppercase hex digits once known
    var copiesRead: Int          // S1's count
    var watching: Bool           // handed to the end watcher and not yet ended
    var copySeen: Bool           // uncertain only: at least one copy was seen
    var toldAtLaunch: Bool       // uncertain only: the launch repeat has been shown
    var priorShuffle: Bool?      // nil = nothing to restore
    var priorRepeat: String?     // RepeatMode.rawValue
    /// True while his modes are known or feared not to be the recorded ones
    /// because of a set of ours, and while a restore attempt's script is in
    /// flight: the recorded values go back whatever the modes read now.
    /// Absent in a journal written before this field.
    var restorePending: Bool? = nil
    let createdAt: Int           // epoch seconds
    var updatedAt: Int
    // Album-cleanup (journal format 2). All nil on a copy entry; absent kind = a copy.
    // For an album entry: playlistID = album id, title = album name, copiesRead = 0.
    var kind: DiscoverPlayKind? = nil
    var containerName: String? = nil     // "__discover__ <txn> — <album>", the transaction token
    var writeSentAt: Double? = nil       // epoch seconds WITH fraction, written before the ensure
    var listeningEnded: Bool? = nil      // recorded at the end or a refusal after S3; gates nothing (CH8)
    var containerGone: Bool? = nil       // the container read absent (CH6)
    var endTold: Bool? = nil             // the end line was posted (CH9)
    var uncertainReason: String? = nil   // "outcome_unknown" (reconcile retries) | "not_created" | "several"
    var entryIDs: [String]? = nil        // E, the container's ordered track IDs at S7
    var beforeFile: String? = nil        // B's side file, "before-<txn>.json"
    var songs: [DiscoverAlbumSong]? = nil

    enum CodingKeys: String, CodingKey {
        case txn
        case playlistID = "playlist_id"
        case title, state, hex
        case copiesRead = "copies_read"
        case watching
        case copySeen = "copy_seen"
        case toldAtLaunch = "told_at_launch"
        case priorShuffle = "prior_shuffle"
        case priorRepeat = "prior_repeat"
        case restorePending = "restore_pending"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case kind
        case containerName = "container_name"
        case writeSentAt = "write_sent_at"
        case listeningEnded = "listening_ended"
        case containerGone = "container_gone"
        case endTold = "end_told"
        case uncertainReason = "uncertain_reason"
        case entryIDs = "entry_ids"
        case beforeFile = "before_file"
        case songs
    }

    var isDeletable: Bool { (state == .owned || state == .listening) && hex != nil }
}

enum DiscoverCopyJournalError: Error, Equatable {
    case busy, unreadable, tooNew, notFound, writeFailed(String)
}

enum DiscoverCopyDeleteResult: Equatable {
    case deleted       // deleted, then read absent
    case alreadyGone   // read absent before any delete
    case spared        // our hex is the current playlist and the state is not stopped
    case kept          // not deletable (preexisting, uncertain, intent, closed): nothing was deleted
    case failed        // the script failed, or the copy still read present after the delete
}

// MARK: K7. Bounds. One place, so tests and code agree.

enum DiscoverCopyTiming {
    static let endEvidenceGap: TimeInterval = 3       // watcher
    static let scriptTimeout: TimeInterval = 5        // per osascript call
}

// MARK: K8. How every script finds the copy (CHOSEN: the loop form, CH1)

/// AppleScript lines (no `tell` wrapper) that leave `pl` set to the playlist
/// whose persistent ID is `hex`, or to `missing value`. `hex` is
/// `persistentIDHex`'s output (sixteen `0-9A-F`), so it needs no escaping; for
/// anything else the preamble leaves `pl` missing.
func discoverCopyLookupPreamble(hex: String) -> String {
    let isHex = hex.utf8.count == 16 && hex.utf8.allSatisfy {
        ($0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9"))
            || ($0 >= UInt8(ascii: "A") && $0 <= UInt8(ascii: "F"))
    }
    guard isHex else { return "set pl to missing value" }
    return """
    set pl to missing value
    repeat with p in playlists
        if (persistent ID of p) is "\(hex)" then
            set pl to contents of p
            exit repeat
        end if
    end repeat
    """
}

/// A copy WAS seen.
func discoverCopyLeftText(playlist: String) -> String {
    "MusicTUI left '\(playlist)' in your library because it couldn't be sure it added it."
}

/// No copy was seen.
func discoverCopyMaybeAddedText(playlist: String) -> String {
    "MusicTUI couldn't confirm whether '\(playlist)' was added to your library; if it was, it stays there. Nothing played."
}
