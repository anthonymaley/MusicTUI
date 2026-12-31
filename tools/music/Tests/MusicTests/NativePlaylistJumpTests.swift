// tools/music/Tests/MusicTests/NativePlaylistJumpTests.swift
import XCTest
@testable import music

final class NativePlaylistJumpTests: XCTestCase {

    // MARK: - Helpers

    private func makeState(
        playerState: String = "playing",
        shuffleEnabled: Bool? = false,
        playlistID: String = "AABBCCDDEEFF0011",
        playlistName: String = "__discover__ 11111111-2222-3333-4444-555555555555 — GTA 6 Soundtrack",
        currentIndex: Int? = 1,
        currentTrackID: String = "0000000000000001",
        totalTracks: Int = 10,
        targetTitle: String = "Love Is a Long Road",
        targetArtist: String = "Tom Petty",
        targetTrackID: String = "0000000000000004"
    ) -> NativePlaylistState {
        NativePlaylistState(
            playerState: playerState,
            shuffleEnabled: shuffleEnabled,
            playlistID: playlistID,
            playlistName: playlistName,
            currentIndex: currentIndex,
            currentTrackID: currentTrackID,
            totalTracks: totalTracks,
            targetTitle: targetTitle,
            targetArtist: targetArtist,
            targetTrackID: targetTrackID
        )
    }

    private final class FakeNativePlayer {
        var state: NativePlaylistState?
        var mainLibraryID: String? = nil
        var polls: [NativePlaylistStepPoll?] = []
        var commands: [String] = []
        var timeoutsSeen: [(String, TimeInterval)] = []
        var guardsSeen: [(String, NativePlaylistCommandGuard)] = []
        var progressMessages: [String] = []
        var nowSeconds: TimeInterval = 1_000.0
        var readCost: TimeInterval = 0
        var commandCost: TimeInterval = 0
        var pollCost: TimeInterval = 0
        var cancelled = false
        var cancelAfterCommandCount: Int? = nil
        var onCommand: ((String) -> Void)? = nil
        var onPoll: (() -> Void)? = nil
        var pauseOutcomes: [NativePlaylistCommandOutcome] = []
        var nextOutcomes: [NativePlaylistCommandOutcome] = []
        var prevOutcomes: [NativePlaylistCommandOutcome] = []
        var playOutcomes: [NativePlaylistCommandOutcome] = []
        var restartOutcomes: [NativePlaylistCommandOutcome] = []
        var onSleep: ((TimeInterval) -> Void)? = nil
        var perCallTimeout: TimeInterval = 5.0
        var pauseSettleBound: TimeInterval = 1.0
        var landingBound: TimeInterval = 1.0
        var confirmBound: TimeInterval = 0.75
        var totalJumpBound: TimeInterval = 12.0
        var pollCadence: TimeInterval = 0.25

        private func take(_ list: inout [NativePlaylistCommandOutcome]) -> NativePlaylistCommandOutcome {
            list.isEmpty ? .ok : list.removeFirst()
        }

        private func record(_ name: String, _ g: NativePlaylistCommandGuard, _ timeout: TimeInterval) {
            commands.append(name)
            timeoutsSeen.append((name, timeout))
            guardsSeen.append((name, g))
            nowSeconds += commandCost
            onCommand?(name)
            if let limit = cancelAfterCommandCount, commands.count >= limit {
                cancelled = true
            }
        }

        func seams() -> NativePlaylistJumpSeams {
            NativePlaylistJumpSeams(
                readState: { _, timeout in
                    self.commands.append("readState")
                    self.timeoutsSeen.append(("readState", timeout))
                    self.nowSeconds += self.readCost
                    return self.state
                },
                pollStep: { timeout in
                    self.commands.append("poll")
                    self.timeoutsSeen.append(("poll", timeout))
                    self.nowSeconds += self.pollCost
                    self.onPoll?()
                    if !self.polls.isEmpty {
                        return self.polls.removeFirst()
                    }
                    return nil
                },
                readMainLibraryID: { self.mainLibraryID },
                pause: { g, timeout in
                    self.record("pause", g, timeout)
                    return self.take(&self.pauseOutcomes)
                },
                nextTrack: { g, timeout in
                    self.record("next", g, timeout)
                    return self.take(&self.nextOutcomes)
                },
                previousTrack: { g, timeout in
                    self.record("prev", g, timeout)
                    return self.take(&self.prevOutcomes)
                },
                play: { g, timeout in
                    self.record("play", g, timeout)
                    return self.take(&self.playOutcomes)
                },
                restartAndPlay: { g, timeout in
                    self.record("restartAndPlay", g, timeout)
                    return self.take(&self.restartOutcomes)
                },
                now: { self.nowSeconds },
                sleep: { dt in
                    self.nowSeconds += dt
                    self.onSleep?(dt)
                },
                onProgress: { self.progressMessages.append($0) },
                isCancelled: { self.cancelled },
                perCallTimeout: perCallTimeout,
                pauseSettleBound: pauseSettleBound,
                landingBound: landingBound,
                confirmBound: confirmBound,
                totalJumpBound: totalJumpBound,
                pollCadence: pollCadence
            )
        }
    }

    // MARK: - Parsers

    func testParseContextQueueExtractsPlaylistIDAndStaysBackwardCompatible() {
        let fs = String(asFieldSep)
        let withID = "GTA 6 Soundtrack\n2\n10\n1\(fs)aabbccddeeff0011\n1\(fs)Song A\(fs)Artist A\n2\(fs)Song B\(fs)Artist B"
        let q1 = parseContextQueue(withID)
        XCTAssertEqual(q1.name, "GTA 6 Soundtrack")
        XCTAssertEqual(q1.playlistID, "AABBCCDDEEFF0011")
        XCTAssertEqual(q1.tracks.count, 2)

        let legacy = "GTA 6 Soundtrack\n2\n10\n1\n1\(fs)Song A\(fs)Artist A"
        let q2 = parseContextQueue(legacy)
        XCTAssertNil(q2.playlistID)
        XCTAssertEqual(q2.tracks.count, 1)

        let missing = "GTA 6 Soundtrack\n2\n10\n1\(fs)missing value\n1\(fs)Song A\(fs)Artist A"
        XCTAssertNil(parseContextQueue(missing).playlistID)
    }

    func testParseNativePlaylistStateHandlesRichTitlesAndMissingValues() {
        let sep = "\u{1E}"
        let raw = [
            "playing",
            "false",
            "aabbccddeeff0011",
            "  __discover__ abc — GTA 6 Soundtrack  ",
            "2",
            "missing value",
            "12",
            "Song | \"Quoted\", Part 1",
            "Artist & Co.",
            "0000000000000005\n"
        ].joined(separator: sep)

        let parsed = parseNativePlaylistState(raw)
        XCTAssertEqual(parsed, NativePlaylistState(
            playerState: "playing",
            shuffleEnabled: false,
            playlistID: "AABBCCDDEEFF0011",
            playlistName: "__discover__ abc — GTA 6 Soundtrack",
            currentIndex: 2,
            currentTrackID: "",
            totalTracks: 12,
            targetTitle: "Song | \"Quoted\", Part 1",
            targetArtist: "Artist & Co.",
            targetTrackID: "0000000000000005"
        ))
        XCTAssertNil(parseNativePlaylistState("too\u{1E}few"))
        XCTAssertNil(parseNativePlaylistState(nil))
    }

    func testParseNativePlaylistStepPollAndCommandOutcome() {
        let raw = ["PAUSED", "aabb001122334455", " GTA 6 Soundtrack ", "4", "missing value\n"]
            .joined(separator: "\u{1E}")
        let parsed = parseNativePlaylistStepPoll(raw)
        XCTAssertEqual(parsed, NativePlaylistStepPoll(
            playerState: "paused",
            playlistID: "AABB001122334455",
            playlistName: "GTA 6 Soundtrack",
            currentIndex: 4,
            currentTrackID: ""
        ))
        XCTAssertNil(parseNativePlaylistStepPoll("bad"))
        XCTAssertNil(parseNativePlaylistStepPoll(nil))

        XCTAssertEqual(parseNativePlaylistCommandOutcome("ok\n"), .ok)
        XCTAssertEqual(parseNativePlaylistCommandOutcome("foreign"), .foreign)
        XCTAssertEqual(parseNativePlaylistCommandOutcome("shuffle"), .shuffleOn)
        XCTAssertEqual(parseNativePlaylistCommandOutcome("wrongstate"), .wrongState)
        XCTAssertEqual(parseNativePlaylistCommandOutcome("wrongtrack"), .wrongTrack)
        XCTAssertEqual(parseNativePlaylistCommandOutcome("failed"), .failed)
        XCTAssertEqual(parseNativePlaylistCommandOutcome(nil), .failed)
    }

    // MARK: - Landing & Confirmation Classifiers

