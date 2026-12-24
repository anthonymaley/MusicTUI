// tools/music/Sources/TUI/LibraryAddAndVerify.swift
//
// Adding songs the person agreed to add, then waiting until every one is in
// the library by identity (Option B plan §1.3, the 61-track bug). Shared by
// every Music.app output: AirPlay and the Mac's own output queue the verified
// songs in the app queue, the Mac DAC route hands them to `MacRouteSongPlay`.
//
// What changed from the first version (`playAlbumOnRoute`, 2026-11):
//   - a write-ahead record (`PendingLibraryAddsStore`) is durable BEFORE each
//     add, so a crash never leads to the same songs being added twice;
//   - the add goes in batches of `companionIDsPerBatch` (Companion takes at
//     most `companionMaxIDsPerCall` ids a call, review B5), each one marked
//     `sending` then `sent` in the record, all under the ONE consent he gave,
//     which is checked again before every batch (a newer play or a switch
//     stops the rest);
//   - lookup and verification errors are counted and said, never swallowed:
//     after `maxConsecutiveErrors` failed polls the wait stops with the text;
//     the local check tells "not in the library" from "couldn't read it" for
//     every track (review I4);
//   - Companion's lookups go in batches, and so does the local check: ONE
//     AppleScript checks a whole batch of persistent IDs
//     (`libraryAliasBatchVerificationScript`), its Apple Events bounded by
//     the time left before the deadline;
//   - nothing remembered is trusted: a persistent ID the record or Companion
//     gave earlier is checked again before it counts (review I3);
//   - the wait is monotonic (`ContinuousClock`), with a deadline of a base
//     plus a per-song allowance, capped, and says how far it has got:
//     "Waiting for 14 of 61 songs to appear in your library";
//   - at the deadline nothing is skipped silently: the caller offers "Play
//     available (47/61)" and "Check again" (D-B1);
//   - it stops as soon as `shouldStop` says the play was superseded or
//     cancelled (review I1), before any further add.
//
// Nothing here runs inside the routing coordinator's boundary: the caller
// reserves first and re-enters only for the final play.
import Foundation

// MARK: - The batched local check

/// What the batched check found for one persistent ID.
enum LibraryTrackCheck: String, Equatable {
    /// Exactly one library track carries it.
    case present = "1"
    /// No library track carries it (yet).
    case absent = "0"
    /// More than one does: never guessed between.
    case ambiguous = "M"
    /// The read for it failed.
    case unreadable = "E"
}

/// ONE read for many persistent IDs: for each, how many tracks of the library
/// playlist carry it. One line per ID, `hex<US>code`: `1` exactly one, `0`
/// none, `M` more than one, `E` the read failed. Only presence is returned,
/// never a name, so no title can be mistaken for a delimiter (review I4).
/// Addresses tracks by persistent ID only.
///
/// `timeout` bounds every Apple Event to the time left before the wait's
/// deadline (`with timeout`); a timeout ends the whole script with an error,
/// which the runner reports as a failed read, never as "absent".
///
/// Variable names are the ones `persistentIDVerificationScript` has run with
/// live, plus `hitCount`, `errText` and `errNum` (none is a Music term).
func libraryAliasBatchVerificationScript(_ hexes: [String], timeout: Int) -> String {
    let list = hexes.map { "\"\(escapeAppleScriptString($0))\"" }.joined(separator: ", ")
    return """
    set fs to (ASCII character 31)
    set out to ""
    with timeout of \(max(1, timeout)) seconds
        repeat with idRef in {\(list)}
            set pidText to contents of idRef
            try
                set hits to (every track of library playlist 1 whose persistent ID is pidText)
                set hitCount to (count of hits)
                if hitCount is 1 then
                    set out to out & pidText & fs & "1" & linefeed
                else if hitCount is 0 then
                    set out to out & pidText & fs & "0" & linefeed
                else
                    set out to out & pidText & fs & "M" & linefeed
                end if
            on error errText number errNum
                if errNum is -1712 then error errText number errNum
                set out to out & pidText & fs & "E" & linefeed
            end try
        end repeat
    end timeout
    return out
    """
}

