import XCTest
@testable import music

/// A scripted Music.app for the mode guard: it holds the modes and the
/// player, records every set in `calls`, and can fail repeat's set or the
/// read. `restore` reaches it only through `dfhModeRestoreContract`, the
/// one-script contract.
private final class ModeGuardFakeModes {
    var shuffle: Bool
    var songRepeat: RepeatMode
    var readable = true
    var failRepeatSet = false
    private(set) var calls: [String] = []
    /// The player as the restore script's look sees it. Stopped by default.
    var player: DiscoverCopyPlayerRead? = DiscoverCopyPlayerRead(state: "stopped", playlistID: nil, trackID: nil)
    /// Replaces the contract's answer (a timeout, junk output).
    var restoreAnswer: DiscoverModeRestoreAnswer?
    private(set) var restoreRequests: [DiscoverModeRestoreRequest] = []

    init(shuffle: Bool, songRepeat: RepeatMode) {
        self.shuffle = shuffle
        self.songRepeat = songRepeat
    }

    private func readNow() -> (shuffle: Bool, songRepeat: RepeatMode)? {
        readable ? (shuffle, songRepeat) : nil
    }

    private func set(shuffle on: Bool) {
        calls.append("shuffle:\(on)")
        shuffle = on
    }

    private func set(repeat mode: RepeatMode) {
        calls.append("repeat:\(mode.rawValue)")
        if !failRepeatSet { songRepeat = mode }
    }

    var seams: DiscoverModeGuard.Seams {
        DiscoverModeGuard.Seams(
            restore: { [self] request in
                restoreRequests.append(request)
                let answer = dfhModeRestoreContract(request, modes: readNow(), player: player) { s, r in
                    if let s { set(shuffle: s) }
                    if let r { set(repeat: r) }
                    return readNow()
                }
                return restoreAnswer ?? answer
            })
    }
}

private let ownHex = "0123456789ABCDEF"
private let otherHex = "00000000000000AA"

private func modeGuardEntry(_ txn: String, shuffle: Bool? = nil, repeat mode: String? = nil,
                            state: DiscoverCopyState = .listening, pending: Bool? = nil,
                            hex: String? = ownHex) -> DiscoverCopyEntry {
    DiscoverCopyEntry(txn: txn, playlistID: "pl.x", title: "P", state: state, hex: hex,
                      copiesRead: 1, watching: false, copySeen: false, toldAtLaunch: false,
                      priorShuffle: shuffle, priorRepeat: mode, restorePending: pending,
                      createdAt: 1, updatedAt: 1)
}

private func playing(_ playlist: String?, _ state: String = "playing") -> DiscoverCopyPlayerRead {
    DiscoverCopyPlayerRead(state: state, playlistID: playlist, trackID: "T")
}

final class DiscoverModeGuardTests: XCTestCase {
    private func make(_ entries: [DiscoverCopyEntry], _ modes: ModeGuardFakeModes)
        -> (DiscoverModeGuard, InMemoryDiscoverCopyJournalStore) {
        let store = InMemoryDiscoverCopyJournalStore(entries: entries)
        return (DiscoverModeGuard(journal: store, seams: modes.seams), store)
    }

    private func entry(_ store: InMemoryDiscoverCopyJournalStore, _ txn: String) -> DiscoverCopyEntry? {
        store.stored.first { $0.txn == txn }
    }

    func testRestorePutsBothBack() {
        let modes = ModeGuardFakeModes(shuffle: false, songRepeat: .off)
        let (guardian, store) = make([modeGuardEntry("A", shuffle: true, repeat: "all")], modes)
        guardian.restore(txn: "A")
        XCTAssertTrue(modes.shuffle)
        XCTAssertEqual(modes.songRepeat, .all)
        XCTAssertNil(entry(store, "A")?.priorShuffle)
        XCTAssertNil(entry(store, "A")?.priorRepeat)
    }