    func testLandingClassifierDistinguishesSettlingVsSteppingAndForeign() {
        let playingPoll = NativePlaylistStepPoll(
            playerState: "playing", playlistID: "AA", playlistName: "P",
            currentIndex: 1, currentTrackID: "T1"
        )
        XCTAssertEqual(
            classifyNativePlaylistLanding(
                poll: playingPoll, expectedPlaylistID: "AA", expectedPlaylistName: "P",
                expectedIndex: 1, previousIndex: 1, expectedTrackID: "T1", previousTrackID: "T1",
                settling: true
            ),
            .notYet
        )
        XCTAssertEqual(
            classifyNativePlaylistLanding(
                poll: playingPoll, expectedPlaylistID: "AA", expectedPlaylistName: "P",
                expectedIndex: 2, previousIndex: 1, expectedTrackID: "T2", previousTrackID: "T1",
                settling: false
            ),
            .wrongState
        )

        let foreignPoll = NativePlaylistStepPoll(
            playerState: "paused", playlistID: "BB", playlistName: "Library",
            currentIndex: 2, currentTrackID: "T2"
        )
        XCTAssertEqual(
            classifyNativePlaylistLanding(
                poll: foreignPoll, expectedPlaylistID: "AA", expectedPlaylistName: "P",
                expectedIndex: 2, previousIndex: 1, expectedTrackID: "T2", previousTrackID: "T1",
                settling: false
            ),
            .foreign
        )

        // Unreadable index with KNOWN DISTINCT track IDs falls back to track persistent ID.
        let idOnlyPoll = NativePlaylistStepPoll(
            playerState: "paused", playlistID: "AA", playlistName: "P",
            currentIndex: nil, currentTrackID: "T2"
        )
        XCTAssertEqual(
            classifyNativePlaylistLanding(
                poll: idOnlyPoll, expectedPlaylistID: "AA", expectedPlaylistName: "P",
                expectedIndex: 2, previousIndex: 1, expectedTrackID: "T2", previousTrackID: "T1",
                settling: false
            ),
            .landed
        )

        // Matching index with wrong track ID rejects.
        let wrongIDPoll = NativePlaylistStepPoll(
            playerState: "paused", playlistID: "AA", playlistName: "P",
            currentIndex: 2, currentTrackID: "T9"
        )
        XCTAssertEqual(
            classifyNativePlaylistLanding(
                poll: wrongIDPoll, expectedPlaylistID: "AA", expectedPlaylistName: "P",
                expectedIndex: 2, previousIndex: 1, expectedTrackID: "T2", previousTrackID: "T1",
                settling: false
            ),
            .wrongTrack
        )
    }

    /// Codex I2 & Optional: Adjacent duplicate entries (or unreadable previousTrackID)
    /// must NOT classify as landed when the index is unreadable.
    func testAdjacentDuplicateOrUnreadablePreviousIDDoesNotFalseLandWhenIndexUnreadable() {
        let duplicateIDPoll = NativePlaylistStepPoll(
            playerState: "paused", playlistID: "AA", playlistName: "P",
            currentIndex: nil, currentTrackID: "SAME_ID"
        )
        XCTAssertEqual(
            classifyNativePlaylistLanding(
                poll: duplicateIDPoll, expectedPlaylistID: "AA", expectedPlaylistName: "P",
                expectedIndex: 2, previousIndex: 1, expectedTrackID: "SAME_ID", previousTrackID: "SAME_ID",
                settling: false
            ),
            .notYet
        )
        XCTAssertEqual(
            classifyNativePlaylistLanding(
                poll: duplicateIDPoll, expectedPlaylistID: "AA", expectedPlaylistName: "P",
                expectedIndex: 2, previousIndex: 1, expectedTrackID: "SAME_ID", previousTrackID: "",
                settling: false
            ),
            .notYet,
            "unreadable previousTrackID cannot rule out duplicate occurrence without a readable index"
        )
        let indexedDuplicatePoll = NativePlaylistStepPoll(
            playerState: "paused", playlistID: "AA", playlistName: "P",
            currentIndex: 2, currentTrackID: "SAME_ID"
        )
        XCTAssertEqual(
            classifyNativePlaylistLanding(
                poll: indexedDuplicatePoll, expectedPlaylistID: "AA", expectedPlaylistName: "P",
                expectedIndex: 2, previousIndex: 1, expectedTrackID: "SAME_ID", previousTrackID: "SAME_ID",
                settling: false
            ),
            .landed
        )
    }

    // MARK: - Jump Coordinator Core

    func testForwardJumpInDiscoverAlbumPausesStepsPollsAndConfirmsPlay() {
        let player = FakeNativePlayer()
        let rawName = "__discover__ 11111111-2222-3333-4444-555555555555 — GTA 6 Soundtrack"
        let pid = "AABBCCDDEEFF0011"
        player.state = makeState(
            playerState: "playing", shuffleEnabled: false, playlistID: pid,
            playlistName: rawName, currentIndex: 1, currentTrackID: "T1",
            totalTracks: 10, targetTitle: "Love Is a Long Road", targetArtist: "Tom Petty",
            targetTrackID: "T4"
        )
        player.polls = [
            NativePlaylistStepPoll(playerState: "playing", playlistID: pid, playlistName: rawName, currentIndex: 1, currentTrackID: "T1"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: rawName, currentIndex: 1, currentTrackID: "T1"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: rawName, currentIndex: 2, currentTrackID: "T2"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: rawName, currentIndex: 2, currentTrackID: "T2"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: rawName, currentIndex: 3, currentTrackID: "T3"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: rawName, currentIndex: 4, currentTrackID: "T4"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: rawName, currentIndex: 4, currentTrackID: "T4"),
            NativePlaylistStepPoll(playerState: "playing", playlistID: pid, playlistName: rawName, currentIndex: 4, currentTrackID: "T4"),
        ]

        let result = jumpInNativeCurrentPlaylist(
            expectedPlaylistID: pid,
            expectedRawContext: rawName,
            displayContext: "GTA 6 Soundtrack",
            targetIndex: 4,
            expectedTitle: "Love Is a Long Road",
            expectedArtist: "Tom Petty",
            seams: player.seams()
        )

        XCTAssertEqual(result, .jumped)
        XCTAssertEqual(player.progressMessages, ["Jumping to 'Love Is a Long Road'\u{2026}"])
        XCTAssertEqual(
            player.commands.filter { $0 != "poll" && $0 != "readState" },
            ["pause", "next", "next", "next", "play"]
        )
        XCTAssertEqual(player.guardsSeen.last?.0, "play")
        XCTAssertEqual(player.guardsSeen.last?.1, NativePlaylistCommandGuard(
            playlistID: pid, playlistName: rawName, expectedIndex: 4, expectedTrackID: "T4"
        ))
    }

    func testBackwardJumpWhileAlreadyPausedSkipsPauseAndUsesPreviousTrack() {
        let player = FakeNativePlayer()
        let pid = "1122334455667788"
        player.state = makeState(
            playerState: "paused", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 5, currentTrackID: "T5",
            totalTracks: 10, targetTitle: "Track 3", targetArtist: "Artist 3",
            targetTrackID: "T3"
        )
        player.polls = [
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 4, currentTrackID: "T4"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 3, currentTrackID: "T3"),
            NativePlaylistStepPoll(playerState: "playing", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 3, currentTrackID: "T3"),
        ]

        let result = jumpInNativeCurrentPlaylist(
            expectedPlaylistID: pid,
            expectedRawContext: "GTA 6 Soundtrack",
            displayContext: "GTA 6 Soundtrack",
            targetIndex: 3,
            expectedTitle: "Track 3",
            expectedArtist: "Artist 3",
            seams: player.seams()
        )

