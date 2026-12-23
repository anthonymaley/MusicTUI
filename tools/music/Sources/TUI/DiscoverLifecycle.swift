// The one owner of a Discover container's lifecycle: create, readiness, play,
// confirmation, and both sweeps.
//
// Design: docs/plans/2026-09-03-discover-lifecycle-design.md (§3). Before
// this file, three actors touched a `__discover__` container on three threads
// with nothing coordinating them: the launch sweep (off-main, fire and
// forget), the play transaction (the shell's serial action queue), and the
// exit sweep (main thread, in `runShell`'s `defer`). The launch sweep read
// the current playlist's name once, before a container existed, so a play
// landing during a slow sweep could have its container captured and deleted
// as it started; an exit sweep landing between `play playlist` returning and
// Music reporting `playing` read a sweepable state and deleted the container
// whose first track was about to sound.
//
// Three rules, one `NSCondition`:
//
//   Rule 1  admission requires the launch sweep to have FINISHED. A play
//           request waits (timed, then untimed) before it mints a name, so
//           the set of registered transactions is empty for the whole
//           duration of the launch sweep. That is the lemma B1 pins.
//   Rule 2  exit closes admission FIRST (before `poller.stop()`), then, at
//           the old sweep line, waits briefly for a still-running launch
//           sweep, snapshots the protected names, and bakes them into the
//           exit sweep script. Exit never waits on a play transaction.
//   Rule 3  confirmation is positive ownership evidence: `player state` is
//           `nowPlayingReadyState` AND `name of current playlist` is this
//           transaction's name, compared inside AppleScript. Anything short
//           of that within the bound leaves the container PROTECTED for the
//           rest of the process. The fail direction is a leak a later sweep
//           collects, never a deletion.
//
// Every wait here uses the production condition variable; tests supply only
// the deadline instants through the scheduler seam, so B16 exercises the real
// wait-releases-lock behaviour rather than a fake that returns.
import Foundation

// MARK: - State

enum DiscoverAdmission: Equatable { case open, closed }

enum DiscoverSweepOutcome: Equatable { case swept, failed(String) }

enum DiscoverLaunchSweep: Equatable {
    case notStarted, running, finished(DiscoverSweepOutcome)
    var isFinished: Bool { if case .finished = self { return true } else { return false } }
    var isRunning: Bool { self == .running }
}

/// `identity` is SpanDAC data only: the container was made, but no persistent
/// ID to play it by arrived in time, or its tracks were not exactly the
/// expected ones in the expected order, so nothing plays and the container is
/// left for the sweep. `selectionChanged`, SpanDAC data only too: the output
/// or the data source moved before the play, so nothing plays. `modes`,
/// `positioning` and `superseded` belong to a play on Apple's own copy of a
/// playlist: shuffle and repeat could not be switched off; the chosen row was
/// not reached; a later play started while this one was still getting ready.
enum DiscoverFailureStage: Equatable {
    case create, readiness, identity, selectionChanged
    case modes, positioning, superseded
}

/// One transaction's position, with the protection each position carries
/// (design §3.1). `protected` is derived from this, never stored beside it.
enum DiscoverTransactionState: Equatable {
    case minted(String)
    case created(String)
    case ready(String)
    case playIssued(String)
    /// The confirmation bound elapsed without evidence. Protected for the
    /// rest of the process.
    case unconfirmed(String)
    /// `play playlist` threw. A thrown or timed-out Apple Event does not prove
    /// Music refused it, so this is protected for the rest of the process.
    case playAmbiguous(String)
    /// State AND current playlist matched. From here the sweep's ordinary
    /// state rule governs (I5).
    case confirmedPlaying(String)
    /// The create threw, or readiness timed out. Unprotected because no play
    /// command follows, so no deletion can interrupt playback; NOT because
    /// nothing exists. A create can throw after a 2xx (`createPlaylist`
    /// throws `noData` on an id-less body) and a transport failure is
    /// ambiguous about server acceptance, so a container may exist and a
    /// later sweep collects it.
    case failedBeforePlay(String, DiscoverFailureStage)
    /// SpanDAC data only (score C-ADD): the request that makes the container
    /// was sent and no classifiable answer came back (a timeout, a closed
    /// socket, a lost reply, or SpanDAC's own `outcome: unknown`). The
    /// container may exist, so it is PROTECTED while the attempt lives. Not
    /// terminal: the attempt pauses here, and the person's next Enter resumes
    /// it with the SAME name, never by itself.
    case unknownOutcome(String)
    /// Apple's own copy only: the copy is playing and MusicTUI is moving to
    /// the chosen row (S11-S12). Protected, not terminal. On this path the
    /// associated string is the token `copy:<txn uuid>`, never a playlist name.
    case positioning(String)
    /// Apple's own copy only: the chosen row was confirmed playing (S14).
    /// Terminal and not protected, like `confirmedPlaying`.
    case listening(String)

    var name: String {
        switch self {
        case .minted(let n), .created(let n), .ready(let n), .playIssued(let n),
             .unconfirmed(let n), .playAmbiguous(let n), .confirmedPlaying(let n),
             .failedBeforePlay(let n, _), .unknownOutcome(let n),
             .positioning(let n), .listening(let n):
            return n
        }
    }

    /// Design §3.1's protected column. Six states protect, two do not; with
    /// SpanDAC data a seventh, `unknownOutcome`, protects too.
    var isProtected: Bool {
        switch self {
        case .minted, .created, .ready, .playIssued, .unconfirmed, .playAmbiguous, .unknownOutcome,
             .positioning: return true
        case .confirmedPlaying, .failedBeforePlay, .listening: return false
        }
    }

    var isTerminal: Bool {
        switch self {
        case .unconfirmed, .playAmbiguous, .confirmedPlaying, .failedBeforePlay, .listening: return true
        case .minted, .created, .ready, .playIssued, .unknownOutcome, .positioning: return false
        }
    }
}

