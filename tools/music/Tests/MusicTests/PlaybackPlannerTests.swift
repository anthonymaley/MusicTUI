// tools/music/Tests/MusicTests/PlaybackPlannerTests.swift
//
// The playback planner's matrix (Option B plan I1), table-driven, plus the
// rules that hold over EVERY combination of surface, kind, output, Companion
// state and membership shape.
import XCTest
@testable import music

final class PlaybackPlannerTests: XCTestCase {

    // Membership shapes over three songs.
    private enum Shape: CaseIterable {
        case allOwned, allAbsent, partlyOwned, ownedUnresolvedOnly, ambiguousOnly, unreadable, mixedUnknown, empty

        var summary: LibraryMembershipSummary {
            let ids = ["1", "2", "3"]
            func with(_ s: [LibraryMembershipStatus]) -> LibraryMembershipSummary {
                LibraryMembershipSummary(ids: ids, statuses: Dictionary(uniqueKeysWithValues: zip(ids, s)))
            }
            switch self {
            case .allOwned: return with([.owned(alias: "a"), .owned(alias: nil), .owned(alias: "c")])
            case .allAbsent: return with([.absent, .absent, .absent])
            case .partlyOwned: return with([.owned(alias: "a"), .absent, .absent])
            case .ownedUnresolvedOnly: return with([.owned(alias: "a"), .ownedUnresolved, .owned(alias: "c")])
            case .ambiguousOnly: return with([.ambiguous, .owned(alias: nil), .owned(alias: nil)])
            case .unreadable: return with([.cantCheck("x"), .cantCheck("x"), .cantCheck("x")])
            case .mixedUnknown: return with([.absent, .ownedUnresolved, .cantCheck("x")])
            case .empty: return LibraryMembershipSummary(ids: [], statuses: [:])
            }
        }
    }

    private func plan(_ surface: PlaybackSurface, _ kind: PlaybackItemKind, _ shape: Shape,
                      _ output: PlaybackOutputKind, _ companion: CompanionState = .paid,
                      listen: Bool = false) -> PlaybackPlan {
        PlaybackPlanner.plan(PlaybackPlanInput(surface: surface, kind: kind, membership: shape.summary,
                                               output: output, companion: companion, listenOnMacRequested: listen))
    }

    // MARK: The table

    func testTheMatrix() {
        typealias Row = (PlaybackSurface, PlaybackItemKind, Shape, PlaybackOutputKind, CompanionState, Bool, PlaybackPlan)
        let rows: [Row] = [
            // Owned plays natively on every Music.app output, every surface.
            (.discoverRail, .album, .allOwned, .musicAppAirPlay, .absent, false, .playExisting),
            (.discoverRail, .song, .allOwned, .musicAppPlain, .free, false, .playExisting),
            (.searchRow, .album, .allOwned, .macDACRoute, .paid, false, .playExisting),
            (.cliPlayIndex, .song, .allOwned, .musicAppPlain, .absent, false, .playExisting),
            (.cliSongLink, .song, .allOwned, .musicAppPlain, .absent, false, .playExisting),
            (.cliPlayQuery, .song, .allOwned, .musicAppPlain, .absent, false, .playExisting),
            (.discoverRail, .playlist, .allOwned, .musicAppAirPlay, .trial, false, .playExisting),
            // Not owned on a Music.app output: consent, counted.
            (.discoverRail, .album, .allAbsent, .musicAppAirPlay, .absent, false,
             .requiresConsent(addCount: 3, alreadyOwned: 0, cantCheck: 0)),
            (.discoverRail, .album, .partlyOwned, .macDACRoute, .paid, false,
             .requiresConsent(addCount: 2, alreadyOwned: 1, cantCheck: 0)),
            (.searchRow, .playlist, .partlyOwned, .musicAppPlain, .free, false,
             .requiresConsent(addCount: 2, alreadyOwned: 1, cantCheck: 0)),
            (.cliPlayIndex, .song, .allAbsent, .musicAppPlain, .absent, false,
             .requiresConsent(addCount: 3, alreadyOwned: 0, cantCheck: 0)),
            // Unknown is never "absent" and never playable as owned.
            (.discoverRail, .album, .ownedUnresolvedOnly, .musicAppAirPlay, .paid, false,
             .requiresConsent(addCount: 0, alreadyOwned: 2, cantCheck: 1)),
            (.discoverRail, .album, .ambiguousOnly, .musicAppAirPlay, .paid, false,
             .requiresConsent(addCount: 0, alreadyOwned: 2, cantCheck: 1)),
            (.cliSongLink, .song, .unreadable, .musicAppPlain, .absent, false,
             .requiresConsent(addCount: 0, alreadyOwned: 0, cantCheck: 3)),
            (.searchRow, .album, .mixedUnknown, .macDACRoute, .paid, false,
             .requiresConsent(addCount: 1, alreadyOwned: 0, cantCheck: 2)),
            // Stations never need consent.
            (.discoverRail, .station, .allAbsent, .musicAppAirPlay, .absent, false, .playExisting),
            (.searchRow, .station, .unreadable, .macDACRoute, .paid, false, .playExisting),
            // The library DJs never prompt; the catalogue DJ is iPhone/iPad only (D-B3).
            (.djLocalLibrary, .song, .allAbsent, .musicAppAirPlay, .absent, false, .playExisting),
            (.djMultiGenre, .song, .unreadable, .macDACRoute, .paid, false, .playExisting),
            (.djCatalogue, .song, .allAbsent, .musicAppAirPlay, .paid, false, .unavailable(catalogueDJOnIPhoneIPadOnly)),
            (.djCatalogue, .song, .allOwned, .musicAppPlain, .paid, false, .unavailable(catalogueDJOnIPhoneIPadOnly)),
            // Companion on iPhone/iPad plays the catalogue itself: nothing is added.
            (.discoverRail, .album, .allAbsent, .companionDevice, .free, false, .playCompanion),
            (.djCatalogue, .song, .allAbsent, .companionDevice, .trial, false, .playCompanion),
            (.cliPlayIndex, .song, .unreadable, .companionDevice, .paid, false, .playCompanion),
            (.searchRow, .song, .allAbsent, .companionDevice, .absent, false, .unavailable(companionNotConnected)),
            (.searchRow, .song, .allAbsent, .companionDevice, .outdated, false, .unavailable(companionNeedsUpdate)),
            // Mac listening without adding (Phase 2): the paid Companion or its
            // trial, owned or not; never the free one (D-B2).
            (.cliPlayIndex, .song, .allAbsent, .musicAppPlain, .paid, true, .listenOnMac),
            (.discoverRail, .album, .allOwned, .macDACRoute, .trial, true, .listenOnMac),
            (.searchRow, .song, .allAbsent, .musicAppAirPlay, .free, true, .unavailable(listenNeedsPaidCompanion)),
            (.discoverRail, .album, .allAbsent, .musicAppAirPlay, .outdated, true, .unavailable(updateCompanionToListenOnMac)),
            // Nothing to play.
            (.discoverRail, .album, .empty, .musicAppAirPlay, .paid, false, .unavailable("There's nothing to play.")),
        ]
        for (surface, kind, shape, output, companion, listen, expected) in rows {
            XCTAssertEqual(plan(surface, kind, shape, output, companion, listen: listen), expected,
                           "\(surface) \(kind) \(shape) \(output) \(companion) listen=\(listen)")
        }
    }