        XCTAssertEqual(result, .jumped)
        XCTAssertEqual(
            player.commands.filter { $0 != "poll" && $0 != "readState" },
            ["prev", "prev", "play"]
        )
    }

    func testSameTrackRestartWorksAndConfirmsEvenWithShuffleOn() {
        let player = FakeNativePlayer()
        let pid = "1122334455667788"
        player.state = makeState(
            playerState: "playing", shuffleEnabled: true, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 3, currentTrackID: "T3",
            totalTracks: 10, targetTitle: "Track 3", targetArtist: "Artist 3",
            targetTrackID: "T3"
        )
        player.polls = [
            NativePlaylistStepPoll(playerState: "playing", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 3, currentTrackID: "T3"),
        ]

        let result = jumpInNativeCurrentPlaylist(
            expectedPlaylistID: pid,
            expectedRawContext: "GTA 6 Soundtrack",
            displayContext: "GTA 6 Soundtrack",
            targetIndex: 3,
            expectedTitle: "Track 3",
            expectedArtist: "Artist 3",
            seams: player.seams()
        )

        XCTAssertEqual(result, .jumped)
        XCTAssertEqual(player.commands, ["readState", "restartAndPlay", "poll"])
    }

    func testShuffleEnabledRefusesWithoutTouchingTransport() {
        let player = FakeNativePlayer()
        let pid = "1122334455667788"
        player.state = makeState(
            playerState: "playing", shuffleEnabled: true, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1",
            totalTracks: 10, targetTitle: "Track 4", targetArtist: "Artist 4",
            targetTrackID: "T4"
        )

        let result = jumpInNativeCurrentPlaylist(
            expectedPlaylistID: pid,
            expectedRawContext: "GTA 6 Soundtrack",
            displayContext: "GTA 6 Soundtrack",
            targetIndex: 4,
            expectedTitle: "Track 4",
            expectedArtist: "Artist 4",
            seams: player.seams()
        )

        XCTAssertEqual(result, .refused("Turn off Shuffle (s) to jump to a track in 'GTA 6 Soundtrack'."))
        XCTAssertEqual(player.commands, ["readState"])
    }

    func testInconsistentInitialCurrentIndexGreaterThanTotalRefusesWithZeroMutations() {
        let player = FakeNativePlayer()
        let pid = "1122334455667788"
        player.state = makeState(
            playerState: "playing", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 12, currentTrackID: "T12",
            totalTracks: 10, targetTitle: "Track 4", targetArtist: "Artist 4",
            targetTrackID: "T4"
        )

        let result = jumpInNativeCurrentPlaylist(
            expectedPlaylistID: pid,
            expectedRawContext: "GTA 6 Soundtrack",
            displayContext: "GTA 6 Soundtrack",
            targetIndex: 4,
            expectedTitle: "Track 4",
            expectedArtist: "Artist 4",
            seams: player.seams()
        )

        XCTAssertEqual(result, .refused("Couldn't jump to 'Track 4' in 'GTA 6 Soundtrack'."))
        XCTAssertEqual(player.commands, ["readState"])
    }

    // MARK: - Codex B2: Pre-command Takeover & Shuffle Recheck Tests

    func testTakeoverImmediatelyBeforeNextStepAbortsWithoutCallingPlay() {
        let player = FakeNativePlayer()
        let pid = "1122334455667788"
        player.state = makeState(
            playerState: "paused", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1",
            totalTracks: 10, targetTitle: "Track 3", targetArtist: "Artist 3",
            targetTrackID: "T3"
        )
        player.polls = [
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
        ]
        player.nextOutcomes = [.ok, .foreign]

        let result = jumpInNativeCurrentPlaylist(
            expectedPlaylistID: pid,
            expectedRawContext: "GTA 6 Soundtrack",
            displayContext: "GTA 6 Soundtrack",
            targetIndex: 3,
            expectedTitle: "Track 3",
            expectedArtist: "Artist 3",
            seams: player.seams()
        )

        XCTAssertEqual(result, .refused("'GTA 6 Soundtrack' is no longer playing."))
        XCTAssertFalse(player.commands.contains("play"))
    }

    func testShuffleEnabledExternallyBeforeNextStepRefusesCleanly() {
        let player = FakeNativePlayer()
        let pid = "1122334455667788"
        player.state = makeState(
            playerState: "paused", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1",
            totalTracks: 10, targetTitle: "Track 2", targetArtist: "Artist 2",
            targetTrackID: "T2"
        )
        player.nextOutcomes = [.shuffleOn]

        let result = jumpInNativeCurrentPlaylist(
            expectedPlaylistID: pid,
            expectedRawContext: "GTA 6 Soundtrack",
            displayContext: "GTA 6 Soundtrack",
            targetIndex: 2,
            expectedTitle: "Track 2",
            expectedArtist: "Artist 2",
            seams: player.seams()
        )

        XCTAssertEqual(result, .refused("Turn off Shuffle (s) to jump to a track in 'GTA 6 Soundtrack'."))
        XCTAssertFalse(player.commands.contains("play"))
    }

    func testFirstStepFailureAfterSuccessfulPauseReportsPlaybackPaused() {
        let player = FakeNativePlayer()
        let pid = "1122334455667788"
        player.state = makeState(
            playerState: "playing", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1",
            totalTracks: 10, targetTitle: "Track 2", targetArtist: "Artist 2",
            targetTrackID: "T2"
        )
        player.polls = [
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1"),
        ]
        player.nextOutcomes = [.failed]

        let result = jumpInNativeCurrentPlaylist(
            expectedPlaylistID: pid,
            expectedRawContext: "GTA 6 Soundtrack",
            displayContext: "GTA 6 Soundtrack",
            targetIndex: 2,
            expectedTitle: "Track 2",
            expectedArtist: "Artist 2",
            seams: player.seams()
        )

        XCTAssertEqual(result, .refused("Couldn't jump to 'Track 2' in 'GTA 6 Soundtrack' (playback paused)."))
    }

    func testTakeoverImmediatelyBeforeFinalPlayAbortsWithoutConfirming() {
        let player = FakeNativePlayer()
        let pid = "1122334455667788"
        player.state = makeState(
            playerState: "paused", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1",
            totalTracks: 10, targetTitle: "Track 2", targetArtist: "Artist 2",
            targetTrackID: "T2"
        )
        player.polls = [
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
        ]
        player.playOutcomes = [.foreign]

        let result = jumpInNativeCurrentPlaylist(
            expectedPlaylistID: pid,
            expectedRawContext: "GTA 6 Soundtrack",
            displayContext: "GTA 6 Soundtrack",
            targetIndex: 2,
            expectedTitle: "Track 2",
            expectedArtist: "Artist 2",
            seams: player.seams()
        )

        XCTAssertEqual(result, .refused("'GTA 6 Soundtrack' is no longer playing."))
    }

    func testTakeoverImmediatelyBeforeSameTrackRestartRefuses() {
        let player = FakeNativePlayer()
        let pid = "1122334455667788"
        player.state = makeState(
            playerState: "playing", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 3, currentTrackID: "T3",
            totalTracks: 10, targetTitle: "Track 3", targetArtist: "Artist 3",
            targetTrackID: "T3"
        )
        player.restartOutcomes = [.foreign]

        let result = jumpInNativeCurrentPlaylist(
            expectedPlaylistID: pid,
            expectedRawContext: "GTA 6 Soundtrack",
            displayContext: "GTA 6 Soundtrack",
            targetIndex: 3,
            expectedTitle: "Track 3",
            expectedArtist: "Artist 3",
            seams: player.seams()
        )

        XCTAssertEqual(result, .refused("'GTA 6 Soundtrack' is no longer playing."))
    }

    // MARK: - Codex I1: Play Confirmation, Failed Seek & Monotonic Budget Clamping

    func testPlayAcceptedButMusicStaysPausedRefusesInsteadOfClaimingJumped() {
        let player = FakeNativePlayer()
        let pid = "1122334455667788"
        player.state = makeState(
            playerState: "paused", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1",
            totalTracks: 10, targetTitle: "Track 2", targetArtist: "Artist 2",
            targetTrackID: "T2"
        )
        player.polls = [
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
        ]

        let result = jumpInNativeCurrentPlaylist(
            expectedPlaylistID: pid,
            expectedRawContext: "GTA 6 Soundtrack",
            displayContext: "GTA 6 Soundtrack",
            targetIndex: 2,
            expectedTitle: "Track 2",
            expectedArtist: "Artist 2",
            seams: player.seams()
        )

        XCTAssertEqual(result, .refused("Couldn't confirm 'Track 2' started playing."))
    }

    func testSameTrackRestartSeekFailureRefusesWithoutClaimingJumped() {
        let player = FakeNativePlayer()
        let pid = "1122334455667788"
        player.state = makeState(
            playerState: "playing", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 3, currentTrackID: "T3",
            totalTracks: 10, targetTitle: "Track 3", targetArtist: "Artist 3",
            targetTrackID: "T3"
        )
        player.restartOutcomes = [.failed]

        let result = jumpInNativeCurrentPlaylist(
            expectedPlaylistID: pid,
            expectedRawContext: "GTA 6 Soundtrack",
            displayContext: "GTA 6 Soundtrack",
            targetIndex: 3,
            expectedTitle: "Track 3",
            expectedArtist: "Artist 3",
            seams: player.seams()
        )

        XCTAssertEqual(result, .refused("Couldn't restart 'Track 3'."))
    }

    func testPlayConfirmWrongFinalTrackRefuses() {
        let player = FakeNativePlayer()
        let pid = "1122334455667788"
        player.state = makeState(
            playerState: "paused", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1",
            totalTracks: 10, targetTitle: "Track 2", targetArtist: "Artist 2",
            targetTrackID: "T2"
        )
        player.polls = [
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
            NativePlaylistStepPoll(playerState: "playing", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 9, currentTrackID: "T9"),
        ]

        let result = jumpInNativeCurrentPlaylist(
            expectedPlaylistID: pid,
            expectedRawContext: "GTA 6 Soundtrack",
            displayContext: "GTA 6 Soundtrack",
            targetIndex: 2,
            expectedTitle: "Track 2",
            expectedArtist: "Artist 2",
            seams: player.seams()
        )

        XCTAssertEqual(result, .refused("Couldn't confirm 'Track 2' playing in 'GTA 6 Soundtrack'."))
    }

    /// Codex Round 2 I1: Time consumed INSIDE blocking read/command/poll calls
    /// shrinks the remaining timeout passed to subsequent calls, and a poll that
    /// finishes after the deadline is rejected even if its payload looks landed.
    func testBlockingCallsConsumeMonotonicBudgetAndRejectLatePoll() {
        let player = FakeNativePlayer()
        let pid = "1122334455667788"
        player.totalJumpBound = 2.0
        player.landingBound = 2.0
        player.perCallTimeout = 5.0
        player.readCost = 0.6      // 1.4s left after readState
        player.commandCost = 0.8   // 0.6s left after nextTrack
        player.pollCost = 0.7      // poll returns at 2.1s (> 2.0s deadline!)
        player.state = makeState(
            playerState: "paused", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1",
            totalTracks: 5, targetTitle: "Track 2", targetArtist: "Artist 2",
            targetTrackID: "T2"
        )
        // Poll would look landed, EXCEPT it finished 0.1s past the aggregate deadline.
        player.polls = [
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
        ]

        let result = jumpInNativeCurrentPlaylist(
            expectedPlaylistID: pid,
            expectedRawContext: "GTA 6 Soundtrack",
            displayContext: "GTA 6 Soundtrack",
            targetIndex: 2,
            expectedTitle: "Track 2",
            expectedArtist: "Artist 2",
            seams: player.seams()
        )

        XCTAssertEqual(result, .refused("Timed out jumping to 'Track 2' in 'GTA 6 Soundtrack' (playback paused)."))
        XCTAssertFalse(player.commands.contains("play"), "late poll after deadline must never trigger play")
        // Verify clamped budgets decreased strictly across readState -> next -> poll.
        XCTAssertEqual(player.timeoutsSeen.map(\.0), ["readState", "next", "poll"])
        XCTAssertEqual(player.timeoutsSeen[0].1, 2.0, accuracy: 0.01)
        XCTAssertEqual(player.timeoutsSeen[1].1, 1.4, accuracy: 0.01)
        XCTAssertEqual(player.timeoutsSeen[2].1, 0.6, accuracy: 0.01)
    }

    func testSameTrackRestartRespectsOverallDeadlineAfterSlowInitialRead() {
        let player = FakeNativePlayer()
        let pid = "1122334455667788"
        player.totalJumpBound = 1.0
        player.readCost = 1.2 // initial read already exhausted totalJumpBound
        player.state = makeState(
            playerState: "playing", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 3, currentTrackID: "T3",
            totalTracks: 5, targetTitle: "Track 3", targetArtist: "Artist 3",
            targetTrackID: "T3"
        )

        let result = jumpInNativeCurrentPlaylist(
            expectedPlaylistID: pid,
            expectedRawContext: "GTA 6 Soundtrack",
            displayContext: "GTA 6 Soundtrack",
            targetIndex: 3,
            expectedTitle: "Track 3",
            expectedArtist: "Artist 3",
            seams: player.seams()
        )

        XCTAssertEqual(result, .refused("Timed out restarting 'Track 3'."))
        XCTAssertEqual(player.commands, ["readState"], "expired deadline must not issue restartAndPlay")
    }

    // MARK: - Codex I3: Aggregate Deadline & Cancellation Tests

    func testAggregateTotalJumpBoundStopsSlowMultiStepJumpWithPausedNote() {
        let player = FakeNativePlayer()
        let pid = "1122334455667788"
        player.landingBound = 2.0
        player.totalJumpBound = 1.0
        player.pollCadence = 0.25
        player.state = makeState(
            playerState: "paused", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1",
            totalTracks: 10, targetTitle: "Track 5", targetArtist: "Artist 5",
            targetTrackID: "T5"
        )
        player.polls = [
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
        ]

        let result = jumpInNativeCurrentPlaylist(
            expectedPlaylistID: pid,
            expectedRawContext: "GTA 6 Soundtrack",
            displayContext: "GTA 6 Soundtrack",
            targetIndex: 5,
            expectedTitle: "Track 5",
            expectedArtist: "Artist 5",
            seams: player.seams()
        )

        XCTAssertEqual(result, .refused("Timed out jumping to 'Track 5' in 'GTA 6 Soundtrack' (playback paused)."))
        XCTAssertFalse(player.commands.contains("play"))
        XCTAssertLessThanOrEqual(player.nowSeconds - 1_000.0, 1.01)
    }

    func testCancellationStopsInFlightMultiStepJumpWithoutCallingPlay() {
        let player = FakeNativePlayer()
        let pid = "1122334455667788"
        player.cancelAfterCommandCount = 2
        player.state = makeState(
            playerState: "paused", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1",
            totalTracks: 10, targetTitle: "Track 5", targetArtist: "Artist 5",
            targetTrackID: "T5"
        )
        player.polls = [
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
        ]

        let result = jumpInNativeCurrentPlaylist(
            expectedPlaylistID: pid,
            expectedRawContext: "GTA 6 Soundtrack",
            displayContext: "GTA 6 Soundtrack",
            targetIndex: 5,
            expectedTitle: "Track 5",
            expectedArtist: "Artist 5",
            seams: player.seams()
        )

        XCTAssertEqual(result, .cancelled(.pausedMidJump))
        XCTAssertFalse(player.commands.contains("play"))
    }

    func testForeignPlaylistTakeoverMidStepAbortsWithoutCallingPlay() {
        let player = FakeNativePlayer()
        let pid = "1122334455667788"
        player.state = makeState(
            playerState: "paused", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1",
            totalTracks: 10, targetTitle: "Track 3", targetArtist: "Artist 3",
            targetTrackID: "T3"
        )
        player.polls = [
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: "9999999999999999", playlistName: "Library", currentIndex: 3, currentTrackID: "X3"),
        ]

        let result = jumpInNativeCurrentPlaylist(
            expectedPlaylistID: pid,
            expectedRawContext: "GTA 6 Soundtrack",
            displayContext: "GTA 6 Soundtrack",
            targetIndex: 3,
            expectedTitle: "Track 3",
            expectedArtist: "Artist 3",
            seams: player.seams()
        )

        XCTAssertEqual(result, .refused("'GTA 6 Soundtrack' is no longer playing."))
        XCTAssertFalse(player.commands.contains("play"))
    }

    func testTrackListMismatchRefusesCleanly() {
        let player = FakeNativePlayer()
        let pid = "1122334455667788"
        player.state = makeState(
            playerState: "playing", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1",
            totalTracks: 10, targetTitle: "Different Song", targetArtist: "Other Artist",
            targetTrackID: "T4"
        )

        let result = jumpInNativeCurrentPlaylist(
            expectedPlaylistID: pid,
            expectedRawContext: "GTA 6 Soundtrack",
            displayContext: "GTA 6 Soundtrack",
            targetIndex: 4,
            expectedTitle: "Love Is a Long Road",
            expectedArtist: "Tom Petty",
            seams: player.seams()
        )

        XCTAssertEqual(result, .refused("Track list changed — wait a moment and try again."))
        XCTAssertEqual(player.commands, ["readState"])
    }

    func testLibraryAlbumReturnsNotInCurrentPlaylistWithZeroMutations() {
        let player = FakeNativePlayer()
        player.state = makeState(
            playerState: "playing", shuffleEnabled: false, playlistID: "9999999999999999",
            playlistName: "Library", currentIndex: 1, currentTrackID: "L1",
            totalTracks: 500, targetTitle: "Weird Fishes", targetArtist: "Radiohead",
            targetTrackID: "L4"
        )

        let result = jumpInNativeCurrentPlaylist(
            expectedPlaylistID: nil,
            expectedRawContext: "In Rainbows",
            displayContext: "In Rainbows",
            targetIndex: 4,
            expectedTitle: "Weird Fishes",
            expectedArtist: "Radiohead",
            seams: player.seams()
        )

        XCTAssertEqual(result, .notInCurrentPlaylist)
        XCTAssertEqual(player.commands, ["readState"])
    }

    func testLibraryNameFallbackWhenMainIdentityUnavailableRefusesEvenWithCurrentID() {
        let player = FakeNativePlayer()
        player.mainLibraryID = nil
        player.state = makeState(
            playerState: "playing", shuffleEnabled: false, playlistID: "LIBRARYPID",
            playlistName: "Library", currentIndex: 1, currentTrackID: "L1",
            totalTracks: 2, targetTitle: "Track 2", targetArtist: "Artist 2",
            targetTrackID: "L2"
        )

        let result = jumpInNativeCurrentPlaylist(
            expectedPlaylistID: nil,
            expectedRawContext: "Library",
            displayContext: "Library",
            targetIndex: 2,
            expectedTitle: "Track 2",
            expectedArtist: "Artist 2",
            seams: player.seams()
        )

        XCTAssertEqual(result, .notInCurrentPlaylist)
        XCTAssertEqual(player.commands, ["readState"],
                       "an identity read failure must not turn the main library into a name-matched playlist jump")
    }

    func testOrdinaryPlaylistNamedLibraryRemainsJumpableWhenIdentityIsKnown() {
        let player = FakeNativePlayer()
        player.mainLibraryID = "MAINLIBRARYPID"
        player.state = makeState(
            playerState: "paused", shuffleEnabled: false, playlistID: "USERPLAYLISTPID",
            playlistName: "Library", currentIndex: 1, currentTrackID: "T1",
            totalTracks: 1, targetTitle: "Only Song", targetArtist: "Artist",
            targetTrackID: "T1"
        )
        player.polls = [
            NativePlaylistStepPoll(playerState: "playing", playlistID: "USERPLAYLISTPID",
                                   playlistName: "Library", currentIndex: 1, currentTrackID: "T1"),
        ]

        let result = jumpInNativeCurrentPlaylist(
            expectedPlaylistID: nil,
            expectedRawContext: "Library",
            displayContext: "Library",
            targetIndex: 1,
            expectedTitle: "Only Song",
            expectedArtist: "Artist",
            seams: player.seams()
        )

        XCTAssertEqual(result, .jumped)
        XCTAssertTrue(player.commands.contains("restartAndPlay"))
    }

    // MARK: - Watcher & Integrated Jump Lifecycle

    func testDiscoverCopyWatcherExposesWatchedHexesAndClearsOnEnd() {
        var readResult: DiscoverCopyPlayerRead? = DiscoverCopyPlayerRead(
            state: "playing", playlistID: "aabbccddeeff0011", trackID: "T1"
        )
        var now = Date(timeIntervalSince1970: 5_000)
        var ended: [String] = []
        let watcher = DiscoverCopyWatcher(seams: DiscoverCopyWatcher.Seams(
            read: { readResult },
            now: { now },
            enqueueEnd: { ended.append($0) }
        ))

        XCTAssertEqual(watcher.watchedHexes(), [])
        watcher.adopt(txn: "txn-1", hex: "aabbccddeeff0011")
        XCTAssertEqual(watcher.watchedHexes(), ["AABBCCDDEEFF0011"])

        watcher.tick()
        XCTAssertEqual(watcher.watchedHexes(), ["AABBCCDDEEFF0011"])
        XCTAssertEqual(ended, [])

        readResult = DiscoverCopyPlayerRead(state: "playing", playlistID: "9999999999999999", trackID: "X1")
        watcher.tick()
        now = now.addingTimeInterval(DiscoverCopyTiming.endEvidenceGap)
        watcher.tick()
        XCTAssertEqual(watcher.watchedHexes(), [])
        XCTAssertEqual(ended, ["txn-1"])
    }

    func testWatcherAcrossPauseStepUnreadableTickAndPlayNeverEndsWatchedCopy() {
        let pid = "AABBCCDDEEFF0011"
        var watcherNow = Date(timeIntervalSince1970: 10_000)
        var watcherReads: [DiscoverCopyPlayerRead?] = [
            DiscoverCopyPlayerRead(state: "paused", playlistID: pid, trackID: "T1"),
            nil,
            DiscoverCopyPlayerRead(state: "paused", playlistID: pid, trackID: "T2"),
            DiscoverCopyPlayerRead(state: "playing", playlistID: pid, trackID: "T3"),
        ]
        var ended: [String] = []
        let watcher = DiscoverCopyWatcher(seams: DiscoverCopyWatcher.Seams(
            read: { watcherReads.isEmpty ? nil : watcherReads.removeFirst() },
            now: { watcherNow },
            enqueueEnd: { ended.append($0) }
        ))
        watcher.adopt(txn: "txn-gta6", hex: pid)

        let player = FakeNativePlayer()
        player.state = makeState(
            playerState: "playing", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1",
            totalTracks: 5, targetTitle: "Track 3", targetArtist: "Artist 3", targetTrackID: "T3"
        )
        player.polls = [
            NativePlaylistStepPoll(playerState: "playing", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 3, currentTrackID: "T3"),
            NativePlaylistStepPoll(playerState: "playing", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 3, currentTrackID: "T3"),
        ]
        player.onSleep = { _ in
            watcherNow = watcherNow.addingTimeInterval(2.0)
            watcher.tick()
        }

        let result = jumpInNativeCurrentPlaylist(
            expectedPlaylistID: pid,
            expectedRawContext: "GTA 6 Soundtrack",
            displayContext: "GTA 6 Soundtrack",
            targetIndex: 3,
            expectedTitle: "Track 3",
            expectedArtist: "Artist 3",
            seams: player.seams()
        )
        watcherNow = watcherNow.addingTimeInterval(2.0)
        watcher.tick()

        XCTAssertEqual(result, .jumped)
        XCTAssertEqual(ended, [])
        XCTAssertEqual(watcher.watchedHexes(), [pid])
    }

    // MARK: - End-to-End NowPlayingScene Up Next Activation

    private final class StubAppleScriptRecorder {
        let scriptPath: String
        let logPath: String
        private let tempDir: URL

        init(responseShellBody: String) {
            tempDir = TestTemporaryFolder.url
                .appendingPathComponent("native-jump-stub-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            logPath = tempDir.appendingPathComponent("calls.log").path
            scriptPath = tempDir.appendingPathComponent("osascript-stub.sh").path
            let sh = """
            #!/bin/sh
            body="$2"
            printf '%s\n---END---\n' "$body" >> "\(logPath)"
            \(responseShellBody)
            """
            try? sh.write(toFile: scriptPath, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptPath)
        }

        deinit {
            try? FileManager.default.removeItem(at: tempDir)
        }

        var backend: AppleScriptBackend { AppleScriptBackend(executable: scriptPath) }

        var calls: [String] {
            guard let text = try? String(contentsOfFile: logPath, encoding: .utf8), !text.isEmpty else {
                return []
            }
            return text.components(separatedBy: "\n---END---\n").filter { !$0.isEmpty }
        }
    }

    private func makeSceneHarness(
        responseShellBody: String = "exit 1",
        watchedHexes: @escaping () -> Set<String> = { [] },
        nativePlayer: FakeNativePlayer
    ) -> (scene: NowPlayingScene, appQueue: AppQueueStore, status: StatusStore, actions: ActionRunner, recorder: StubAppleScriptRecorder) {
        let recorder = StubAppleScriptRecorder(responseShellBody: responseShellBody)
        let appQueue = AppQueueStore()
        let status = StatusStore()
        let actions = ActionRunner(status: status)
        let rig = LicenceRig(output: .musicApp, accepted: false)
        let routing = rig.coordinator()
        let scene = NowPlayingScene(
            backend: recorder.backend,
            appQueue: appQueue,
            status: status,
            actions: actions,
            routing: routing,
            bridgeCoverExtractor: { _, _ in nil },
            watchedDiscoverHexes: watchedHexes,
            nativePlaylistJump: nativePlayer.seams()
        )
        return (scene, appQueue, status, actions, recorder)
    }

    /// Extract the 1-based terminal row where `needle` was painted via `ESC[row;colH`.
    private func nativeJumpPaintedRow(containing needle: String, in ansi: String) -> Int? {
        var currentRow: Int?
        var i = ansi.startIndex
        var lineBuf = ""
        while i < ansi.endIndex {
            if ansi[i] == "\u{1B}" {
                let next = ansi.index(after: i)
                if next < ansi.endIndex, ansi[next] == "[" {
                    var j = ansi.index(after: next)
                    while j < ansi.endIndex, !(ansi[j] >= "@" && ansi[j] <= "~") {
                        j = ansi.index(after: j)
                    }
                    if j < ansi.endIndex {
                        let seq = String(ansi[ansi.index(after: next)...j])
                        if seq.hasSuffix("H") {
                            if let r = currentRow, lineBuf.contains(needle) { return r }
                            lineBuf = ""
                            let coords = seq.dropLast().split(separator: ";")
                            if let first = coords.first, let r = Int(first) {
                                currentRow = r
                            }
                        }
                        i = ansi.index(after: j)
                        continue
                    }
                }
            }
            lineBuf.append(ansi[i])
            i = ansi.index(after: i)
        }
        if let r = currentRow, lineBuf.contains(needle) { return r }
        return nil
    }

    private func pressUpNextRow(_ scene: NowPlayingScene, snapshot: NowPlayingSnapshot, downPresses: Int, actions: ActionRunner) {
        scene.tick(snapshot: snapshot)
        for _ in 0..<downPresses {
            _ = scene.handle(.down)
        }
        _ = scene.handle(.enter)
        actions.waitUntilIdle()
    }

    func testNowPlayingEnterOnDiscoverAlbumContainerJumpsWithoutLibraryError() {
        let rawName = "__discover__ 11111111-2222-3333-4444-555555555555 — GTA 6 Soundtrack"
        let pid = "AABBCCDDEEFF0011"
        let player = FakeNativePlayer()
        player.state = makeState(
            playerState: "playing", shuffleEnabled: false, playlistID: pid,
            playlistName: rawName, currentIndex: 1, currentTrackID: "T1",
            totalTracks: 3, targetTitle: "Love Is a Long Road", targetArtist: "Tom Petty",
            targetTrackID: "T3"
        )
        player.polls = [
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: rawName, currentIndex: 1, currentTrackID: "T1"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: rawName, currentIndex: 2, currentTrackID: "T2"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: rawName, currentIndex: 3, currentTrackID: "T3"),
            NativePlaylistStepPoll(playerState: "playing", playlistID: pid, playlistName: rawName, currentIndex: 3, currentTrackID: "T3"),
        ]
        let h = makeSceneHarness(watchedHexes: { [pid] }, nativePlayer: player)
        let np = NowPlayingState(track: "Track 1", artist: "Artist 1", album: "GTA 6 Soundtrack", duration: 200, position: 10, state: "playing")
        let snap = NowPlayingSnapshot(
            outcome: .active(np),
            history: [],
            surrounding: [
                TrackListEntry(index: 1, name: "Track 1", artist: "Artist 1", isCurrent: true, album: "GTA 6 Soundtrack"),
                TrackListEntry(index: 2, name: "Track 2", artist: "Artist 2", isCurrent: false, album: "GTA 6 Soundtrack"),
                TrackListEntry(index: 3, name: "Love Is a Long Road", artist: "Tom Petty", isCurrent: false, album: "GTA 6 Soundtrack"),
            ],
            contextName: rawName,
            contextPlaylistID: pid,
            appQueueProvenance: .native
        )

        pressUpNextRow(h.scene, snapshot: snap, downPresses: 2, actions: h.actions)

        XCTAssertFalse(h.recorder.calls.contains { $0.contains("playlist \"") || $0.contains("play item 1 of results") })
        XCTAssertFalse(h.appQueue.isActive)
        XCTAssertEqual(player.commands.filter { $0 != "poll" && $0 != "readState" }, ["pause", "next", "next", "play"])
        XCTAssertEqual(h.status.current()?.isError ?? false, false)
    }

    func testNowPlayingEnterOnWatchedDiscoverPlaylistCopyNeverCollapsesToAppQueue() {
        let pid = "CAFEBABE00112233"
        let player = FakeNativePlayer()
        player.state = makeState(
            playerState: "playing", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1",
            totalTracks: 2, targetTitle: "Love Is a Long Road", targetArtist: "Tom Petty",
            targetTrackID: "T2"
        )
        player.polls = [
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
            NativePlaylistStepPoll(playerState: "playing", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
        ]
        let h = makeSceneHarness(
            responseShellBody: "printf '1\\037Track 1\\037Artist 1\\037GTA 6\\n2\\037Love Is a Long Road\\037Tom Petty\\037GTA 6\\n'\nexit 0",
            watchedHexes: { [pid] },
            nativePlayer: player
        )
        let np = NowPlayingState(track: "Track 1", artist: "Artist 1", album: "GTA 6", duration: 180, position: 5, state: "playing")
        let snap = NowPlayingSnapshot(
            outcome: .active(np),
            history: [],
            surrounding: [
                TrackListEntry(index: 1, name: "Track 1", artist: "Artist 1", isCurrent: true, album: "GTA 6"),
                TrackListEntry(index: 2, name: "Love Is a Long Road", artist: "Tom Petty", isCurrent: false, album: "GTA 6"),
            ],
            contextName: "GTA 6 Soundtrack",
            contextPlaylistID: pid,
            appQueueProvenance: .native
        )

        pressUpNextRow(h.scene, snapshot: snap, downPresses: 1, actions: h.actions)

        XCTAssertFalse(h.recorder.calls.contains { $0.contains("playlist \"") || $0.contains("play item 1 of results") })
        XCTAssertFalse(h.appQueue.isActive)
        XCTAssertEqual(player.commands.filter { $0 != "poll" && $0 != "readState" }, ["pause", "next", "play"])
    }

    /// Codex B1: Up Next shows watched Discover playlist A, Music.app switches to
    /// watched Discover playlist B (with the SAME song at row 2) before Enter runs.
    func testWatchedPlaylistAToWatchedPlaylistBWithSameTrackRefusesWithoutMutatingB() {
        let pidA = "AAAAAAAAAAAAAAAA"
        let pidB = "BBBBBBBBBBBBBBBB"
        let player = FakeNativePlayer()
        player.state = makeState(
            playerState: "playing", shuffleEnabled: false, playlistID: pidB,
            playlistName: "Other Discover Mix", currentIndex: 1, currentTrackID: "B1",
            totalTracks: 2, targetTitle: "Love Is a Long Road", targetArtist: "Tom Petty",
            targetTrackID: "B2"
        )
        let h = makeSceneHarness(watchedHexes: { [pidA, pidB] }, nativePlayer: player)
        let np = NowPlayingState(track: "Track 1", artist: "Artist 1", album: "GTA 6", duration: 180, position: 5, state: "playing")
        let snap = NowPlayingSnapshot(
            outcome: .active(np),
            history: [],
            surrounding: [
                TrackListEntry(index: 1, name: "Track 1", artist: "Artist 1", isCurrent: true, album: "GTA 6"),
                TrackListEntry(index: 2, name: "Love Is a Long Road", artist: "Tom Petty", isCurrent: false, album: "GTA 6"),
            ],
            contextName: "GTA 6 Soundtrack",
            contextPlaylistID: pidA,
            appQueueProvenance: .native
        )

        pressUpNextRow(h.scene, snapshot: snap, downPresses: 1, actions: h.actions)

        XCTAssertEqual(player.commands, ["readState"])
        XCTAssertFalse(h.recorder.calls.contains { $0.contains("playlist \"") || $0.contains("play item 1 of results") })
        XCTAssertEqual(h.status.current()?.isError, true)
        XCTAssertEqual(h.status.current()?.text, "'GTA 6 Soundtrack' is no longer playing.")
    }

    /// Codex Round 2 B1: Watcher removes playlist A BETWEEN snapshot capture and
    /// queued jump execution while Music.app has switched to ordinary playlist B.
    /// Must STILL refuse with zero playlist fetches, zero library plays, and no AppQueue.
    func testWatchedPlaylistExpiredFromWatcherBeforeExecutionStillRefusesWithoutFallback() {
        let pidA = "AAAAAAAAAAAAAAAA"
        let pidOrdinary = "CCCCCCCCCCCCCCCC"
        var activeWatched: Set<String> = [pidA]
        let player = FakeNativePlayer()
        player.state = makeState(
            playerState: "playing", shuffleEnabled: false, playlistID: pidOrdinary,
            playlistName: "My Chill Mix", currentIndex: 1, currentTrackID: "C1",
            totalTracks: 5, targetTitle: "Some Song", targetArtist: "Some Artist",
            targetTrackID: "C2"
        )
        let h = makeSceneHarness(
            responseShellBody: "printf '1\\037Track 1\\037Artist 1\\037GTA 6\\n2\\037Love Is a Long Road\\037Tom Petty\\037GTA 6\\n'\nexit 0",
            watchedHexes: { activeWatched },
            nativePlayer: player
        )
        let np = NowPlayingState(track: "Track 1", artist: "Artist 1", album: "GTA 6", duration: 180, position: 5, state: "playing")
        let snap = NowPlayingSnapshot(
            outcome: .active(np),
            history: [],
            surrounding: [
                TrackListEntry(index: 1, name: "Track 1", artist: "Artist 1", isCurrent: true, album: "GTA 6"),
                TrackListEntry(index: 2, name: "Love Is a Long Road", artist: "Tom Petty", isCurrent: false, album: "GTA 6"),
            ],
            contextName: "GTA 6 Soundtrack",
            contextPlaylistID: pidA,
            appQueueProvenance: .native
        )

        // 1. Snapshot captured while A is watched.
        h.scene.tick(snapshot: snap)
        _ = h.scene.handle(.down)
        // 2. Watcher expires A BEFORE Enter executes!
        activeWatched = []
        _ = h.scene.handle(.enter)
        h.actions.waitUntilIdle()

        XCTAssertEqual(player.commands, ["readState"])
        XCTAssertFalse(h.appQueue.isActive, "must not create AppQueue after watcher expired Discover copy")
        XCTAssertFalse(h.recorder.calls.contains { $0.contains("playlist \"") || $0.contains("play item 1 of results") },
                       "must perform zero playlist fetches and zero library plays")
        XCTAssertEqual(h.status.current()?.isError, true)
        XCTAssertEqual(h.status.current()?.text, "'GTA 6 Soundtrack' is no longer playing.")
    }

    /// Codex Round 2 I2 & I3: Real ActionRunner integration test.
    /// A jump pauses playback and steps to intermediate track 2, then Space ("Play/pause")
    /// supersedes it. The jump cancels, withdraws its progress toast, AND the queued
    /// "Play/pause" does NOT unpause intermediate track 2 — while a subsequent "Play/pause"
    /// runs normally.
    func testActionRunnerPlayPauseSupersedingPausedJumpDoesNotUnpauseIntermediateTrack() {
        let pid = "CAFEBABE00112233"
        let player = FakeNativePlayer()
        player.state = makeState(
            playerState: "playing", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1",
            totalTracks: 5, targetTitle: "Track 5", targetArtist: "Artist 5",
            targetTrackID: "T5"
        )
        player.polls = [
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
        ]
        let h = makeSceneHarness(watchedHexes: { [pid] }, nativePlayer: player)
        var playPauseBodyCalls = 0
        let nestedEnqueued = expectation(description: "nested Play/pause enqueued")
        // As soon as the first step command runs (after pause succeeded), simulate user pressing Space!
        player.onCommand = { cmd in
            if cmd == "next" {
                h.actions.run("Play/pause") {
                    playPauseBodyCalls += 1
                }
                nestedEnqueued.fulfill()
            }
        }
        let np = NowPlayingState(track: "Track 1", artist: "Artist 1", album: "GTA 6", duration: 180, position: 5, state: "playing")
        let snap = NowPlayingSnapshot(
            outcome: .active(np),
            history: [],
            surrounding: [
                TrackListEntry(index: 1, name: "Track 1", artist: "Artist 1", isCurrent: true, album: "GTA 6"),
                TrackListEntry(index: 2, name: "Track 2", artist: "Artist 2", isCurrent: false, album: "GTA 6"),
                TrackListEntry(index: 3, name: "Track 3", artist: "Artist 3", isCurrent: false, album: "GTA 6"),
                TrackListEntry(index: 4, name: "Track 4", artist: "Artist 4", isCurrent: false, album: "GTA 6"),
                TrackListEntry(index: 5, name: "Track 5", artist: "Artist 5", isCurrent: false, album: "GTA 6"),
            ],
            contextName: "GTA 6 Soundtrack",
            contextPlaylistID: pid,
            appQueueProvenance: .native
        )

        pressUpNextRow(h.scene, snapshot: snap, downPresses: 4, actions: h.actions)
        wait(for: [nestedEnqueued], timeout: 2.0)
        h.actions.waitUntilIdle()

        XCTAssertFalse(player.commands.contains("play"), "cancelled jump must not call play")
        XCTAssertEqual(playPauseBodyCalls, 0, "Play/pause superseding a paused mid-jump must NOT unpause intermediate track")
        XCTAssertEqual(h.status.current()?.text, "Jump cancelled — playback paused.")
        XCTAssertEqual(h.status.current()?.isError, false)

        // A subsequent Space press runs normally.
        h.actions.run("Play/pause") { playPauseBodyCalls += 1 }
        h.actions.waitUntilIdle()
        XCTAssertEqual(playPauseBodyCalls, 1)
    }

    /// Codex Round 3 I1: Rapid Enter (Jump A) -> Enter (Jump B) -> Space.
    /// Jump A pauses and steps, then BOTH Jump B and Space are queued during Jump A's step.
    /// Jump A cancels, Jump B sees it is already superseded and exits, and Space must STILL
    /// be suppressed rather than unpausing Jump A's intermediate track.
    func testRapidEnterEnterSpacePreservesPauseOwnershipAndDoesNotUnpauseIntermediateTrack() {
        let pid = "CAFEBABE00112233"
        let player = FakeNativePlayer()
        player.state = makeState(
            playerState: "playing", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1",
            totalTracks: 5, targetTitle: "Track 5", targetArtist: "Artist 5",
            targetTrackID: "T5"
        )
        player.polls = [
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1"),
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
        ]
        let h = makeSceneHarness(watchedHexes: { [pid] }, nativePlayer: player)
        var playPauseBodyCalls = 0
        let bothEnqueued = expectation(description: "Jump B and Space both enqueued")
        var fired = false
        player.onCommand = { cmd in
            if cmd == "next", !fired {
                fired = true
                // Queue Jump B ("Play") AND then Space ("Play/pause") while Jump A is mid-step.
                h.actions.run("Play") {
                    // Simulated superseded Jump B returning immediately without touching transport.
                    if h.actions.isCurrentActionSuperseded { return }
                    XCTFail("superseded Jump B should have observed cancellation")
                }
                h.actions.run("Play/pause") {
                    playPauseBodyCalls += 1
                }
                bothEnqueued.fulfill()
            }
        }
        let np = NowPlayingState(track: "Track 1", artist: "Artist 1", album: "GTA 6", duration: 180, position: 5, state: "playing")
        let snap = NowPlayingSnapshot(
            outcome: .active(np),
            history: [],
            surrounding: [
                TrackListEntry(index: 1, name: "Track 1", artist: "Artist 1", isCurrent: true, album: "GTA 6"),
                TrackListEntry(index: 2, name: "Track 2", artist: "Artist 2", isCurrent: false, album: "GTA 6"),
                TrackListEntry(index: 3, name: "Track 3", artist: "Artist 3", isCurrent: false, album: "GTA 6"),
                TrackListEntry(index: 4, name: "Track 4", artist: "Artist 4", isCurrent: false, album: "GTA 6"),
                TrackListEntry(index: 5, name: "Track 5", artist: "Artist 5", isCurrent: false, album: "GTA 6"),
            ],
            contextName: "GTA 6 Soundtrack",
            contextPlaylistID: pid,
            appQueueProvenance: .native
        )

        pressUpNextRow(h.scene, snapshot: snap, downPresses: 4, actions: h.actions)
        wait(for: [bothEnqueued], timeout: 2.0)
        h.actions.waitUntilIdle()

        XCTAssertFalse(player.commands.contains("play"))
        XCTAssertEqual(playPauseBodyCalls, 0, "Space after Enter->Enter->Space must NOT unpause Jump A's intermediate track")
        XCTAssertEqual(h.status.current()?.text, "Jump cancelled — playback paused.")
    }

    /// Codex Round 4 I1: Jump A pauses and cancels (setting pendingNativeJumpPause),
    /// Jump B supersedes A, reaches its target, and successfully issues `play`; then
    /// Space arrives during Jump B's final confirmation poll. Jump B returns
    /// `.cancelled(.afterPlayIssued)`, relinquishing inherited pause ownership so
    /// Space executes its toggle normally instead of leaving Music playing with a
    /// false "Jump cancelled — playback paused." toast.
    func testSpaceDuringJumpBFinalPlayConfirmationExecutesToggleNormally() {
        let pid = "CAFEBABE00112233"
        let player = FakeNativePlayer()
        player.state = makeState(
            playerState: "paused", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1",
            totalTracks: 3, targetTitle: "Track 2", targetArtist: "Artist 2",
            targetTrackID: "T2"
        )
        player.polls = [
            // Jump B lands on Track 2
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
            // Jump B's final confirmation poll (Space arrives during this poll!)
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
        ]
        let h = makeSceneHarness(watchedHexes: { [pid] }, nativePlayer: player)
        // Simulate Jump A having previously cancelled while holding a temporary pause.
        h.actions.run("Play") {
            h.actions.noteCancelledPausedNativeJump()
        }
        h.actions.waitUntilIdle()

        var playPauseBodyCalls = 0
        var pollCount = 0
        let spaceEnqueued = expectation(description: "Space enqueued during Jump B final confirmation")
        player.onPoll = {
            pollCount += 1
            if pollCount == 2 {
                // Jump B has already issued `play` and is confirming playback when Space arrives.
                h.actions.run("Play/pause") {
                    playPauseBodyCalls += 1
                }
                spaceEnqueued.fulfill()
            }
        }
        let np = NowPlayingState(track: "Track 1", artist: "Artist 1", album: "GTA 6", duration: 180, position: 0, state: "paused")
        let snap = NowPlayingSnapshot(
            outcome: .active(np),
            history: [],
            surrounding: [
                TrackListEntry(index: 1, name: "Track 1", artist: "Artist 1", isCurrent: true, album: "GTA 6"),
                TrackListEntry(index: 2, name: "Track 2", artist: "Artist 2", isCurrent: false, album: "GTA 6"),
                TrackListEntry(index: 3, name: "Track 3", artist: "Artist 3", isCurrent: false, album: "GTA 6"),
            ],
            contextName: "GTA 6 Soundtrack",
            contextPlaylistID: pid,
            appQueueProvenance: .native
        )

        pressUpNextRow(h.scene, snapshot: snap, downPresses: 1, actions: h.actions)
        wait(for: [spaceEnqueued], timeout: 2.0)
        h.actions.waitUntilIdle()

        XCTAssertTrue(player.commands.contains("play"), "Jump B issued play before Space arrived")
        XCTAssertEqual(playPauseBodyCalls, 1, "Space arriving after Jump B started playback must execute toggle")
        XCTAssertNotEqual(h.status.current()?.text, "Jump cancelled — playback paused.")
    }

    /// Codex Round 3 I2: Space arrives DURING a blocking landing poll that finishes
    /// past its deadline. Must classify as `.cancelled(pausedMidJump: true)` (not `.refused`)
    /// so the queued Play/pause is suppressed rather than unpausing the intermediate track.
    func testSpaceEnqueuedDuringLateBlockingPollCancelsAndSuppressesPlayPause() {
        let pid = "CAFEBABE00112233"
        let player = FakeNativePlayer()
        player.totalJumpBound = 2.0
        player.landingBound = 1.0
        player.state = makeState(
            playerState: "playing", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1",
            totalTracks: 5, targetTitle: "Track 5", targetArtist: "Artist 5",
            targetTrackID: "T5"
        )
        player.polls = [
            // Pause settle succeeds quickly
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1"),
            // Step 1->2 landing poll blocks past deadline AND user presses Space during it
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
        ]
        let h = makeSceneHarness(watchedHexes: { [pid] }, nativePlayer: player)
        var playPauseBodyCalls = 0
        var pollIndex = 0
        let spaceEnqueued = expectation(description: "Space enqueued during late blocking poll")
        player.onPoll = {
            pollIndex += 1
            if pollIndex == 2 {
                // Simulate blocking poll overrunning the landing & total deadlines while Space arrives.
                player.nowSeconds += 3.0
                h.actions.run("Play/pause") {
                    playPauseBodyCalls += 1
                }
                spaceEnqueued.fulfill()
            }
        }
        let np = NowPlayingState(track: "Track 1", artist: "Artist 1", album: "GTA 6", duration: 180, position: 5, state: "playing")
        let snap = NowPlayingSnapshot(
            outcome: .active(np),
            history: [],
            surrounding: [
                TrackListEntry(index: 1, name: "Track 1", artist: "Artist 1", isCurrent: true, album: "GTA 6"),
                TrackListEntry(index: 2, name: "Track 2", artist: "Artist 2", isCurrent: false, album: "GTA 6"),
                TrackListEntry(index: 3, name: "Track 3", artist: "Artist 3", isCurrent: false, album: "GTA 6"),
                TrackListEntry(index: 4, name: "Track 4", artist: "Artist 4", isCurrent: false, album: "GTA 6"),
                TrackListEntry(index: 5, name: "Track 5", artist: "Artist 5", isCurrent: false, album: "GTA 6"),
            ],
            contextName: "GTA 6 Soundtrack",
            contextPlaylistID: pid,
            appQueueProvenance: .native
        )

        pressUpNextRow(h.scene, snapshot: snap, downPresses: 4, actions: h.actions)
        wait(for: [spaceEnqueued], timeout: 2.0)
        h.actions.waitUntilIdle()

        XCTAssertFalse(player.commands.contains("play"))
        XCTAssertEqual(playPauseBodyCalls, 0, "Space arriving during a late blocking poll must suppress playpause")
        XCTAssertEqual(h.status.current()?.text, "Jump cancelled — playback paused.")
        XCTAssertEqual(h.status.current()?.isError, false)
    }

    /// Codex Round 2 I3: Cancelling via a non-Play/pause superseding action withdraws
    /// the progress toast cleanly without disturbing any toast the superseding action posts.
    func testCancelledJumpWithdrawsProgressToastAndPreservesNewerToast() {
        let pid = "CAFEBABE00112233"
        let player = FakeNativePlayer()
        player.state = makeState(
            playerState: "paused", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1",
            totalTracks: 5, targetTitle: "Track 5", targetArtist: "Artist 5",
            targetTrackID: "T5"
        )
        player.polls = [
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
        ]
        let h = makeSceneHarness(watchedHexes: { [pid] }, nativePlayer: player)
        let skipEnqueued = expectation(description: "Skip enqueued")
        player.onCommand = { cmd in
            if cmd == "next" {
                h.actions.run("Skip") {
                    // Superseding action posts no toast: progress toast must still be gone.
                }
                skipEnqueued.fulfill()
            }
        }
        let np = NowPlayingState(track: "Track 1", artist: "Artist 1", album: "GTA 6", duration: 180, position: 0, state: "paused")
        let snap = NowPlayingSnapshot(
            outcome: .active(np),
            history: [],
            surrounding: [
                TrackListEntry(index: 1, name: "Track 1", artist: "Artist 1", isCurrent: true, album: "GTA 6"),
                TrackListEntry(index: 2, name: "Track 2", artist: "Artist 2", isCurrent: false, album: "GTA 6"),
                TrackListEntry(index: 3, name: "Track 3", artist: "Artist 3", isCurrent: false, album: "GTA 6"),
                TrackListEntry(index: 4, name: "Track 4", artist: "Artist 4", isCurrent: false, album: "GTA 6"),
                TrackListEntry(index: 5, name: "Track 5", artist: "Artist 5", isCurrent: false, album: "GTA 6"),
            ],
            contextName: "GTA 6 Soundtrack",
            contextPlaylistID: pid,
            appQueueProvenance: .native
        )

        pressUpNextRow(h.scene, snapshot: snap, downPresses: 4, actions: h.actions)
        wait(for: [skipEnqueued], timeout: 2.0)
        h.actions.waitUntilIdle()

        XCTAssertNil(h.status.current(), "withdrawn progress toast must not linger after cancellation")
    }

    func testNowPlayingEnterOnWatchedDiscoverCopyFailsClosedWhenReadFails() {
        let pid = "CAFEBABE00112233"
        let player = FakeNativePlayer()
        player.state = nil
        let h = makeSceneHarness(watchedHexes: { [pid] }, nativePlayer: player)
        let np = NowPlayingState(track: "Track 1", artist: "Artist 1", album: "GTA 6", duration: 180, position: 5, state: "playing")
        let snap = NowPlayingSnapshot(
            outcome: .active(np),
            history: [],
            surrounding: [
                TrackListEntry(index: 1, name: "Track 1", artist: "Artist 1", isCurrent: true, album: "GTA 6"),
                TrackListEntry(index: 2, name: "Love Is a Long Road", artist: "Tom Petty", isCurrent: false, album: "GTA 6"),
            ],
            contextName: "GTA 6 Soundtrack",
            contextPlaylistID: pid,
            appQueueProvenance: .native
        )

        pressUpNextRow(h.scene, snapshot: snap, downPresses: 1, actions: h.actions)

        XCTAssertFalse(h.recorder.calls.contains { $0.contains("playlist \"") || $0.contains("play item 1 of results") })
        XCTAssertEqual(h.status.current()?.isError, true)
        XCTAssertFalse(h.status.current()?.text.contains("not found in the library") ?? false)
    }

    func testNowPlayingEnterOnUnwatchedNonLibraryCataloguePlaylistFallsBackToNativeJump() {
        let pid = "DEADBEEF00112233"
        let player = FakeNativePlayer()
        player.state = makeState(
            playerState: "paused", shuffleEnabled: false, playlistID: pid,
            playlistName: "GTA 6 Soundtrack", currentIndex: 1, currentTrackID: "T1",
            totalTracks: 2, targetTitle: "Love Is a Long Road", targetArtist: "Tom Petty",
            targetTrackID: "T2"
        )
        player.polls = [
            NativePlaylistStepPoll(playerState: "paused", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
            NativePlaylistStepPoll(playerState: "playing", playlistID: pid, playlistName: "GTA 6 Soundtrack", currentIndex: 2, currentTrackID: "T2"),
        ]
        let h = makeSceneHarness(responseShellBody: "exit 1", watchedHexes: { [] }, nativePlayer: player)
        let np = NowPlayingState(track: "Track 1", artist: "Artist 1", album: "GTA 6", duration: 180, position: 0, state: "paused")
        let snap = NowPlayingSnapshot(
            outcome: .active(np),
            history: [],
            surrounding: [
                TrackListEntry(index: 1, name: "Track 1", artist: "Artist 1", isCurrent: true, album: "GTA 6"),
                TrackListEntry(index: 2, name: "Love Is a Long Road", artist: "Tom Petty", isCurrent: false, album: "GTA 6"),
            ],
            contextName: "GTA 6 Soundtrack",
            contextPlaylistID: pid,
            appQueueProvenance: .native
        )

        pressUpNextRow(h.scene, snapshot: snap, downPresses: 1, actions: h.actions)

        XCTAssertTrue(h.recorder.calls.contains { $0.contains("playlist \"GTA 6 Soundtrack\"") })
        XCTAssertFalse(h.recorder.calls.contains { $0.contains("play item 1 of results") })
        XCTAssertEqual(player.commands.filter { $0 != "poll" && $0 != "readState" }, ["next", "play"])
        XCTAssertNil(h.status.current())
    }

    func testNowPlayingEnterOnLibraryAlbumStillFallsThroughToPlayLibraryTrack() {
        let player = FakeNativePlayer()
        player.state = makeState(
            playerState: "playing", shuffleEnabled: false, playlistID: "9999999999999999",
            playlistName: "Library", currentIndex: 1, currentTrackID: "L1",
            totalTracks: 500, targetTitle: "Weird Fishes", targetArtist: "Radiohead",
            targetTrackID: "L2"
        )
        let h = makeSceneHarness(
            responseShellBody: """
            case "$body" in
                *"play item 1 of results"*) printf 'PLAYED\\n'; exit 0 ;;
                *) exit 1 ;;
            esac
            """,
            watchedHexes: { [] },
            nativePlayer: player
        )
        let np = NowPlayingState(track: "15 Step", artist: "Radiohead", album: "In Rainbows", duration: 237, position: 5, state: "playing")
        let snap = NowPlayingSnapshot(
            outcome: .active(np),
            history: [],
            surrounding: [
                TrackListEntry(index: 1, name: "15 Step", artist: "Radiohead", isCurrent: true, album: "In Rainbows"),
                TrackListEntry(index: 2, name: "Weird Fishes", artist: "Radiohead", isCurrent: false, album: "In Rainbows"),
            ],
            contextName: "In Rainbows",
            contextPlaylistID: nil,
            appQueueProvenance: .native
        )

        pressUpNextRow(h.scene, snapshot: snap, downPresses: 1, actions: h.actions)

        XCTAssertTrue(h.recorder.calls.contains { $0.contains("play item 1 of results") })
        XCTAssertEqual(player.commands, ["readState"])
        XCTAssertNil(h.status.current())
    }

    func testNowPlayingMouseActivationUsesPaintedLibraryIdentity() throws {
        let player = FakeNativePlayer()
        player.mainLibraryID = "LIBRARYPID"
        player.state = nil // a broken mouse path falls through after its read fails
        let h = makeSceneHarness(
            responseShellBody: """
            case "$body" in
                *"play item 1 of results"*) printf 'PLAYED\\n'; exit 0 ;;
                *) exit 1 ;;
            esac
            """,
            watchedHexes: { [] },
            nativePlayer: player
        )
        let np = NowPlayingState(track: "Track 1", artist: "Artist 1", album: "Album",
                                 duration: 180, position: 5, state: "playing")
        let snap = NowPlayingSnapshot(
            outcome: .active(np),
            history: [],
            surrounding: [
                TrackListEntry(index: 1, name: "Track 1", artist: "Artist 1", isCurrent: true, album: "Album"),
                TrackListEntry(index: 2, name: "Track 2", artist: "Artist 2", isCurrent: false, album: "Album"),
            ],
            contextName: "Bibliothèque",
            contextPlaylistID: "LIBRARYPID",
            contextIsLibrary: true,
            appQueueProvenance: .native
        )
        let frame = shellLayout(width: 110, height: 34)
        _ = h.scene.tick(snapshot: snap)
        let rendered = h.scene.render(frame: frame, snapshot: snap)
        let listX = 3 + nowPlayingLeftWidth(frameWidth: frame.width) + 2
        let track2Row = try XCTUnwrap(nativeJumpPaintedRow(containing: "Track 2", in: rendered))
        let click = MouseEvent(kind: .leftClick, col: listX + 2, row: track2Row)

        // First click selects the row; the second activates it, just like Enter.
        XCTAssertEqual(h.scene.handleMouse(click, frame: frame), .redraw)
        XCTAssertEqual(h.scene.handleMouse(click, frame: frame), .redraw)
        h.actions.waitUntilIdle()

        XCTAssertFalse(h.recorder.calls.contains { $0.contains("playlist \"Bibliothèque\"") },
                       "mouse activation must not fetch the main library by its localized/ambiguous name")
        XCTAssertTrue(h.recorder.calls.contains { $0.contains("play item 1 of results") })
        XCTAssertTrue(player.commands.isEmpty, "the library path should not start a native playlist jump")
    }

    // MARK: - AppleScript Compilation Verification

    func testGeneratedAppleScriptsCompileWithOsacompile() throws {
        let guardSpec = NativePlaylistCommandGuard(
            playlistID: "AABBCCDDEEFF0011",
            playlistName: "__discover__ 1111 — GTA 6 \"Soundtrack\"",
            expectedIndex: 3,
            expectedTrackID: "0000000000000003"
        )
        let scripts: [(String, String)] = [
            ("read(5)", nativePlaylistReadScript(targetIndex: 5)),
            ("read(0)", nativePlaylistReadScript(targetIndex: 0)),
            ("stepPoll", nativePlaylistStepPollScript()),
            ("guardedPause", nativePlaylistGuardedPauseScript(guardSpec)),
            ("guardedNext", nativePlaylistGuardedStepScript(forward: true, guardSpec: guardSpec)),
            ("guardedPrev", nativePlaylistGuardedStepScript(forward: false, guardSpec: guardSpec)),
            ("guardedPlay", nativePlaylistGuardedPlayScript(guardSpec)),
            ("guardedRestartAndPlay", nativePlaylistGuardedRestartAndPlayScript(guardSpec)),
        ]
        for (label, body) in scripts {
            let wrapped = "tell application \"Music\"\n\(body)\nend tell\n"
            let outPath = NSTemporaryDirectory() + "native-jump-\(UUID().uuidString).scpt"
            defer { try? FileManager.default.removeItem(atPath: outPath) }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osacompile")
            proc.arguments = ["-o", outPath]
            let inPipe = Pipe()
            let errPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardError = errPipe
            try proc.run()
            inPipe.fileHandleForWriting.write(Data(wrapped.utf8))
            inPipe.fileHandleForWriting.closeFile()
            proc.waitUntilExit()
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            XCTAssertEqual(proc.terminationStatus, 0, "osacompile failed for \(label): \(errText)")
        }
    }
}