/// Reads `libraryAliasBatchVerificationScript`'s lines: hex (uppercased) to
/// what was found. A line that is not exactly a hex and a known code is
/// dropped; an asked-for hex with no line is then `unreadable` (see
/// `verifyLibraryAliasesBatch`), never absent and never present.
func parseLibraryAliasBatchVerification(_ raw: String) -> [String: LibraryTrackCheck] {
    var out: [String: LibraryTrackCheck] = [:]
    for line in raw.components(separatedBy: "\n") where !line.isEmpty {
        let f = line.split(separator: asFieldSep, omittingEmptySubsequences: false).map(String.init)
        guard f.count == 2, f[0].count == 16, f[0].allSatisfy(\.isHexDigit),
              let check = LibraryTrackCheck(rawValue: f[1]) else { continue }
        out[f[0].uppercased()] = check
    }
    return out
}

/// Said when the batched check itself could not run.
let libraryCheckUnreadable = "MusicTUI couldn't read your library to check the songs."

/// Said when the check ran but some tracks could not be read, or one
/// identity was carried by more than one track.
func libraryCheckPartlyUnreadable(_ count: Int) -> String {
    "MusicTUI couldn't check \(count) song\(count == 1 ? "" : "s") in your library."
}

/// The batched check over a script runner, its Apple Events bounded by
/// `timeout` seconds. Every asked-for hex gets an answer: one the reply left
/// out is `unreadable`. Throws when the read itself failed.
///
/// The timeout is rounded DOWN to whole seconds (review round 2, I2), so the
/// script never gets more time than it was given; AppleScript's floor is one
/// second, and the wait never asks with less than that left.
func verifyLibraryAliasesBatch(_ hexes: [String], timeout: Double = 30,
                               run: ScriptRunner) throws -> [String: LibraryTrackCheck] {
    guard !hexes.isEmpty else { return [:] }
    let seconds = Int(max(1, timeout.rounded(.down)))
    guard let raw = run(libraryAliasBatchVerificationScript(hexes, timeout: seconds)) else {
        throw PendingLibraryAddsError(message: libraryCheckUnreadable)
    }
    let parsed = parseLibraryAliasBatchVerification(raw)
    var out: [String: LibraryTrackCheck] = [:]
    for hex in hexes { out[hex.uppercased()] = parsed[hex.uppercased()] ?? .unreadable }
    return out
}

// MARK: - The wait

/// A monotonic clock and a sleep. Live: `ContinuousClock`. Tests hand in one
/// that advances only when slept on.
struct LibraryArrivalClock {
    /// Seconds on a monotonic scale.
    var now: () -> Double
    var sleep: (Double) -> Void

    static var live: LibraryArrivalClock {
        let clock = ContinuousClock()
        let start = clock.now
        return LibraryArrivalClock(
            now: {
                let d = clock.now - start
                return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
            },
            sleep: { seconds in if seconds > 0 { Thread.sleep(forTimeInterval: seconds) } })
    }
}

/// How long to wait, how often to look, how much at once, and when to give up.
struct LibraryArrivalPolicy: Equatable {
    var base: Double = 10
    var perSong: Double = 0.5
    var cap: Double = 120
    var interval: Double = 1
    var lookupBatch = companionIDsPerBatch
    var verifyBatch = 100
    var maxConsecutiveErrors = 3

    /// Base plus the per-song allowance, capped.
    func deadline(songs: Int) -> Double { min(cap, base + perSong * Double(max(0, songs))) }
}

/// "Waiting for 14 of 61 songs to appear in your library"
func libraryArrivalProgressLine(waiting: Int, of total: Int) -> String {
    "Waiting for \(waiting) of \(total) song\(total == 1 ? "" : "s") to appear in your library"
}

/// What the wait came to. Maps are catalogue id to verified hex.
enum LibraryArrivalResult: Equatable {
    case complete([String: String])
    /// Every song verified, but writing what a poll learned to the record
    /// failed (review round 3, I2/I4): the songs play, and it is said.
    case completeRecordKept([String: String], why: String)
    /// The deadline passed with `waiting` (catalogue ids) not yet verified.
    case partial(found: [String: String], waiting: [String])
    /// `maxConsecutiveErrors` polls in a row failed; the last error's text.
    case failed(String)
    /// `shouldStop` said the play was superseded or cancelled.
    case stopped
}

/// The two reads the wait makes, where it says how it is going, and when to
/// stop early.
struct LibraryArrivalSeams {
    /// Companion's `slice.libraryLookup` for a batch: id to alias, nil when
    /// not (yet) in the library.
    var lookup: ([String]) throws -> [String: String?]
    /// The batched local check, its Apple Events bounded by the seconds
    /// given (the time left before the deadline).
    var verify: (_ hexes: [String], _ timeout: Double) throws -> [String: LibraryTrackCheck]
    var clock: LibraryArrivalClock
    var progress: (String) -> Void = { _ in }
    /// True once the play this wait serves was superseded or cancelled: the
    /// wait returns `.stopped` after its next look (read-only, recorded), and
    /// no further add is sent.
    var shouldStop: () -> Bool = { false }
}