/// The transition graph, pure. A terminal state has no successor; every
/// other state has exactly the successors the stage after it can produce.
func discoverTransitionIsLegal(from: DiscoverTransactionState, to: DiscoverTransactionState) -> Bool {
    guard from.name == to.name else { return false }
    switch (from, to) {
    case (.minted, .created), (.minted, .failedBeforePlay(_, .create)):
        return true
    case (.created, .ready), (.created, .failedBeforePlay(_, .readiness)):
        return true
    // SpanDAC data only. The container request's answer was lost: the attempt
    // pauses, and resuming it re-sends the same name, whose answer is then
    // classified like a first one.
    case (.minted, .unknownOutcome),
         (.unknownOutcome, .created), (.unknownOutcome, .failedBeforePlay(_, .create)),
         (.unknownOutcome, .unknownOutcome):
        return true
    // SpanDAC data only: made, but with no persistent ID to play it by, or
    // not exactly the expected tracks; or the selection moved before the play.
    case (.created, .failedBeforePlay(_, .identity)), (.created, .failedBeforePlay(_, .selectionChanged)):
        return true
    case (.ready, .playIssued), (.ready, .playAmbiguous):
        return true
    case (.playIssued, .confirmedPlaying), (.playIssued, .unconfirmed):
        return true
    // Apple's own copy of a playlist (play from here). A gate that found the
    // output, the data source or the latest play moved ends the attempt
    // wherever it stands; the rest follow the sequencer's stages.
    case (.minted, .failedBeforePlay(_, .selectionChanged)), (.minted, .failedBeforePlay(_, .superseded)):
        return true
    case (.created, .failedBeforePlay(_, .modes)), (.created, .failedBeforePlay(_, .superseded)):
        return true
    case (.ready, .positioning),
         (.ready, .failedBeforePlay(_, .selectionChanged)), (.ready, .failedBeforePlay(_, .superseded)):
        return true
    case (.positioning, .listening), (.positioning, .unconfirmed),
         (.positioning, .failedBeforePlay(_, .positioning)),
         (.positioning, .failedBeforePlay(_, .selectionChanged)),
         (.positioning, .failedBeforePlay(_, .superseded)):
        return true
    default:
        return false
    }
}

// MARK: - Seams

/// Which wait a deadline is for. The production scheduler adds the matching
/// constant to the clock; a test hands back whatever instant makes the
/// branch under test deterministic.
enum DiscoverWait: Equatable {
    /// Rule 1's timed first wait, after which the startup toast is posted.
    case admissionToast
    /// Rule 2's wait for a still-running launch sweep.
    case exitLaunchSweep
    /// Readiness polling after the create.
    case readiness
    /// Confirmation polling after the play.
    case confirmation
}

/// Three different waits, kept distinct on purpose (design §3.6): `now()` for
/// elapsed time, `delay(until:)` for the sleeps between polls (a sleep, never
/// a condition wait), and `deadline(for:)` supplying the instants handed to
/// the coordinator's own `NSCondition.wait(until:)`.
struct DiscoverScheduler {
    var now: () -> Date
    var deadline: (DiscoverWait) -> Date
    var delay: (Date) -> Void

    static let admissionToastDelay: TimeInterval = 1
    static let exitLaunchSweepWait: TimeInterval = 2
    static let readinessTimeout: TimeInterval = 20
    static let readinessCadence: TimeInterval = 0.5
    static let confirmationBound: TimeInterval = 3
    static let confirmationCadence: TimeInterval = 0.3
    /// SpanDAC data only. A playlist SpanDAC has just made answers with no
    /// persistent ID for a few seconds (observed live: a few seconds after the
    /// create, the same ensure returned it). The same ensure, same name, is
    /// re-sent at this cadence until the ID arrives or the window closes.
    /// CHOSEN values: about once a second, for at most ten seconds.
    static let aliasCadence: TimeInterval = 1
    static let aliasWindow: TimeInterval = 10

    static func interval(for wait: DiscoverWait) -> TimeInterval {
        switch wait {
        case .admissionToast: return admissionToastDelay
        case .exitLaunchSweep: return exitLaunchSweepWait
        case .readiness: return readinessTimeout
        case .confirmation: return confirmationBound
        }
    }

    static let live = DiscoverScheduler(
        now: Date.init,
        deadline: { Date().addingTimeInterval(interval(for: $0)) },
        delay: { until in
            let seconds = until.timeIntervalSinceNow
            if seconds > 0 { Thread.sleep(forTimeInterval: seconds) }
        })
}

/// What the coordinator asks the shell to show. Posting is a seam so tests
/// can assert exactly which toasts a path earns, and when.
enum DiscoverToast: Equatable {
    case outcome(DiscoverPlayOutcome, title: String)
    /// Rule 1's explanation for a key that has not acted yet.
    case startupCleanup
    /// A play on Apple's own copy is still getting ready: what it is doing now.
    case progress(String)
}

let discoverStartupCleanupToastText = "Finishing startup cleanup…"

/// The token a confirmation read returns when, inside AppleScript, the player
/// state is `nowPlayingReadyState` AND the current playlist is the named
/// container. Anything else is `notyet`. Fixed tokens rather than a delimited
/// payload, because the container name carries a user-controlled title.
let discoverConfirmedToken = "confirmed"
let discoverNotYetToken = "notyet"

/// Per-read backend timeout for a confirmation read. Short, so one
/// in-progress read can overrun the nominal bound by at most this much
/// (design §3.4: worst case about eight seconds, ordinarily one or two reads).
let discoverConfirmationReadTimeout: TimeInterval = 5

/// One confirmation read, as text. Both reads are inside `try`, so a failed
/// read is `notyet` and polling continues; an unreadable context is never
/// confirmation. The comparison happens inside AppleScript.
func discoverConfirmationScript(playlistName: String) -> String {
    let esc = escapeAppleScriptString(playlistName)
    return """
        set stateText to ""
        set ctxName to ""
        try
            set stateText to player state as text
        end try
        try
            set ctxName to name of current playlist
        end try
        if stateText is "\(nowPlayingReadyState)" and ctxName is "\(esc)" then return "\(discoverConfirmedToken)"
        return "\(discoverNotYetToken)"
        """
}

/// Maps a thrown create to the outcome the user sees. A missing or expired
/// user token is the sign-in toast, exactly as before; anything else is the
/// create failure with its message.
func discoverCreateFailureOutcome(_ error: Error) -> DiscoverPlayOutcome {
    if isExpiredToken(error) { return .needsSignIn }
    if let auth = error as? AuthError, case .userTokenRequired = auth { return .needsSignIn }
    return .createFailed(error.localizedDescription)
}