    func testRestoreDoesNotOverwriteWhatHeChangedSince() {
        // Switched off by the earlier version; he turned them back on himself.
        let modes = ModeGuardFakeModes(shuffle: true, songRepeat: .one)
        let (guardian, store) = make([modeGuardEntry("A", shuffle: true, repeat: "all")], modes)
        guardian.restore(txn: "A")
        XCTAssertEqual(modes.calls, [])
        XCTAssertTrue(modes.shuffle)
        XCTAssertEqual(modes.songRepeat, .one)
        XCTAssertNil(entry(store, "A")?.priorShuffle)
        XCTAssertNil(entry(store, "A")?.priorRepeat)
    }

    func testRestoreAfterACrashReadsTheRecordedValues() {
        let modes = ModeGuardFakeModes(shuffle: false, songRepeat: .off)
        // A fresh guard on a journal that already holds the record.
        let (guardian, store) = make([modeGuardEntry("A", shuffle: true, repeat: "one", state: .closed)], modes)
        guardian.restore(txn: "A")
        XCTAssertTrue(modes.shuffle)
        XCTAssertEqual(modes.songRepeat, .one)
        XCTAssertNil(entry(store, "A")?.priorShuffle)
    }

    func testSecondRestoreIsANoOp() {
        let modes = ModeGuardFakeModes(shuffle: false, songRepeat: .off)
        let (guardian, _) = make([modeGuardEntry("A", shuffle: true, repeat: "all")], modes)
        guardian.restore(txn: "A")
        let before = modes.calls
        modes.shuffle = false
        modes.songRepeat = .off
        guardian.restore(txn: "A")
        XCTAssertEqual(modes.calls, before)
        XCTAssertFalse(modes.shuffle)
        XCTAssertEqual(modes.songRepeat, .off)
    }

    func testRestoreUnreadableLeavesTheValuesRecorded() {
        let modes = ModeGuardFakeModes(shuffle: false, songRepeat: .off)
        modes.readable = false
        let (guardian, store) = make([modeGuardEntry("A", shuffle: true, repeat: "all")], modes)
        guardian.restore(txn: "A")
        XCTAssertEqual(modes.calls, [])
        XCTAssertEqual(entry(store, "A")?.priorShuffle, true)
        XCTAssertEqual(entry(store, "A")?.priorRepeat, "all")
    }

    func testRestoreKeepsTheRecordWhenASetFails() {
        let modes = ModeGuardFakeModes(shuffle: false, songRepeat: .off)
        modes.failRepeatSet = true
        let (guardian, store) = make([modeGuardEntry("A", shuffle: true, repeat: "all")], modes)
        guardian.restore(txn: "A")
        XCTAssertEqual(entry(store, "A")?.priorShuffle, true)
        XCTAssertEqual(entry(store, "A")?.priorRepeat, "all")
        XCTAssertEqual(entry(store, "A")?.restorePending, true)
    }

    func testRestoreWithNoRecordDoesNothing() {
        let modes = ModeGuardFakeModes(shuffle: true, songRepeat: .all)
        let (guardian, store) = make([modeGuardEntry("A", state: .closed)], modes)
        guardian.restore(txn: "A")
        XCTAssertEqual(modes.calls, [])
        XCTAssertEqual(store.events, ["entries"])
    }

    // MARK: - The record is cleared only on a verified read

    func testRestorePartialFailureIsFinishedByARetry() {
        let modes = ModeGuardFakeModes(shuffle: false, songRepeat: .off)
        modes.failRepeatSet = true
        let (guardian, store) = make([modeGuardEntry("A", shuffle: true, repeat: "all", state: .closed)], modes)
        guardian.restore(txn: "A")
        XCTAssertTrue(modes.shuffle)
        XCTAssertEqual(modes.songRepeat, .off)
        XCTAssertEqual(entry(store, "A")?.priorRepeat, "all")
        XCTAssertEqual(entry(store, "A")?.restorePending, true)

        // (on, off) is not (off, off), yet he changed nothing: the retry sets repeat.
        modes.failRepeatSet = false
        guardian.restore(txn: "A")
        XCTAssertTrue(modes.shuffle)
        XCTAssertEqual(modes.songRepeat, .all)
        XCTAssertNil(entry(store, "A")?.priorShuffle)
        XCTAssertNil(entry(store, "A")?.priorRepeat)
        XCTAssertNil(entry(store, "A")?.restorePending)
    }