/// Polls until every id in `ids` (the songs the play needs; repeats are
/// looked at once) is verified, the deadline passes, the reads keep failing,
/// or `shouldStop` (checked after each look, so the look that follows a
/// supersession still reconciles the record).
///
/// `hints`: a persistent ID (hex) per id from membership or the record. It is
/// a hint only: it counts once the check finds exactly one track with it, and
/// a hint the check finds on no track is dropped so Companion is asked again.
/// `record`: called after every poll with what changed, so the write-ahead
/// record keeps up; a record that cannot be written counts as a failed poll.
func waitForLibraryArrival(ids: [String], hints: [String: String],
                           seams: LibraryArrivalSeams, policy: LibraryArrivalPolicy = LibraryArrivalPolicy(),
                           record: ([String: PendingLibraryAddSong]) throws -> Void = { _ in }) throws
    -> LibraryArrivalResult {
    let wanted = orderedDistinct(ids)
    var hexByID = hints.filter { wanted.contains($0.key) }
    var verified: [String: String] = [:]
    let deadline = seams.clock.now() + policy.deadline(songs: wanted.count)
    /// Whether the budget is spent (review round 2, I2).
    func expired() -> Bool { seams.clock.now() >= deadline }
    var consecutiveErrors = 0
    /// A record write that failed on any poll (review round 3, I2/I4). Sticky:
    /// the record may then lack what that poll learned, so a finished wait
    /// says so rather than reporting a clean `.complete`.
    var recordFailure: String?
    while true {
        var changed: [String: PendingLibraryAddSong] = [:]
        var failure: String?
        // Review round 2, I2: the deadline is checked before and after every
        // read. A read starts only with budget left (a look that would start
        // already expired reads nothing), a verification is given only the
        // whole seconds left (never rounded up past the budget), and a look the
        // deadline cuts short ends the wait with what it has. A song counts as
        // verified only from a read that started within the budget.
        var cutShort = expired()

        // 1. Companion: an alias for every song with no persistent ID to check.
        let needAlias = wanted.filter { verified[$0] == nil && hexByID[$0] == nil }
        for chunk in needAlias.chunked(policy.lookupBatch) where !cutShort {
            if expired() { cutShort = true; break }
            defer { if expired() { cutShort = true } }
            do {
                for (id, alias) in try seams.lookup(chunk) {
                    guard let alias = alias ?? nil, let hex = persistentIDHex(fromAlias: alias),
                          hexByID[id] == nil else { continue }
                    hexByID[id] = hex
                    changed[id, default: PendingLibraryAddSong()].companionAlias = alias
                }
            } catch {
                failure = error.localizedDescription
                break
            }
        }

        // 2. AppleScript: every persistent ID not yet verified, in batches,
        //    each bounded by the time left.
        if failure == nil {
            var hexToID: [String: [String]] = [:]
            for id in wanted where verified[id] == nil {
                guard let hex = hexByID[id] else { continue }
                hexToID[hex, default: []].append(id)
            }
            var unreadable = 0
            for chunk in Array(hexToID.keys).sorted().chunked(policy.verifyBatch) where !cutShort {
                // Whole seconds left, rounded down; under one second there is
                // no budget for an Apple Event (AppleScript's floor is one).
                let left = (deadline - seams.clock.now()).rounded(.down)
                if left < 1 { cutShort = true; break }
                defer { if expired() { cutShort = true } }
                do {
                    let checks = try seams.verify(chunk, left)
                    for hex in chunk {
                        switch checks[hex] ?? .unreadable {
                        case .present:
                            for id in hexToID[hex] ?? [] {
                                verified[id] = hex
                                changed[id, default: PendingLibraryAddSong()].verifiedHex = hex
                            }
                        case .absent:
                            // Not (or no longer) a library track: ask Companion
                            // again rather than trust the old identity.
                            for id in hexToID[hex] ?? [] { hexByID[id] = nil }
                        case .ambiguous, .unreadable:
                            unreadable += hexToID[hex]?.count ?? 0
                        }
                    }
                } catch {
                    failure = error.localizedDescription
                    break
                }
            }
            if failure == nil, unreadable > 0 { failure = libraryCheckPartlyUnreadable(unreadable) }
        }

        if !changed.isEmpty {
            do {
                try record(changed)
            } catch let crash as SimulatedCrash {
                throw crash
            } catch {
                failure = failure ?? error.localizedDescription
                recordFailure = error.localizedDescription
            }
        }

        let waiting = wanted.filter { verified[$0] == nil }
        // Every song verified from reads that started inside the budget (a
        // read never starts once it is spent, and a poll that starts expired
        // reads nothing, so it cannot reach here with new songs): the wait is
        // over, whatever the error count. A failed record write is said, not
        // swallowed (review round 3, I2/I4).
        if waiting.isEmpty {
            if let recordFailure { return .completeRecordKept(verified, why: recordFailure) }
            return .complete(verified)
        }

        if let failure {
            consecutiveErrors += 1
            if consecutiveErrors >= policy.maxConsecutiveErrors { return .failed(failure) }
        } else {
            consecutiveErrors = 0
        }

        // Superseded or cancelled: stop after this look. The look itself is
        // read-only and kept, so the record learns what arrived (review I1:
        // reconciliation after a submitted write is never skipped).
        if seams.shouldStop() { return .stopped }
        if cutShort || expired() { return .partial(found: verified, waiting: waiting) }
        seams.progress(libraryArrivalProgressLine(waiting: waiting.count, of: wanted.count))
        seams.clock.sleep(min(policy.interval, max(0, deadline - seams.clock.now())))
    }
}