/// The one honest toast each outcome earns. Never a success message for
/// anything but `.playing`: the point of resolving the outcome first is to
/// not claim playback started when it did not.
func discoverToastMessage(for outcome: DiscoverPlayOutcome, title: String) -> (text: String, isError: Bool) {
    switch outcome {
    case .playing(let playedTitle):
        return ("Playing \(playedTitle)", false)
    case .needsSignIn:
        return ("Sign in to play Discover music (music auth setup).", true)
    case .notReady:
        return ("'\(title)' is still loading — try again in a moment.", true)
    case .createFailed(let message):
        return ("Couldn't start '\(title)': \(message)", true)
    case .playFailed(let message):
        return ("Couldn't play '\(title)': \(message)", true)
    case .outcomeUnknown:
        return (discoverOutcomeUnknownText, true)
    case .refused(let message):
        return (message, true)
    }
}

// MARK: - Outcomes

/// `libraryOpsNotOffered`: SpanDAC data only, the connected SpanDAC does not
/// advertise the library ops, so nothing was minted or sent.
/// `selectionChanged`: SpanDAC data only, MusicTUI did not have SpanDAC data
/// on its own output when the play began, so nothing was minted or sent.
/// `preflight`: Apple's own copy only, the rows could not be played from here
/// (a missing or unreadable length, or a cursor outside them), so nothing was
/// minted or sent. `busy`: another copy play holds the one slot.
enum DiscoverRefusal: Equatable {
    case exiting, libraryOpsNotOffered, selectionChanged, preflight, busy
    /// R1: no consent to the library add the container would make. Refused
    /// before minting; nothing was sent.
    case needsLibraryConsent
}

enum DiscoverPlayRequestOutcome: Equatable {
    /// Refused before minting: no name, no create, no footprint in Music.
    case refused(DiscoverRefusal)
    /// The transaction reached a terminal state.
    case completed(DiscoverTransactionState)
}

/// Phase A's answer for a play on Apple's own copy: the one slot, and the
/// request it was taken for.
struct DiscoverCopyReservation: Equatable { let slot: UUID; let request: DiscoverCopyRequest }

enum DiscoverCopyReserveOutcome: Equatable {
    case reserved(DiscoverCopyReservation), busy, exiting, notWired
}

enum DiscoverExitOutcome: Equatable {
    /// The exit sweep ran with these names protected (sorted).
    case swept(protected: [String])
    /// The launch sweep was still running at the deadline. By the lemma there
    /// were no transactions of ours to protect, so nothing is lost; the
    /// prior-session residue the launch sweep was collecting stays eligible
    /// for a later sweep.
    case skippedLaunchSweepStillRunning
}

// MARK: - Coordinator

final class DiscoverLifecycleCoordinator {
    struct Seams {
        var runSweep: (String) throws -> Void
        var create: (_ name: String, _ catalogIDs: [String]) throws -> Void
        var readCount: (_ name: String) -> Int
        var play: (_ scripts: [String]) throws -> Void
        /// Returns `discoverConfirmedToken` or anything else.
        var confirmRead: (_ name: String) -> String
        var post: (DiscoverToast) -> Void
        var scheduler: DiscoverScheduler
        /// Observation hook for tests: every transition, in order, outside
        /// the lock. Production leaves it nil.
        var onTransition: ((UUID, DiscoverTransactionState) -> Void)? = nil
        /// Ordering hook for tests, called UNDER the lock immediately before a
        /// request enters a condition wait in Rule 1. Because the caller holds
        /// the lock, anything the test does after this hook that needs the lock
        /// (such as `closeAdmission()`) cannot run until the request is inside
        /// the wait, which is what makes "woken by the broadcast" provable
        /// rather than assumed. Production leaves it nil.
        var onAdmissionWait: (() -> Void)? = nil
        /// The same ordering hook for Rule 2: called under the lock immediately
        /// before `finishExit()` waits on a running launch sweep. Production
        /// leaves it nil.
        var onExitWait: (() -> Void)? = nil
        /// Where the launch sweep body runs. Production: a global queue.
        var launchExecutor: (@escaping () -> Void) -> Void = { DispatchQueue.global().async(execute: $0) }
        /// SpanDAC data only: the track count of the container with this
        /// persistent ID (hex), read through AppleScript; 0 when unreadable.
        var readCountByPersistentID: (_ hex: String) -> Int = { _ in 0 }
        /// SpanDAC data only: `discoverConfirmationScript(persistentID:)`'s
        /// answer for this persistent ID (hex).
        var confirmReadByPersistentID: (_ hex: String) -> String = { _ in discoverNotYetToken }
        /// SpanDAC data only: the persistent IDs of the container's tracks, in
        /// the container's own order (the order it plays), for the container
        /// with this persistent ID (hex); nil when the read failed.
        var readContainerTrackIDsByPersistentID: (_ hex: String) -> [String]? = { _ in nil }
        /// SpanDAC data only: the identity read behind `verifyExactTracks`,
        /// for these persistent IDs (hex). Throws when the read failed.
        var readTracksByPersistentID: (_ hexes: [String]) throws -> [String: [HandoffTrackHit]] = { _ in
            throw ActionError(message: pickASpanDACOutput)
        }
        /// SpanDAC data only, READ-ONLY: the persistent IDs (hex) of every user
        /// playlist whose name is exactly `name` (`discoverAlbumFindContainerScript`);
        /// nil when the read failed. How a container made with no identity in
        /// the ensure's reply is found (review B3: the ensure is never re-sent).
        var findPlaylistsByName: (_ name: String) -> [String]? = { _ in nil }
        /// The journal replay, standing alone (`DiscoverLegacyRecovery.run`):
        /// the shell wires this and neither play below.
        var recovery: ((_ atLaunch: Bool) -> Void)? = nil
        /// Play from here on Apple's own copy of a playlist. Nil: not wired,
        /// and every reconcile call is a no-op.
        var copy: DiscoverCopySeams? = nil
        /// Play from here on a Discover ALBUM, with clean-up (album-cleanup
        /// A2). Nil: not wired; an album request is `.notWired` and reconcile
        /// leaves album entries untouched. Needs `copy` too: the album shares
        /// its journal, its slot and its watcher.
        var album: DiscoverAlbumSeams? = nil
    }

    /// SpanDAC data only: the play attempt whose container name is in use. The
    /// name is the token (`__discover__ <uuid> — <title>`): minted ONCE per
    /// attempt and recorded here and in the transaction table BEFORE the first
    /// request carries it. It is kept until the attempt ends in a confirmed
    /// failure or a completed play; while it is `unknownOutcome`, every SpanDAC
    /// play request resumes it with the same name rather than minting another.
    private struct SpanDACAttempt {
        let id: UUID
        let name: String
        let title: String
        let catalogIDs: [String]
        let disableShuffle: Bool
    }