    func testReconcileRetriesAPendingRestoreFromTheJournalAlone() {
        // A fresh guard after a crash, as reconcile runs it on a closed entry.
        let modes = ModeGuardFakeModes(shuffle: false, songRepeat: .all)
        let (guardian, store) = make(
            [modeGuardEntry("A", shuffle: true, repeat: "one", state: .closed, pending: true)], modes)
        guardian.restore(txn: "A")
        XCTAssertEqual(modes.calls, ["shuffle:true", "repeat:one"])
        XCTAssertTrue(modes.shuffle)
        XCTAssertEqual(modes.songRepeat, .one)
        XCTAssertNil(entry(store, "A")?.priorShuffle)
        XCTAssertNil(entry(store, "A")?.restorePending)
    }

    func testAPendingRestoreAlreadyBackIsClearedWithoutASet() {
        let modes = ModeGuardFakeModes(shuffle: true, songRepeat: .one)
        let (guardian, store) = make(
            [modeGuardEntry("A", shuffle: true, repeat: "one", state: .closed, pending: true)], modes)
        guardian.restore(txn: "A")
        XCTAssertEqual(modes.calls, [])
        XCTAssertNil(entry(store, "A")?.priorShuffle)
        XCTAssertNil(entry(store, "A")?.restorePending)
    }

    // MARK: - The one guarded restore

    func testAClosedPendingRecordWithOurCopyPlayingIsHeldNotRestoredAndKeepsItsMark() {
        let modes = ModeGuardFakeModes(shuffle: false, songRepeat: .all)
        modes.player = playing(ownHex)
        let (guardian, store) = make(
            [modeGuardEntry("A", shuffle: true, repeat: "one", state: .closed, pending: true)], modes)
        XCTAssertEqual(guardian.restore(txn: "A"), .held(watch: ownHex))
        XCTAssertEqual(modes.calls, [])
        XCTAssertEqual(entry(store, "A")?.priorShuffle, true)
        XCTAssertEqual(entry(store, "A")?.priorRepeat, "one")
        XCTAssertEqual(entry(store, "A")?.restorePending, true)
    }

    func testAPausedOrPlayingCopyOfAnyJournalEntryHoldsTheRestore() {
        for state in [DiscoverCopyState.intent, .owned, .listening, .preexisting, .uncertain, .closed] {
            for playerState in ["playing", "paused"] {
                let modes = ModeGuardFakeModes(shuffle: false, songRepeat: .off)
                modes.player = playing(otherHex, playerState)
                let other = modeGuardEntry("A", state: state, hex: state == .intent ? nil : otherHex)
                let (guardian, store) = make([other, modeGuardEntry("B", shuffle: true, repeat: "all")], modes)
                let expected: DiscoverModeRestore = state == .intent ? .restored : .held(watch: otherHex)
                XCTAssertEqual(guardian.restore(txn: "B"), expected, "\(state) \(playerState)")
                if state != .intent {
                    XCTAssertEqual(modes.calls, [], "\(state) \(playerState)")
                    XCTAssertEqual(entry(store, "B")?.priorShuffle, true)
                }
            }
        }
    }

    func testAnUnreadableCurrentPlaylistWhileNotStoppedHoldsTheRestore() {
        let reads: [DiscoverCopyPlayerRead?] = [
            playing(nil), playing(nil, "paused"), playing("missing value"),
            DiscoverCopyPlayerRead(state: "", playlistID: nil, trackID: nil),   // the state read failed too
            nil,
        ]
        for read in reads {
            for pending in [nil, true] as [Bool?] {
                let modes = ModeGuardFakeModes(shuffle: false, songRepeat: .off)
                modes.player = read
                let (guardian, store) = make([modeGuardEntry("A", shuffle: true, repeat: "all", pending: pending)], modes)
                XCTAssertEqual(guardian.restore(txn: "A"), .held(watch: ownHex), "\(String(describing: read))")
                XCTAssertEqual(modes.calls, [])
                XCTAssertEqual(entry(store, "A")?.restorePending, pending)
            }
        }
    }