extension Array {
    /// Consecutive slices of at most `size` (at least 1).
    func chunked(_ size: Int) -> [[Element]] {
        let n = Swift.max(1, size)
        return stride(from: 0, to: count, by: n).map { Array(self[$0..<Swift.min($0 + n, count)]) }
    }
}

// MARK: - The add, written ahead

/// What a consented add-and-verify works from: the decision the caller made
/// with `LibraryMembership` and the record.
struct LibraryAddPlan: Equatable {
    let title: String
    /// The play's catalogue ids, container order, duplicates kept.
    let orderedIDs: [String]
    /// Owned, with Companion's alias for each.
    let owned: [String: String]
    /// Confirmed absent and never submitted before: what the consent covers.
    let toAdd: [String]
    /// Submitted by an earlier transaction and not yet verified: waited on,
    /// never added again.
    let waiting: [String]
    /// Owned but unresolved, ambiguous or unreadable: never added, never
    /// played (not provably one track).
    let cantCheck: [String]
    var storefront: String? = nil
    var account: String? = nil

    /// The songs the play needs, distinct, in container order.
    var playable: [String] {
        let wanted = Set(owned.keys).union(toAdd).union(waiting)
        return orderedDistinct(orderedIDs).filter(wanted.contains)
    }

    /// How many places of the container the play fills: a song the
    /// container holds twice counts twice (review I5).
    var playableOccurrences: Int {
        let wanted = Set(playable)
        return orderedIDs.filter(wanted.contains).count
    }
}

/// What the add-and-verify came to.
enum LibraryAddVerifyOutcome: Equatable {
    /// Every playable song verified: hex per catalogue id.
    case complete([String: String])
    /// Every playable song verified, but the record could not be told the
    /// add is finished (D2: said, never swallowed). The songs play; the
    /// sentence says the record keeps the finished add until it expires (it
    /// blocks nothing: every song in it is verified).
    case completeRecordKept([String: String], why: String)
    /// The deadline passed (D-B1: the caller asks "Play available" or
    /// "Check again"; never a silent skip).
    case partial(found: [String: String], waiting: [String])
    /// Nothing was added, or the wait stopped on errors; the sentence says.
    case refused(String)
    /// The play was superseded or cancelled (review I1): no further batch was
    /// sent and nothing plays. `sent` songs had been sent before it stopped;
    /// they stay on their way, in the record.
    case stopped(sent: Int, of: Int)
}

/// Stops the transaction right after `phase`'s durable write: a test's
/// stand-in for a crash there.
struct SimulatedCrash: Error, Equatable { let phase: PendingLibraryAddPhase }

/// The transaction's seams beyond the wait's.
struct LibraryAddVerifySeams {
    var arrival: LibraryArrivalSeams
    var policy = LibraryArrivalPolicy()
    var newTxnID: () -> String = { UUID().uuidString }
    /// Ids per `slice.libraryAdd` (at most `companionMaxIDsPerCall`).
    var addBatch = companionIDsPerBatch
    /// Called after each phase's durable write; throws to stop there (tests).
    var checkpoint: (PendingLibraryAddPhase) throws -> Void = { _ in }
}