    private let condition = NSCondition()
    private let seams: Seams
    // All three guarded by `condition`.
    private var admissionState: DiscoverAdmission = .open
    private var launchSweepState: DiscoverLaunchSweep = .notStarted
    private var transactionTable: [UUID: DiscoverTransactionState] = [:]
    private var spandacAttempt: SpanDACAttempt?
    /// The one copy-play slot, guarded by `condition` too. Taken in phase A,
    /// given back by every exit of phase B. It is NOT the transaction table:
    /// reserving registers nothing there, so Rule 1's lemma still holds.
    private var copySlot: UUID?

    init(seams: Seams) { self.seams = seams }

    // Read-only views for tests and diagnostics, taken under the lock.
    var admission: DiscoverAdmission { condition.lock(); defer { condition.unlock() }; return admissionState }
    var launchSweep: DiscoverLaunchSweep { condition.lock(); defer { condition.unlock() }; return launchSweepState }
    var transactions: [UUID: DiscoverTransactionState] { condition.lock(); defer { condition.unlock() }; return transactionTable }

    /// Design §3.1: derived, never stored. Caller holds the lock.
    private func protectedNamesLocked() -> [String] {
        transactionTable.values.filter { $0.isProtected }.map { $0.name }.sorted()
    }

    var protectedNames: [String] { condition.lock(); defer { condition.unlock() }; return protectedNamesLocked() }

    /// The token of the SpanDAC attempt still in use, if any. For tests.
    var spandacAttemptName: String? { condition.lock(); defer { condition.unlock() }; return spandacAttempt?.name }

    // MARK: Launch sweep

    /// Marks the launch sweep running BEFORE returning, then hands the body to
    /// the executor. The mark is synchronous so a request arriving on the next
    /// line already waits on it; the body is off the caller so a slow Music
    /// does not delay first paint.
    func startLaunchSweep() {
        condition.lock()
        guard launchSweepState == .notStarted else { condition.unlock(); return }
        launchSweepState = .running
        condition.unlock()
        seams.launchExecutor { [self] in
            let outcome: DiscoverSweepOutcome
            do {
                try seams.runSweep(discoverSweepScript())
                outcome = .swept
            } catch {
                outcome = .failed(error.localizedDescription)
            }
            // Before the sweep is marked finished, so admission (Rule 1)
            // waits for the journal replay too.
            reconcileCopies(atLaunch: true)
            completeLaunchSweep(outcome)
        }
    }

    /// `finished` is entered exactly once, whatever the outcome, and the
    /// condition is broadcast so both a waiting request (Rule 1) and a
    /// waiting exit (Rule 2) wake.
    func completeLaunchSweep(_ outcome: DiscoverSweepOutcome) {
        condition.lock()
        defer { condition.unlock() }
        guard !launchSweepState.isFinished else { return }
        launchSweepState = .finished(outcome)
        condition.broadcast()
    }

    // MARK: Rule 1: admission

    /// The single entry point for a Discover play. Runs the whole transaction
    /// on the calling thread (the shell's serial action queue) and returns its
    /// terminal state, or a refusal that left no footprint.
    func requestPlay(title: String, catalogIDs: [String], disableShuffle: Bool) -> DiscoverPlayRequestOutcome {
        guard let (id, name) = admit(title: title) else { return .refused(.exiting) }
        reconcileCopies(atLaunch: false)
        return .completed(run(id: id, name: name, title: title,
                              catalogIDs: catalogIDs, disableShuffle: disableShuffle))
    }

    /// Waits for admission and mints under the lock. Returns nil when refused.
    private func admit(title: String) -> (UUID, String)? {
        condition.lock()
        guard awaitAdmissionLocked() else { condition.unlock(); return nil }
        let (id, name) = mintLocked(title: title)
        condition.unlock()
        seams.onTransition?(id, .minted(name))
        return (id, name)
    }

    /// Rule 1's wait. The caller holds the lock and still holds it on return.
    /// False when admission is closed.
    private func awaitAdmissionLocked() -> Bool {
        var toasted = false
        while true {
            if admissionState == .closed { return false }
            if launchSweepState.isFinished { return true }
            seams.onAdmissionWait?()
            if toasted {
                // Untimed: only the broadcast (completion or closure) ends it.
                condition.wait()
                continue
            }
            let woke = condition.wait(until: seams.scheduler.deadline(.admissionToast))
            if !woke && !launchSweepState.isFinished && admissionState == .open {
                // Timed out with the sweep still running: explain the delay
                // once, then wait untimed for the broadcast.
                condition.unlock()
                seams.post(.startupCleanup)
                condition.lock()
                toasted = true
            }
        }
    }

    /// Mints a name and records it as `minted`. Caller holds the lock.
    private func mintLocked(title: String) -> (UUID, String) {
        let id = UUID()
        let name = discoverPlaylistPrefix + id.uuidString + discoverPlaylistNameSeparator + title
        transactionTable[id] = .minted(name)
        return (id, name)
    }

    // MARK: SpanDAC data: the container made by SpanDAC on this Mac