    // MARK: Rules over every combination

    private func everyCombination(_ body: (PlaybackSurface, PlaybackItemKind, Shape, PlaybackOutputKind,
                                           CompanionState, Bool, PlaybackPlan) -> Void) {
        for surface in PlaybackSurface.allCases {
            for kind in PlaybackItemKind.allCases {
                for shape in Shape.allCases {
                    for output in PlaybackOutputKind.allCases {
                        for companion in CompanionState.allCases {
                            for listen in [false, true] {
                                body(surface, kind, shape, output, companion, listen,
                                     plan(surface, kind, shape, output, companion, listen: listen))
                            }
                        }
                    }
                }
            }
        }
    }

    func testTheLibraryDJsAndStationsNeverRequireConsent() {
        everyCombination { surface, kind, shape, output, companion, listen, result in
            guard surface == .djLocalLibrary || surface == .djMultiGenre || kind == .station else { return }
            if case .requiresConsent = result {
                XCTFail("\(surface) \(kind) \(shape) \(output) \(companion) listen=\(listen) prompted")
            }
        }
    }

    func testCompanionOnIPhoneOrIPadNeverRequiresConsent() {
        everyCombination { surface, kind, shape, output, companion, listen, result in
            guard output == .companionDevice else { return }
            if case .requiresConsent = result { XCTFail("\(surface) \(kind) \(shape) \(companion) prompted") }
        }
    }

    func testOnAMusicAppOutputOnlyFullyProvenOwnershipPlaysWithoutConsent() {
        everyCombination { surface, kind, shape, output, companion, listen, result in
            guard output.isMusicApp, !listen, kind != .station,
                  ![.djLocalLibrary, .djMultiGenre, .djCatalogue].contains(surface), shape != .empty else { return }
            XCTAssertEqual(result == .playExisting, shape == .allOwned,
                           "\(surface) \(kind) \(shape) \(output) \(companion): \(result)")
        }
    }

    func testConsentCountsAddOnlyConfirmedAbsence() {
        everyCombination { _, _, shape, _, _, _, result in
            guard case .requiresConsent(let add, let owned, let unknown) = result else { return }
            let s = shape.summary
            XCTAssertEqual(add, s.absentCount)
            XCTAssertEqual(owned, s.ownedCount)
            XCTAssertEqual(unknown, s.cantCheckCount)
        }
    }

    /// Phase 2: listening on this Mac is planned only when asked for, only on
    /// a MusicTUI output, only with the paid Companion or its trial, never
    /// for the catalogue DJ (D-B3) or a station, and it never asks to add.
    func testMacListeningIsPlannedOnlyWhenAskedAndPaid() {
        everyCombination { surface, kind, shape, output, companion, listen, result in
            let label = "\(surface) \(kind) \(shape) \(output) \(companion) \(listen)"
            guard output.isMusicApp else { XCTAssertNotEqual(result, .listenOnMac, label); return }
            XCTAssertNotEqual(result, .playCompanion, label)
            guard listen else { XCTAssertNotEqual(result, .listenOnMac, label); return }
            if case .requiresConsent = result { XCTFail("listening asked to add: \(label)") }
            let paid = companion == .paid || companion == .trial
            XCTAssertEqual(result == .listenOnMac, paid && surface != .djCatalogue && kind != .station, label)
        }
    }
}