/// Said when an add stopped part-way on a confirmed failure: some batches
/// were sent, a later one was refused.
func libraryAddPartlyFailedLine(_ title: String, sent: Int, of total: Int, why: String) -> String {
    "\(companionName) stopped adding '\(title)' after \(sent) of \(total) songs, so nothing was played. \(why) "
        + "The songs it took stay in your library."
}

/// Said when the record could not take a batch's outcome (D2): the batch's
/// songs were sent and stay marked as on their way (the safe side), and
/// nothing more is sent while the record cannot be kept.
func libraryAddRecordFailedLine(_ title: String, sent: Int, of total: Int, why: String) -> String {
    "Sent \(sent) of \(total) songs of '\(title)' to your library, but MusicTUI couldn't update its record of "
        + "them, so nothing more was added and nothing played. \(why)"
}

/// Said beside a refusal when the record could not drop a batch Companion
/// refused (D2): its songs stay marked as on their way until they expire.
func libraryAddRecordNotClearedNote(_ why: String) -> String {
    "MusicTUI also couldn't clear its record of that try, so those songs won't be offered again for a day. \(why)"
}

/// Said after a finished play when the record could not be told (D2).
func libraryAddRecordKeptNote(_ why: String) -> String {
    "MusicTUI couldn't clear its record of the added songs. \(why)"
}

/// Said when a play was superseded after some of its songs were sent.
func libraryAddStoppedLine(_ title: String, sent: Int, of total: Int) -> String {
    "Stopped adding '\(title)' after \(sent) of \(total) songs because something changed, so nothing played. "
        + "The songs already sent stay in your library."
}