    /// A Discover play on the MusicTUI output with SpanDAC as MusicTUI's data
    /// source (score C-ADD). Admission, the readiness and confirmation cadence
    /// and the sweeps are the shipped ones; three things differ:
    ///
    /// 1. The container is ensured by SpanDAC (`library.ensurePlaylist`) under
    ///    a client-generated name, minted once per attempt and recorded before
    ///    the first request.
    /// 2. It is read, played and confirmed by the persistent ID SpanDAC
    ///    returned, never by a name search. A playlist just made may answer
    ///    without that ID: the same ensure, same name, is re-sent about once a
    ///    second for up to ten seconds until it arrives. No ID in time, or a
    ///    container that does not hold exactly the expected tracks in the
    ///    expected order, plays nothing; neither does a routing stamp that
    ///    moved since the request began, read again just before the play.
    /// 3. A request whose outcome is unknown leaves the attempt in
    ///    `unknownOutcome`, protected, and nothing retries by itself. The next
    ///    request, which only a person's Enter makes, resumes that attempt and
    ///    re-sends the SAME name: SpanDAC then finds the one playlist instead
    ///    of making a second. A new name is minted only after a confirmed
    ///    failure or a completed play.
    ///
    /// The web service is never used here, and no developer key is read.
    ///
    /// **R1 (2026-12-20).** Making this container adds every song in it to the
    /// library, so it needs `consent`: a yes to creating a temporary container
    /// (`LibraryWriteDestination.temporaryContainer(prefix:
    /// discoverPlaylistPrefix)`) seeded with exactly `catalogIDs`. Nil refuses
    /// before anything is minted or sent. This is legacy machinery (plan
    /// class d): no production caller passes a consent, and Phase 3 removes it.
    func requestSpanDACPlay(title: String, catalogIDs: [String], disableShuffle: Bool,
                            library: SpanDACLibraryAdding,
                            consent: LibraryAddConsent?,
                            currentStamp: @escaping () -> MusicTUIHandoffStamp?) -> DiscoverPlayRequestOutcome {
        guard let consent else {
            seams.post(.outcome(.refused(libraryConsentRequiredLine(
                discoverContainerConsentRequest(title: title, catalogIDs: catalogIDs))), title: title))
            return .refused(.needsLibraryConsent)
        }
        guard library.canAdd else {
            seams.post(.outcome(.refused(library.offersLibraryReads ? updateCompanionToAddFromHere
                                                                    : updateSpanDACToPlayOnMusicTUI), title: title))
            return .refused(.libraryOpsNotOffered)
        }
        // The stamp at entry, read again just before the one sound mutation.
        guard let entryStamp = currentStamp() else {
            seams.post(.outcome(.refused(sourceChangedNothingPlayed), title: title))
            return .refused(.selectionChanged)
        }
        condition.lock()
        guard awaitAdmissionLocked() else { condition.unlock(); return .refused(.exiting) }
        // R1: the consent must cover the ensure this request will send. A
        // pending attempt (unknown outcome) is resumed with ITS name and
        // tracks, so a yes given for another row does not cover it: refused,
        // and the attempt stays pending, protected, for a matching request.
        let wouldSend: LibraryWrite = spandacAttempt.map { .createPlaylist($0.name, ids: $0.catalogIDs) }
            ?? .createPlaylist(discoverPlaylistPrefix, ids: catalogIDs)
        guard consent.permits(wouldSend) else {
            condition.unlock()
            seams.post(.outcome(.refused(libraryConsentRequiredLine(
                discoverContainerConsentRequest(title: title, catalogIDs: catalogIDs))), title: title))
            return .refused(.needsLibraryConsent)
        }
        let attempt: SpanDACAttempt
        let minted: Bool
        if let pending = spandacAttempt {
            // Resume: the same token, never a second one.
            attempt = pending
            minted = false
        } else {
            let (id, name) = mintLocked(title: title)
            attempt = SpanDACAttempt(id: id, name: name, title: title, catalogIDs: catalogIDs,
                                     disableShuffle: disableShuffle)
            spandacAttempt = attempt
            minted = true
        }
        condition.unlock()
        if minted { seams.onTransition?(attempt.id, .minted(attempt.name)) }
        reconcileCopies(atLaunch: false)
        return .completed(runSpanDAC(attempt, library: library, consent: consent,
                                     stampUnchanged: { currentStamp() == entryStamp }))
    }

    /// Ends the attempt in `state`: its token is spent, so the next request
    /// mints anew.
    private func finish(_ id: UUID, _ state: DiscoverTransactionState) -> DiscoverTransactionState {
        transition(id, to: state)
        return spent(id, state)
    }

    /// The attempt already reached `state`; spend its token.
    private func spent(_ id: UUID, _ state: DiscoverTransactionState) -> DiscoverTransactionState {
        condition.lock()
        if spandacAttempt?.id == id { spandacAttempt = nil }
        condition.unlock()
        return state
    }

    private func runSpanDAC(_ attempt: SpanDACAttempt, library: SpanDACLibraryAdding, consent: LibraryAddConsent,
                            stampUnchanged: @escaping () -> Bool) -> DiscoverTransactionState {
        let id = attempt.id, name = attempt.name, title = attempt.title

        let ensured: (created: Bool, id: String, alias: String?)
        do {
            ensured = try library.ensurePlaylist(name: name, catalogueIDs: attempt.catalogIDs, consent: consent)
        } catch SpanDACLibraryOpError.outcomeUnknown {
            // The attempt and its token stay; nothing is re-sent by itself.
            transition(id, to: .unknownOutcome(name))
            seams.post(.outcome(.outcomeUnknown, title: title))
            return .unknownOutcome(name)
        } catch {
            // Confirmed: SpanDAC or Apple refused, or nothing was sent.
            let state = finish(id, .failedBeforePlay(name, .create))
            seams.post(.outcome(spandacCreateFailureOutcome(error), title: title))
            return state
        }
        transition(id, to: .created(name))

        // Play by identity only. A playlist just made may answer without its
        // persistent ID for a few seconds: it is looked up READ-ONLY by its
        // exact minted name until it shows (the ensure is never re-sent,
        // review B3). None in time: nothing plays, and the container, now
        // unprotected, is left for the sweep.
        let found: String? = ensured.alias.map { persistentIDHex(fromAlias: $0) } ?? awaitIdentity(name: name)
        guard let hex = found else {
            let state = finish(id, .failedBeforePlay(name, .identity))
            seams.post(.outcome(.refused(pickASpanDACOutput), title: title))
            return state
        }
        let seams = self.seams
        let state = readyPlayConfirm(
            id: id, name: name, title: title, expected: attempt.catalogIDs.count,
            readCount: { seams.readCountByPersistentID(hex) },
            beforePlay: {
                // Exactly the expected tracks, in the order they will play,
                // then the stamp, last, just before the sound mutation.
                guard discoverContainerHoldsExactly(
                    catalogIDs: attempt.catalogIDs, containerHex: hex, library: library,
                    tracks: ClosurePersistentIDReader(read: seams.readTracksByPersistentID),
                    containerTrackIDs: seams.readContainerTrackIDsByPersistentID) else {
                    return (.identity, .refused(pickASpanDACOutput))
                }
                guard stampUnchanged() else { return (.selectionChanged, .refused(sourceChangedNothingPlayed)) }
                return nil
            },
            scripts: discoverPlayScripts(persistentID: hex, disableShuffle: attempt.disableShuffle),
            confirmRead: { seams.confirmReadByPersistentID(hex) })
        return spent(id, state)
    }

