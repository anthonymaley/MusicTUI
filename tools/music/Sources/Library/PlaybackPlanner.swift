// tools/music/Sources/Library/PlaybackPlanner.swift
//
// One pure, read-only answer to "how does this play?" for every surface, item
// kind, membership, output and Companion state (Option B plan, I1). It reads
// nothing and writes nothing: callers hand it a membership summary they read
// with `LibraryMembership`, and act on the plan.
//
// Phase 1:
//   - `playExisting`: everything is in the library (or a station, or the
//     Local Library / Multi-Genre DJ): play natively, no temporary playlist.
//   - `playCompanion`: the selected output is Companion on iPhone/iPad. (Mac
//     listening through Companion is Phase 2; in Phase 1 it is `unavailable`.)
//   - `requiresConsent`: playing it on a Music.app output would add songs (or
//     their membership cannot be proven): the TUI prompt or `--add-to-library`.
//   - `unavailable(reason)`.
// Rules that never bend: the Local Library DJ and the Multi-Genre DJ never
// yield `requiresConsent`; stations never do.
import Foundation

/// Where the play was asked for.
enum PlaybackSurface: Equatable, CaseIterable {
    case discoverRail
    case searchRow
    /// The DJ box's catalogue mix (an artist mix of catalogue songs).
    case djCatalogue
    case djLocalLibrary
    case djMultiGenre
    /// `music play N` of a cached catalogue row.
    case cliPlayIndex
    /// `music play <Apple Music song link>`.
    case cliSongLink
    /// `music play --song X` / `music play "Title" "Artist"` that fell through
    /// to the catalogue.
    case cliPlayQuery
}

enum PlaybackItemKind: Equatable, CaseIterable {
    case song, album, playlist, station
}

/// Where the sound goes.
enum PlaybackOutputKind: Equatable, CaseIterable {
    /// Music.app to AirPlay speakers.
    case musicAppAirPlay
    /// Music.app on this Mac's own output.
    case musicAppPlain
    /// Music.app through the Mac DAC route (rate follow).
    case macDACRoute
    /// Companion's output on an iPhone or iPad.
    case companionDevice

    var isMusicApp: Bool { self != .companionDevice }
}

enum CompanionState: Equatable, CaseIterable {
    case absent, free, trial, paid, outdated
}

struct PlaybackPlanInput: Equatable {
    let surface: PlaybackSurface
    let kind: PlaybackItemKind
    /// Membership of the item's songs. Ignored for a station and for the
    /// library DJs.
    let membership: LibraryMembershipSummary
    let output: PlaybackOutputKind
    let companion: CompanionState
    /// The person asked to listen on this Mac without adding (CLI
    /// `--listen-on-mac`; Phase 2's [Enter]).
    var listenOnMacRequested: Bool = false
}

enum PlaybackPlan: Equatable {
    case playExisting
    case playCompanion
    /// `addCount`: confirmed absent (what "Add N songs" adds);
    /// `alreadyOwned`; `cantCheck`: owned-unresolved, ambiguous or unreadable,
    /// never added.
    case requiresConsent(addCount: Int, alreadyOwned: Int, cantCheck: Int)
    case unavailable(String)
}

/// Said for `--listen-on-mac`, and for Mac listening generally, in Phase 1.
let macListenArrivesLater = "Listening on this Mac without adding arrives with \(companionShortName)'s next update."
/// D-B3: the catalogue DJ plays on iPhone/iPad until Mac listening is proven.
let catalogueDJOnIPhoneIPadOnly = "The DJ's catalogue mixes play on \(companionShortName) on iPhone or iPad for now."
let companionNotConnected = "\(companionShortName) isn't connected. Open it on your iPhone or iPad."
let companionNeedsUpdate = "Update \(companionShortName) to play this."

enum PlaybackPlanner {
    static func plan(_ input: PlaybackPlanInput) -> PlaybackPlan {
        // Companion on iPhone/iPad plays the catalogue itself: nothing is added.
        if input.output == .companionDevice {
            switch input.companion {
            case .absent: return .unavailable(companionNotConnected)
            case .outdated: return .unavailable(companionNeedsUpdate)
            case .free, .trial, .paid: return .playCompanion
            }
        }
        // Music.app outputs from here on.
        if input.listenOnMacRequested { return .unavailable(macListenArrivesLater) }
        if input.kind == .station { return .playExisting }
        switch input.surface {
        case .djLocalLibrary, .djMultiGenre:
            return .playExisting
        case .djCatalogue:
            return .unavailable(catalogueDJOnIPhoneIPadOnly)
        case .discoverRail, .searchRow, .cliPlayIndex, .cliSongLink, .cliPlayQuery:
            break
        }
        let m = input.membership
        guard !m.isEmpty else { return .unavailable("There's nothing to play.") }
        if m.absentCount == 0 && m.cantCheckCount == 0 { return .playExisting }
        return .requiresConsent(addCount: m.absentCount, alreadyOwned: m.ownedCount, cantCheck: m.cantCheckCount)
    }
}