/// Adds `plan.toAdd` (with `consent`), in batches, writing ahead, then waits
/// for every playable song. `toAdd` empty: a read-only reconcile, no consent
/// needed.
///
/// Never re-adds an id any pending transaction submitted: every batch is
/// filtered against the record inside the same locked write that marks it
/// `sending` (`PendingLibraryAddsStore.beginBatch`).
func libraryAddAndVerify(_ plan: LibraryAddPlan, consent: LibraryAddConsent?, library: SpanDACLibraryAdding,
                         store: PendingLibraryAddsStore, seams: LibraryAddVerifySeams) throws -> LibraryAddVerifyOutcome {
    let txn = seams.newTxnID()
    let toAdd = orderedDistinct(plan.toAdd)
    var recorded = false
    var sent = 0
    if !toAdd.isEmpty {
        guard let consent else {
            return .refused(libraryConsentRequiredLine(.addSongs(title: plan.title, ids: toAdd)))
        }
        // The consent's own reason, before anything is written (review I3).
        if let refusal = consent.batchRefusal(.addSongs(toAdd, storefront: plan.storefront)) {
            if case .superseded = refusal { return .stopped(sent: 0, of: toAdd.count) }
            return .refused(refusal.localizedDescription)
        }
        let entry = PendingLibraryAdd(
            txn: txn, title: plan.title, storefront: plan.storefront, account: plan.account,
            destination: LibraryWriteDestination.library.description, orderedIDs: plan.orderedIDs,
            preexisting: orderedDistinct(plan.orderedIDs).filter { plan.owned[$0] != nil },
            authorized: toAdd, batches: [],
            songs: plan.owned.mapValues { PendingLibraryAddSong(companionAlias: $0, verifiedHex: nil) })

        for chunk in toAdd.chunked(min(seams.addBatch, companionMaxIDsPerCall)) {
            // Superseded or cancelled: no further add (review I1).
            if seams.arrival.shouldStop() { return .stopped(sent: sent, of: toAdd.count) }
            if let refusal = consent.batchRefusal(.addSongs(chunk, storefront: plan.storefront)) {
                if case .superseded = refusal { return .stopped(sent: sent, of: toAdd.count) }
                let why = refusal.localizedDescription
                return .refused(sent == 0 ? why : libraryAddPartlyFailedLine(plan.title, sent: sent,
                                                                             of: toAdd.count, why: why))
            }

            // 1. Check, record and mark sending, in one locked write.
            let batch: [String]
            do {
                batch = try store.beginBatch(txn: txn, ids: chunk, recording: recorded ? nil : entry)
            } catch {
                let why = error.localizedDescription
                return .refused(sent == 0 ? why : libraryAddPartlyFailedLine(plan.title, sent: sent,
                                                                             of: toAdd.count, why: why))
            }
            guard !batch.isEmpty else { continue }   // all already on their way
            recorded = true
            try seams.checkpoint(.batchSending)

            // 2. The add, then its outcome.
            var outcome: PendingLibraryAddBatch.Outcome = .sent
            // A confirmed failure: the whole sentence (nothing sent yet), and
            // the bare reason (for the part-way sentence).
            var confirmedFailure: (sentence: String, reason: String)?
            var superseded = false
            do {
                try library.addBatch(catalogueIDs: batch, consent: consent, storefront: plan.storefront)
            } catch let refusal as LibraryAddConsentError {
                if case .superseded = refusal { superseded = true }
                confirmedFailure = (refusal.localizedDescription, refusal.localizedDescription)
            } catch SpanDACLibraryOpError.outcomeUnknown {
                outcome = .unknown
            } catch SpanDACLibraryOpError.notOffered {
                confirmedFailure = (updateSpanDACToPlayOnMusicTUI, updateSpanDACToPlayOnMusicTUI)
            } catch {
                confirmedFailure = ("\(companionName) couldn't add '\(plan.title)' to your library, so nothing was "
                    + "played. " + error.localizedDescription, error.localizedDescription)
            }
            if let confirmedFailure {
                // Nothing of this batch was added: it goes (and the
                // transaction, when it was the only one). A record that cannot
                // drop it keeps the ids as on their way (the safe side) and
                // says so (D2).
                var recordNote = ""
                do { try store.dropBatch(txn: txn, ids: batch) } catch {
                    recordNote = " " + libraryAddRecordNotClearedNote(error.localizedDescription)
                }
                if superseded { return .stopped(sent: sent, of: toAdd.count) }
                return .refused((sent == 0 ? confirmedFailure.sentence
                    : libraryAddPartlyFailedLine(plan.title, sent: sent, of: toAdd.count, why: confirmedFailure.reason))
                    + recordNote)
            }
            sent += batch.count
            // A record that cannot take the outcome still says `sending`: the
            // ids stay submitted, which is the safe side. It is said, and
            // nothing more is sent while the record cannot be kept (D2).
            do {
                try store.finishBatch(txn: txn, ids: batch, outcome: outcome)
            } catch {
                return .refused(libraryAddRecordFailedLine(plan.title, sent: sent, of: toAdd.count,
                                                           why: error.localizedDescription))
            }
            try seams.checkpoint(.batchSent)
        }
    }

    // 3. The wait, recording what it learns. Every identity is a hint to
    //    check again, never proof (review I3).
    let playable = plan.playable
    let known: [String: PendingLibraryAddSong]
    do { known = try store.knownSongs(playable) } catch { return .refused(error.localizedDescription) }
    var hints: [String: String] = [:]
    for (id, alias) in plan.owned { hints[id] = persistentIDHex(fromAlias: alias) }
    for (id, song) in known where hints[id] == nil {
        hints[id] = song.verifiedHex ?? song.companionAlias.flatMap { persistentIDHex(fromAlias: $0) }
    }
    var reachedVerifying = false
    let result = try waitForLibraryArrival(
        ids: playable, hints: hints, seams: seams.arrival, policy: seams.policy,
        record: { changed in
            try store.recordSongs(changed)
            if !reachedVerifying {
                reachedVerifying = true
                try seams.checkpoint(.verifying)
            }
        })

    switch result {
    case .complete(let hexes), .completeRecordKept(let hexes, _):
        // 4. This transaction, and any other whose songs are all verified. A
        //    record that cannot be told is said (D2); the songs still play.
        do {
            try store.complete(txn: recorded ? txn : nil)
        } catch {
            return .completeRecordKept(hexes, why: error.localizedDescription)
        }
        try seams.checkpoint(.complete)
        // A poll's record write failed on the way (review round 3, I2/I4).
        if case .completeRecordKept(_, let why) = result { return .completeRecordKept(hexes, why: why) }
        return .complete(hexes)
    case .partial(let found, let waiting):
        return .partial(found: found, waiting: waiting)
    case .failed(let text):
        return .refused("Stopped waiting for '\(plan.title)': \(text)")
    case .stopped:
        return .stopped(sent: sent, of: toAdd.count)
    }
}