    /// Finds the container just made, READ-ONLY, by its exact minted name,
    /// every `aliasCadence` for at most `aliasWindow`, until exactly one user
    /// playlist has the name: its persistent ID (hex). More than one ends the
    /// wait at once (it is not provably this attempt's); none yet, or a read
    /// that failed, waits for the next look.
    ///
    /// Review B3: this used to RE-SEND the same ensure under the consent the
    /// first ensure spent (`authorizeResend`), which made a spent consent
    /// authorise further writes. Nothing is written here now.
    private func awaitIdentity(name: String) -> String? {
        let scheduler = seams.scheduler
        let deadline = scheduler.now().addingTimeInterval(DiscoverScheduler.aliasWindow)
        while true {
            let next = scheduler.now().addingTimeInterval(DiscoverScheduler.aliasCadence)
            if next > deadline { return nil }
            scheduler.delay(next)
            guard let hexes = seams.findPlaylistsByName(name) else { continue }
            if hexes.count > 1 { return nil }
            if let hex = hexes.first { return hex }
        }
    }

    private func transition(_ id: UUID, to state: DiscoverTransactionState) {
        condition.lock()
        if let current = transactionTable[id] {
            assert(discoverTransitionIsLegal(from: current, to: state),
                   "illegal Discover transition \(current) -> \(state)")
        }
        transactionTable[id] = state
        condition.unlock()
        seams.onTransition?(id, state)
    }

    // MARK: Stages (design §3.6)

    private func run(id: UUID, name: String, title: String,
                     catalogIDs: [String], disableShuffle: Bool) -> DiscoverTransactionState {
        // Create and seed in one request. The id it returns is not needed:
        // readiness polls by NAME through AppleScript, and playback plays the
        // playlist by name too.
        do {
            try seams.create(name, catalogIDs)
        } catch {
            let state = DiscoverTransactionState.failedBeforePlay(name, .create)
            transition(id, to: state)
            seams.post(.outcome(discoverCreateFailureOutcome(error), title: title))
            return state
        }
        transition(id, to: .created(name))
        return readyPlayConfirm(id: id, name: name, title: title, expected: catalogIDs.count,
                                readCount: { self.seams.readCount(name) },
                                scripts: discoverPlayScripts(playlistName: name, disableShuffle: disableShuffle),
                                confirmRead: { self.seams.confirmRead(name) })
    }

    /// Readiness, play and confirmation, from `created` to a terminal state.
    /// The container is addressed only through the three closures: by name on
    /// the shipped path, by persistent ID with SpanDAC data.
    ///
    /// `beforePlay` runs once readiness is reached and before the play: nil
    /// lets it play; a stage and outcome end it there, before anything plays.
    private func readyPlayConfirm(id: UUID, name: String, title: String, expected: Int,
                                  readCount: () -> Int,
                                  beforePlay: () -> (DiscoverFailureStage, DiscoverPlayOutcome)? = { nil },
                                  scripts: [String],
                                  confirmRead: () -> String) -> DiscoverTransactionState {
        let scheduler = seams.scheduler

        // Readiness: library adds return 202 and materialise asynchronously.
        let start = scheduler.now()
        pollLoop: while true {
            let observed = readCount()
            let elapsed = scheduler.now().timeIntervalSince(start)
            switch discoverReadiness(observed: observed, expected: expected,
                                     elapsed: elapsed, timeout: DiscoverScheduler.readinessTimeout) {
            case .ready:
                break pollLoop
            case .timedOut:
                let state = DiscoverTransactionState.failedBeforePlay(name, .readiness)
                transition(id, to: state)
                seams.post(.outcome(.notReady, title: title))
                return state
            case .wait:
                scheduler.delay(scheduler.now().addingTimeInterval(DiscoverScheduler.readinessCadence))
            }
        }
        if let (stage, outcome) = beforePlay() {
            let state = DiscoverTransactionState.failedBeforePlay(name, stage)
            transition(id, to: state)
            seams.post(.outcome(outcome, title: title))
            return state
        }
        transition(id, to: .ready(name))

        // Play the playlist itself, never a track position within it (see
        // `discoverPlayScripts`). A thrown play is AMBIGUOUS: Music may have
        // accepted the command, so the container stays protected.
        do {
            try seams.play(scripts)
        } catch {
            let state = DiscoverTransactionState.playAmbiguous(name)
            transition(id, to: state)
            seams.post(.outcome(.playFailed(error.localizedDescription), title: title))
            return state
        }
        transition(id, to: .playIssued(name))
        // The toast is unchanged from before: posted as soon as the play
        // returns, before confirmation (design §3.4, timing made explicit).
        seams.post(.outcome(.playing(title: title), title: title))

        // Rule 3: confirmation, against an absolute deadline, at the `now`
        // command's cadence. Each read compares inside AppleScript.
        // A read is never SCHEDULED past the deadline, so the count is bounded
        // by the cadence: at 0.3s over 3s that is eleven reads at most
        // (t = 0, 0.3, …, 3.0), ordinarily one or two.
        let deadline = scheduler.deadline(.confirmation)
        while true {
            if confirmRead() == discoverConfirmedToken {
                let state = DiscoverTransactionState.confirmedPlaying(name)
                transition(id, to: state)
                return state
            }
            let next = scheduler.now().addingTimeInterval(DiscoverScheduler.confirmationCadence)
            if next > deadline {
                let state = DiscoverTransactionState.unconfirmed(name)
                transition(id, to: state)
                return state
            }
            scheduler.delay(next)
        }
    }

    // MARK: Apple's own copy of a playlist: play from here, in two phases

    /// Replays the copy journal. A no-op when neither recovery nor the copy
    /// path is wired.
    private func reconcileCopies(atLaunch: Bool) {
        if let recovery = seams.recovery { return recovery(atLaunch) }
        guard let copy = seams.copy else { return }
        DiscoverCopyReconciler(copy: copy.recovery, post: seams.post, albumReplay: seams.album?.replay)
            .run(atLaunch: atLaunch)
    }

    /// PHASE A. Never blocks; safe inside the routing boundary. Takes the one
    /// copy-play slot. It does not mint, does not touch the transaction table,
    /// reads no file and sends nothing.
    func reserveCopyPlay(_ request: DiscoverCopyRequest) -> DiscoverCopyReserveOutcome {
        condition.lock()
        defer { condition.unlock() }
        guard seams.copy != nil else { return .notWired }
        if request.kind == .albumContainer && seams.album == nil { return .notWired }
        guard admissionState == .open else { return .exiting }
        guard copySlot == nil else { return .busy }
        let slot = UUID()
        copySlot = slot
        return .reserved(DiscoverCopyReservation(slot: slot, request: request))
    }