    func testAStoppedPlayerOrAReadableForeignPlaylistLetsTheRestoreThrough() {
        let reads = [DiscoverCopyPlayerRead(state: "stopped", playlistID: ownHex, trackID: nil),
                     playing("00000000000000EE"), playing("00000000000000EE", "paused")]
        for read in reads {
            for pending in [nil, true] as [Bool?] {
                let modes = ModeGuardFakeModes(shuffle: false, songRepeat: .off)
                modes.player = read
                let (guardian, store) = make([modeGuardEntry("A", shuffle: true, repeat: "all", pending: pending)], modes)
                XCTAssertEqual(guardian.restore(txn: "A"), .restored, "\(read)")
                XCTAssertEqual(modes.calls, ["shuffle:true", "repeat:all"])
                XCTAssertNil(entry(store, "A")?.priorShuffle)
                XCTAssertNil(entry(store, "A")?.priorRepeat)
                XCTAssertNil(entry(store, "A")?.restorePending)
            }
        }
    }

    func testAMalformedHexAnywhereInTheJournalFailsClosed() {
        for bad in ["0000abcd0000abcd", "XYZ"] {
            for (read, expected) in [(playing("00000000000000EE"), DiscoverModeRestore.held(watch: nil)),
                                     (DiscoverCopyPlayerRead(state: "stopped", playlistID: nil, trackID: nil), .restored)] {
                let modes = ModeGuardFakeModes(shuffle: false, songRepeat: .off)
                modes.player = read
                let (guardian, _) = make([modeGuardEntry("X", state: .closed, hex: bad),
                                          modeGuardEntry("A", shuffle: true, repeat: "all")], modes)
                XCTAssertEqual(guardian.restore(txn: "A"), expected, "\(bad) \(read)")
                XCTAssertEqual(modes.restoreRequests.map(\.ours), [.unknowable])
            }
        }
    }

    func testTheLookAndTheSetsAreOneSeamCall() {
        let answers: [DiscoverModeRestoreAnswer] = [
            .held(current: nil), .held(current: ownHex), .modesUnreadable, .changed, .back,
            .set(shuffle: true, songRepeat: .all), .set(shuffle: false, songRepeat: nil), .unknown,
        ]
        for answer in answers {
            for pending in [nil, true] as [Bool?] {
                var calls = 0
                let store = InMemoryDiscoverCopyJournalStore(
                    entries: [modeGuardEntry("A", shuffle: true, repeat: "all", pending: pending)])
                let guardian = DiscoverModeGuard(journal: store, seams: DiscoverModeGuard.Seams(
                    restore: { _ in calls += 1; return answer }))
                guardian.restore(txn: "A")
                XCTAssertEqual(calls, 1, "\(answer)")
            }
        }
    }

    func testAHeldOrdinaryRecordGivesBackTheMarkItWrote() {
        let modes = ModeGuardFakeModes(shuffle: false, songRepeat: .off)
        modes.player = playing(ownHex)
        let (_, store) = make([modeGuardEntry("A", shuffle: true, repeat: "all")], modes)
        var pendingDuringScript: Bool?
        let inner = modes.seams.restore
        let watched = DiscoverModeGuard(journal: store, seams: DiscoverModeGuard.Seams(
            restore: { pendingDuringScript = store.stored.first?.restorePending; return inner($0) }))
        XCTAssertEqual(watched.restore(txn: "A"), .held(watch: ownHex))
        XCTAssertEqual(pendingDuringScript, true, "marked while the script is in flight")
        XCTAssertNil(entry(store, "A")?.restorePending, "an ordinary record stays ordinary")
        XCTAssertEqual(store.events, ["entries", "update:A", "update:A"], "mark, then unmark")
        XCTAssertEqual(entry(store, "A")?.priorShuffle, true)
    }

    func testAnOrdinaryRecordAsksForHisChangeAndAPendingOneDoesNot() {
        for pending in [nil, true] as [Bool?] {
            let modes = ModeGuardFakeModes(shuffle: true, songRepeat: .all)   // not (off, off)
            let (guardian, store) = make([modeGuardEntry("A", shuffle: false, repeat: "one", pending: pending)], modes)
            let result = guardian.restore(txn: "A")
            XCTAssertEqual(modes.restoreRequests.map(\.unlessHeChanged), [pending != true])
            if pending == true {
                XCTAssertEqual(result, .restored)
                XCTAssertEqual(modes.calls, ["shuffle:false", "repeat:one"])
            } else {
                XCTAssertEqual(result, .hisChange)
                XCTAssertEqual(modes.calls, [], "his values stand")
                XCTAssertTrue(modes.shuffle)
                XCTAssertEqual(modes.songRepeat, .all)
            }
            XCTAssertNil(entry(store, "A")?.priorShuffle)
        }
    }