    /// Gives the slot back when phase A failed after reserving.
    func cancelCopyPlay(_ reservation: DiscoverCopyReservation) {
        condition.lock()
        if copySlot == reservation.slot { copySlot = nil }
        condition.unlock()
    }

    /// For tests: whether the copy-play slot is taken.
    var copyPlaySlotIsHeld: Bool { condition.lock(); defer { condition.unlock() }; return copySlot != nil }

    /// PHASE B. Outside the routing boundary, synchronously on the caller's
    /// thread: preflight (S0a), Rule 1, reconcile, then the transaction, which
    /// reaches the routing boundary only through `gate`. Every exit gives the
    /// slot back.
    func runCopyPlay(_ reservation: DiscoverCopyReservation,
                     gate: @escaping DiscoverCopyGate) -> DiscoverPlayRequestOutcome {
        defer { cancelCopyPlay(reservation) }
        let request = reservation.request
        condition.lock()
        let holdsSlot = copySlot == reservation.slot
        condition.unlock()
        // A reservation that is not the one holding the slot is not a play.
        guard let copy = seams.copy, holdsSlot else { return .refused(.busy) }
        // R1: a copy or an album container adds to the library. Without the
        // person's yes, refused here: before the capability read, the mint and
        // any journal write.
        guard request.consent != nil else {
            seams.post(.outcome(.refused(libraryConsentRequiredLine(discoverCopyConsentRequest(request))),
                                title: request.playlistTitle))
            return .refused(.needsLibraryConsent)
        }
        if request.kind == .albumContainer { return runAlbumPlay(request, copy: copy, gate: gate) }

        // S0a. The capability read is a socket round trip, which is why it is
        // here and not in phase A.
        let ops = copy.ops()
        if let refusal = discoverCopyPreflightRefusal(ops: ops, request: request, post: seams.post) {
            return .refused(refusal)
        }

        // Rule 1, then the mint.
        condition.lock()
        guard awaitAdmissionLocked() else { condition.unlock(); return .refused(.exiting) }
        let id = UUID()
        let token = discoverCopyToken(id)
        transactionTable[id] = .minted(token)
        condition.unlock()
        seams.onTransition?(id, .minted(token))

        reconcileCopies(atLaunch: false)

        let transaction = DiscoverCopyTransaction(
            copy: copy, post: seams.post,
            transition: { [self] state in transition(id, to: state) })
        return .completed(transaction.run(token: token, txn: id.uuidString, request: request,
                                          ops: ops, gate: gate))
    }

    /// Phase B for an album (album-cleanup A2, design 4.3), holding the same
    /// slot as a copy play, so the two are mutually busy. S0a, Rule 1, the
    /// mint (so the table protects the container's name from both sweeps from
    /// the first moment), reconcile, then the album transaction. One relations
    /// reader and one library per play: the capability read and S1-S2 ask the
    /// same one; the identity wait looks the container up by name, read-only.
    private func runAlbumPlay(_ request: DiscoverCopyRequest, copy: DiscoverCopySeams,
                              gate: @escaping DiscoverCopyGate) -> DiscoverPlayRequestOutcome {
        // Unreachable: `reserveCopyPlay` answers `.notWired` for an album without these seams.
        guard let wired = seams.album else { return .refused(.busy) }
        let relations = wired.relations()

        // S0a: no write, no journal write, no op beyond the capability read.
        if let refusal = discoverAlbumPreflightRefusal(relations: relations, request: request,
                                                       journal: copy.journal, now: copy.now(),
                                                       post: seams.post) {
            return .refused(refusal)
        }

        // Rule 1, then the mint: the container name is the transaction token.
        condition.lock()
        guard awaitAdmissionLocked() else { condition.unlock(); return .refused(.exiting) }
        let (id, name) = mintLocked(title: request.playlistTitle)
        condition.unlock()
        seams.onTransition?(id, .minted(name))

        reconcileCopies(atLaunch: false)

        let library = wired.library()
        var album = wired
        album.relations = { relations }
        album.library = { library }
        let transaction = DiscoverAlbumTransaction(
            copy: copy, album: album, post: seams.post,
            transition: { [self] state in transition(id, to: state) },
            awaitIdentity: { [self] name in awaitIdentity(name: name) })
        return .completed(transaction.run(name: name, txn: id.uuidString, request: request, gate: gate))
    }

    // MARK: Rule 2: exit, two phases

    /// Phase 1, the FIRST statement of the exit `defer`, ahead of
    /// `poller.stop()`. Synchronous, no waiting. Any request waiting in Rule 1
    /// wakes and is refused without minting; any later request is refused at
    /// its first check.
    func closeAdmission() {
        condition.lock()
        admissionState = .closed
        condition.broadcast()
        condition.unlock()
    }

    /// Phase 2, at the old sweep line, after the poller is confirmed stopped.
    /// Waits briefly for a still-running launch sweep (releasing the lock so
    /// its completion can wake us), snapshots the protected names, and runs
    /// the exit sweep with them baked in. Never waits on a play transaction.
    @discardableResult
    func finishExit() -> DiscoverExitOutcome {
        condition.lock()
        // Defensive: phase 1 should already have run. Idempotent, and it
        // broadcasts too, so a request waiting in Rule 1 is released even if
        // a caller skipped `closeAdmission()` (Codex M1).
        admissionState = .closed
        condition.broadcast()
        let deadline = seams.scheduler.deadline(.exitLaunchSweep)
        while launchSweepState.isRunning {
            seams.onExitWait?()
            let woke = condition.wait(until: deadline)
            if !woke && launchSweepState.isRunning {
                condition.unlock()
                return .skippedLaunchSweepStillRunning
            }
        }
        let protected = protectedNamesLocked()
        condition.unlock()
        // Transactions still in flight are NOT marked here: the action thread
        // may be transitioning concurrently and a state written here would be
        // schedule-sensitive. The snapshot is exact; that is what tests assert.
        try? seams.runSweep(discoverSweepScript(protectedNames: protected))
        return .swept(protected: protected)
    }
}

/// The outcome a CONFIRMED SpanDAC container failure shows. A SpanDAC that
/// does not offer the op says to update it; anything else is the create
/// failure with SpanDAC's own sentence.
func spandacCreateFailureOutcome(_ error: Error) -> DiscoverPlayOutcome {
    switch error {
    case SpanDACLibraryOpError.notOffered: return .refused(updateSpanDACToPlayOnMusicTUI)
    case SpanDACLibraryOpError.failed(let detail): return .createFailed(detail)
    default: return .createFailed(error.localizedDescription)
    }
}

// MARK: - Production wiring

/// Track count of a (possibly not-yet-visible) playlist, read through
/// AppleScript. A failed script or a playlist AppleScript can't see yet both
/// read as 0, which is safe: `discoverReadiness` treats 0 as "not ready" and
/// keeps polling until the timeout, never falsely claiming readiness.
func discoverReadPlaylistTrackCount(name: String, backend: AppleScriptBackend) -> Int {
    let esc = escapeAppleScriptString(name)
    guard let raw = try? backend.runMusicBlocking("return (count of tracks of playlist \"\(esc)\") as text")
    else { return 0 }
    return Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
}

/// The coordinator with its live seams. Every seam runs on whichever thread
/// calls it (the action queue for a play, a global queue for the launch
/// sweep, the main thread for the exit sweep) and blocks it with `syncRun`,
/// exactly as the code it replaces did. The REST backend is resolved per
/// create rather than held, because it is per-token and the tokens can
/// change under a running TUI; without both tokens the create refuses with
/// the sign-in outcome, the same gate `DiscoverScene` applies before asking.
/// The production toast poster: every error outcome means the play did not
/// start, so it stays until the next state change; progress lasts 60 s.
func discoverToastPoster(status: StatusStore) -> (DiscoverToast) -> Void {
    return { toast in
        switch toast {
        case .startupCleanup:
            status.post(discoverStartupCleanupToastText)
        case .outcome(let outcome, let title):
            let m = discoverToastMessage(for: outcome, title: title)
            // Every error outcome means the play did not start: it stays.
            status.post(m.text, error: m.isError, untilStateChange: m.isError)
        case .progress(let text):
            status.post(text, ttl: 60)
        }
    }
}

func makeDiscoverLifecycleCoordinator(backend: AppleScriptBackend, status: StatusStore,
                                      recovery: ((_ atLaunch: Bool) -> Void)? = nil,
                                      copy: DiscoverCopySeams? = nil,
                                      album: DiscoverAlbumSeams? = nil) -> DiscoverLifecycleCoordinator {
    var seams = DiscoverLifecycleCoordinator.Seams(
        runSweep: { script in
            _ = try backend.runMusicBlocking(script)
        },
        create: { name, ids in
            // The web-data container (class d, legacy): `requestPlay` has no
            // production caller (Discover's `.shipped` path refuses, N3), and
            // nothing here can hold the person's yes to the add it would make
            // (R1), so it refuses before any request. Phase 3 removes it.
            throw LibraryAddConsentError.required(discoverContainerConsentRequest(title: name, catalogIDs: ids))
        },
        readCount: { name in discoverReadPlaylistTrackCount(name: name, backend: backend) },
        play: { scripts in
            for script in scripts {
                _ = try backend.runMusicBlocking(script)
            }
        },
        confirmRead: { name in
            let script = discoverConfirmationScript(playlistName: name)
            let raw = try? backend.runMusicBlocking(script, timeout: discoverConfirmationReadTimeout)
            return raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? discoverNotYetToken
        },
        post: discoverToastPoster(status: status),
        scheduler: .live,
        readCountByPersistentID: { hex in
            guard let raw = try? backend.runMusicBlocking(discoverTrackCountScript(persistentID: hex))
            else { return 0 }
            return Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        },
        confirmReadByPersistentID: { hex in
            let script = discoverConfirmationScript(persistentID: hex)
            let raw = try? backend.runMusicBlocking(script, timeout: discoverConfirmationReadTimeout)
            return raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? discoverNotYetToken
        },
        readContainerTrackIDsByPersistentID: { hex in
            guard let raw = try? backend.runMusicBlocking(discoverContainerTrackIDsScript(persistentID: hex))
            else { return nil }
            return parseContainerTrackIDsInOrder(raw)
        },
        readTracksByPersistentID: { hexes in
            // CHOSEN: 60 s for one read of every track, as the hand-off's.
            try AppleScriptPersistentIDReader(run: { script in
                try backend.runMusicBlocking(script, timeout: 60)
            }).tracks(persistentIDs: hexes)
        },
        findPlaylistsByName: { name in
            parseDiscoverAlbumFoundContainers(try? backend.runMusicBlocking(discoverAlbumFindContainerScript(name: name)))
        })
    seams.recovery = recovery
    seams.copy = copy
    seams.album = album
    return DiscoverLifecycleCoordinator(seams: seams)
}

/// What making a Discover temporary container from `catalogIDs` would add
/// (R1): a playlist named under `discoverPlaylistPrefix`, seeded with the
/// songs, which adds them all. The counts are the ids'; the TUI prompt
/// recounts with `LibraryMembership` before asking.
func discoverContainerConsentRequest(title: String, catalogIDs: [String]) -> LibraryAddConsentRequest {
    LibraryAddConsentRequest(title: title, operation: .createPlaylist,
                             sideEffects: [.createsPlaylist, .addsSongsToLibrary], ids: catalogIDs,
                             destination: .temporaryContainer(prefix: discoverPlaylistPrefix),
                             addCount: distinctCount(catalogIDs))
}

/// What a Discover copy or album-container request would add (R1). A
/// playlist copy is Apple's library copy of the catalogue playlist; an album
/// is a temporary container seeded from the cursor row to the end. Counts are
/// the ids'; the prompt recounts with `LibraryMembership`.
func discoverCopyConsentRequest(_ request: DiscoverCopyRequest) -> LibraryAddConsentRequest {
    switch request.kind {
    case .albumContainer:
        let ids = request.rows.indices.contains(request.selected)
            ? request.rows[request.selected...].map(\.id) : []
        return discoverContainerConsentRequest(title: request.playlistTitle, catalogIDs: ids)
    case .playlistCopy:
        return LibraryAddConsentRequest(title: request.playlistTitle, operation: .addCatalogPlaylist,
                                        sideEffects: [.addsPlaylistToLibrary, .addsSongsToLibrary],
                                        ids: [request.playlistID], destination: .library,
                                        addCount: request.rows.count)
    }
}