    func testNoAnswerOrAWrongReadBackLeavesTheRecordPending() {
        for answer in [DiscoverModeRestoreAnswer.unknown, .set(shuffle: true, songRepeat: .off),
                       .set(shuffle: nil, songRepeat: nil)] {
            let modes = ModeGuardFakeModes(shuffle: false, songRepeat: .off)
            modes.restoreAnswer = answer
            let (guardian, store) = make([modeGuardEntry("A", shuffle: true, repeat: "all")], modes)
            XCTAssertEqual(guardian.restore(txn: "A"), .unverified, "\(answer)")
            XCTAssertEqual(entry(store, "A")?.priorShuffle, true)
            XCTAssertEqual(entry(store, "A")?.priorRepeat, "all")
            XCTAssertEqual(entry(store, "A")?.restorePending, true)
        }
    }

    func testAMarkThatCannotBeWrittenRunsNoScript() {
        let modes = ModeGuardFakeModes(shuffle: false, songRepeat: .off)
        let (guardian, store) = make([modeGuardEntry("A", shuffle: true, repeat: "all")], modes)
        store.failWrites = { $0.hasPrefix("update:A") }
        XCTAssertEqual(guardian.restore(txn: "A"), .notMarked)
        XCTAssertEqual(modes.restoreRequests, [])
        XCTAssertEqual(modes.calls, [])
        XCTAssertEqual(entry(store, "A")?.priorShuffle, true)
        XCTAssertNil(entry(store, "A")?.restorePending)
    }

    // MARK: - discoverCopySettleModes

    private func settled(_ answer: DiscoverModeRestoreAnswer, entries: [DiscoverCopyEntry],
                         txn: String = "A") -> (DiscoverModeRestore, [String], [String]) {
        let store = InMemoryDiscoverCopyJournalStore(entries: entries)
        let guardian = DiscoverModeGuard(journal: store, seams: DiscoverModeGuard.Seams(
            restore: { _ in answer }))
        var adopted: [String] = []
        var logs: [String] = []
        let result = discoverCopySettleModes(txn: txn, modes: guardian, adopt: { adopted.append("\($0):\($1)") },
                                             log: { logs.append($0) })
        return (result, adopted, logs)
    }

    func testSettleWatchesTheCopyThatHeldIt() {
        let holder = modeGuardEntry("A", shuffle: true, repeat: "all")
        let other = modeGuardEntry("X", state: .closed, hex: otherHex)
        XCTAssertEqual(settled(.held(current: otherHex), entries: [holder, other]).1, ["A:\(otherHex)"])
        XCTAssertEqual(settled(.held(current: nil), entries: [holder]).1, ["A:\(ownHex)"], "its own copy")
        for answer in [DiscoverModeRestoreAnswer.back, .unknown, .changed, .set(shuffle: true, songRepeat: .all),
                       .modesUnreadable] {
            let (result, adopted, logs) = settled(answer, entries: [holder])
            XCTAssertEqual(adopted, [], "\(answer)")
            XCTAssertEqual(logs.isEmpty, result == .restored, "\(answer) -> \(result)")
        }
    }

    func testSettleWatchesNothingWhenTheHoldNamesNoUsableID() {
        let unknowable = [modeGuardEntry("A", shuffle: true, repeat: "all"), modeGuardEntry("X", hex: "XYZ")]
        let (first, adoptedA, _) = settled(.held(current: nil), entries: unknowable)
        XCTAssertEqual(first, .held(watch: nil))
        XCTAssertEqual(adoptedA, [])
        let noHex = [modeGuardEntry("A", shuffle: true, repeat: "all", state: .closed, hex: nil)]
        let (second, adoptedB, logs) = settled(.held(current: nil), entries: noHex)
        XCTAssertEqual(second, .held(watch: nil))
        XCTAssertEqual(adoptedB, [])
        XCTAssertEqual(logs.count, 1)
    }
}
