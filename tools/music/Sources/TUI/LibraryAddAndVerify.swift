// tools/music/Sources/TUI/LibraryAddAndVerify.swift
//
// Adding songs the person agreed to add, then waiting until every one is in
// the library by identity (Option B plan §1.3, the 61-track bug). Shared by
// every Music.app output: AirPlay and the Mac's own output queue the verified
// songs in the app queue, the Mac DAC route hands them to `MacRouteSongPlay`.
//
// What changed from the first version (`playAlbumOnRoute`, 2026-11):
//   - a write-ahead record (`PendingLibraryAddsStore`) is durable BEFORE the
//     add, so a crash never leads to the same songs being added twice;
//   - lookup and verification errors are counted and said, never swallowed:
//     after `maxConsecutiveErrors` failed polls the wait stops with the text;
//   - Companion's lookups go in batches, and so does the local check: ONE
//     AppleScript verifies a whole batch of persistent IDs
//     (`libraryAliasBatchVerificationScript`) instead of one `osascript` per
//     song per poll;
//   - the wait is monotonic (`ContinuousClock`), with a deadline of a base
//     plus a per-song allowance, capped, and says how far it has got:
//     "Waiting for 14 of 61 songs to appear in your library";
//   - at the deadline nothing is skipped silently: the caller offers "Play
//     available (47/61)" and "Check again" (D-B1).
//
// Nothing here runs inside the routing coordinator's boundary: the caller
// reserves first and re-enters only for the final play.
import Foundation

// MARK: - The batched local check

/// ONE read for many persistent IDs: for each, whether exactly one track of
/// the library playlist carries it, and that track's name. One line per ID
/// that does: `hex<US>name`. An ID with no track, or more than one, prints
/// nothing (not verified, never guessed). Addresses tracks by persistent ID
/// only; `name` is read to return it, never to find anything by it. Each ID
/// is read inside its own `try`, so one unreadable track cannot fail the rest.
///
/// Variable names are the ones `persistentIDVerificationScript` has run with
/// live (Music resolves a short name against its own dictionary first).
func libraryAliasBatchVerificationScript(_ hexes: [String]) -> String {
    let list = hexes.map { "\"\(escapeAppleScriptString($0))\"" }.joined(separator: ", ")
    return """
    set fs to (ASCII character 31)
    set out to ""
    repeat with idRef in {\(list)}
        set pidText to contents of idRef
        try
            set hits to (every track of library playlist 1 whose persistent ID is pidText)
            if (count of hits) is 1 then
                set out to out & pidText & fs & (name of item 1 of hits) & linefeed
            end if
        end try
    end repeat
    return out
    """
}

/// Reads `libraryAliasBatchVerificationScript`'s lines: hex (uppercased) to
/// name. A line without both fields is dropped, which can only leave a song
/// unverified, never verify a wrong one.
func parseLibraryAliasBatchVerification(_ raw: String) -> [String: String] {
    var out: [String: String] = [:]
    for line in raw.components(separatedBy: "\n") where !line.isEmpty {
        let f = line.split(separator: asFieldSep, maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard f.count == 2, f[0].count == 16, f[0].allSatisfy(\.isHexDigit) else { continue }
        out[f[0].uppercased()] = f[1]
    }
    return out
}

/// Said when the batched check itself could not run.
let libraryCheckUnreadable = "MusicTUI couldn't read your library to check the songs."

/// The batched check over a script runner: hex to name for every hex that
/// verified. Throws when the read itself failed (not "not found").
func verifyLibraryAliasesBatch(_ hexes: [String], run: ScriptRunner) throws -> [String: String] {
    guard !hexes.isEmpty else { return [:] }
    guard let raw = run(libraryAliasBatchVerificationScript(hexes)) else {
        throw PendingLibraryAddsError(message: libraryCheckUnreadable)
    }
    return parseLibraryAliasBatchVerification(raw)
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
    var lookupBatch = 50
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
    /// The deadline passed with `waiting` (catalogue ids) not yet verified.
    case partial(found: [String: String], waiting: [String])
    /// `maxConsecutiveErrors` polls in a row failed; the last error's text.
    case failed(String)
}

/// The two reads the wait makes, and where it says how it is going.
struct LibraryArrivalSeams {
    /// Companion's `slice.libraryLookup` for a batch: id to alias, nil when
    /// not (yet) in the library.
    var lookup: ([String]) throws -> [String: String?]
    /// The batched local check: hex to name for each hex that verified.
    var verify: ([String]) throws -> [String: String]
    var clock: LibraryArrivalClock
    var progress: (String) -> Void = { _ in }
}

/// Polls until every id in `ids` (distinct, the songs the play needs) is
/// verified, the deadline passes, or the reads keep failing.
///
/// `aliases`: aliases already known (membership, the record); they are
/// verified first, without a lookup. `verified`: ids already verified.
/// `record`: called after every poll with what changed, so the write-ahead
/// record keeps up; a record that cannot be written counts as a failed poll.
func waitForLibraryArrival(ids: [String], aliases known: [String: String], verified alreadyVerified: [String: String],
                           seams: LibraryArrivalSeams, policy: LibraryArrivalPolicy = LibraryArrivalPolicy(),
                           record: ([String: PendingLibraryAddSong]) throws -> Void = { _ in }) throws
    -> LibraryArrivalResult {
    let wanted = orderedDistinct(ids)
    var aliases = known
    var verified = alreadyVerified.filter { wanted.contains($0.key) }
    let deadline = seams.clock.now() + policy.deadline(songs: wanted.count)
    var consecutiveErrors = 0
    while true {
        var changed: [String: PendingLibraryAddSong] = [:]
        var failure: String?

        // 1. Companion: an alias for every song that has none, in batches.
        let needAlias = wanted.filter { verified[$0] == nil && aliases[$0] == nil }
        for chunk in needAlias.chunked(policy.lookupBatch) {
            do {
                for (id, alias) in try seams.lookup(chunk) {
                    guard let alias = alias ?? nil, aliases[id] == nil else { continue }
                    aliases[id] = alias
                    changed[id, default: PendingLibraryAddSong()].companionAlias = alias
                }
            } catch {
                failure = error.localizedDescription
                break
            }
        }

        // 2. AppleScript: every alias not yet verified, in batches.
        if failure == nil {
            var hexToID: [String: [String]] = [:]
            for id in wanted where verified[id] == nil {
                guard let alias = aliases[id], let hex = persistentIDHex(fromAlias: alias) else { continue }
                hexToID[hex, default: []].append(id)
            }
            for chunk in Array(hexToID.keys).sorted().chunked(policy.verifyBatch) {
                do {
                    let names = try seams.verify(chunk)
                    for hex in chunk where names[hex] != nil {
                        for id in hexToID[hex] ?? [] {
                            verified[id] = hex
                            changed[id, default: PendingLibraryAddSong()].verifiedHex = hex
                        }
                    }
                } catch {
                    failure = error.localizedDescription
                    break
                }
            }
        }

        if !changed.isEmpty {
            do {
                try record(changed)
            } catch let crash as SimulatedCrash {
                throw crash
            } catch {
                failure = failure ?? error.localizedDescription
            }
        }

        if let failure {
            consecutiveErrors += 1
            if consecutiveErrors >= policy.maxConsecutiveErrors { return .failed(failure) }
        } else {
            consecutiveErrors = 0
        }

        let waiting = wanted.filter { verified[$0] == nil }
        if waiting.isEmpty { return .complete(verified) }
        if seams.clock.now() >= deadline { return .partial(found: verified, waiting: waiting) }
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
/// with `LibraryMembership` and the record, inside the boundary.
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
}

/// What the add-and-verify came to.
enum LibraryAddVerifyOutcome: Equatable {
    /// Every playable song verified: hex per catalogue id.
    case complete([String: String])
    /// The deadline passed (D-B1: the caller asks "Play available" or
    /// "Check again"; never a silent skip).
    case partial(found: [String: String], waiting: [String])
    /// Nothing was added, or the wait stopped on errors; the sentence says.
    case refused(String)
}

/// Stops the transaction right after `phase`'s durable write: a test's
/// stand-in for a crash there.
struct SimulatedCrash: Error, Equatable { let phase: PendingLibraryAddPhase }

/// The transaction's seams beyond the wait's.
struct LibraryAddVerifySeams {
    var arrival: LibraryArrivalSeams
    var policy = LibraryArrivalPolicy()
    var newTxnID: () -> String = { UUID().uuidString }
    /// Called after each phase's durable write; throws to stop there (tests).
    var checkpoint: (PendingLibraryAddPhase) throws -> Void = { _ in }
}

/// Adds `plan.toAdd` (with `consent`), writing ahead, then waits for every
/// playable song. `toAdd` empty: a read-only reconcile, no consent needed.
///
/// Never re-adds an id any pending transaction submitted: the caller already
/// excluded them, and this re-checks against the record before writing.
func libraryAddAndVerify(_ plan: LibraryAddPlan, consent: LibraryAddConsent?, library: SpanDACLibraryAdding,
                         store: PendingLibraryAddsStore, seams: LibraryAddVerifySeams) throws -> LibraryAddVerifyOutcome {
    let txn = seams.newTxnID()
    var toAdd = plan.toAdd
    if !toAdd.isEmpty {
        guard consent != nil else {
            return .refused(libraryConsentRequiredLine(.addSongs(title: plan.title, ids: toAdd)))
        }
        // The record decides: an id an earlier transaction may have sent is
        // never sent again, whatever the caller thought.
        let submitted: Set<String>
        do { submitted = try store.unverifiedSubmittedIDs() } catch { return .refused(error.localizedDescription) }
        toAdd = toAdd.filter { !submitted.contains($0) }
    }
    if !toAdd.isEmpty, let consent {
        guard consent.permits(.addSongs(toAdd)) else {
            return .refused(LibraryAddConsentError.wrongIDs.localizedDescription)
        }

        // 1. The transaction, before anything is sent.
        let entry = PendingLibraryAdd(
            txn: txn, title: plan.title, storefront: plan.storefront, account: plan.account,
            destination: LibraryWriteDestination.library.description, orderedIDs: plan.orderedIDs,
            preexisting: orderedDistinct(plan.orderedIDs).filter { plan.owned[$0] != nil },
            authorized: toAdd, batches: [],
            songs: plan.owned.mapValues { PendingLibraryAddSong(companionAlias: $0, verifiedHex: nil) })
        do { try store.update { $0.append(entry) } } catch { return .refused(error.localizedDescription) }
        try seams.checkpoint(.recorded)

        do {
            // 2. The batch, as sending, before it leaves.
            let batch = toAdd
            do {
                try store.update { adds in
                    guard let i = adds.firstIndex(where: { $0.txn == txn }) else { return }
                    adds[i].batches.append(PendingLibraryAddBatch(ids: batch, outcome: .sending))
                }
            } catch {
                try? store.update { $0.removeAll { $0.txn == txn } }
                return .refused(error.localizedDescription)
            }
            try seams.checkpoint(.batchSending)

            // 3. The add, then its outcome.
            var outcome: PendingLibraryAddBatch.Outcome = .sent
            var confirmedFailure: String?
            do {
                try library.add(catalogueIDs: batch, consent: consent)
            } catch let refusal as LibraryAddConsentError {
                confirmedFailure = refusal.localizedDescription
            } catch SpanDACLibraryOpError.outcomeUnknown {
                outcome = .unknown
            } catch SpanDACLibraryOpError.notOffered {
                confirmedFailure = updateSpanDACToPlayOnMusicTUI
            } catch {
                confirmedFailure = "\(companionName) couldn't add '\(plan.title)' to your library, so nothing was "
                    + "played. " + error.localizedDescription
            }
            if let confirmedFailure {
                // Nothing was added: the batch, and the transaction, go.
                try? store.update { $0.removeAll { $0.txn == txn } }
                return .refused(confirmedFailure)
            }
            try? store.update { adds in
                guard let i = adds.firstIndex(where: { $0.txn == txn }),
                      let b = adds[i].batches.lastIndex(where: { $0.ids == batch }) else { return }
                adds[i].batches[b].outcome = outcome
            }
            try seams.checkpoint(.batchSent)
        }
    }

    // 4. The wait, recording what it learns.
    let playable = plan.playable
    let known: [String: PendingLibraryAddSong]
    do { known = try store.knownSongs(playable) } catch { return .refused(error.localizedDescription) }
    var aliases = plan.owned
    var verified: [String: String] = [:]
    for (id, song) in known {
        if aliases[id] == nil, let alias = song.companionAlias { aliases[id] = alias }
        if let hex = song.verifiedHex { verified[id] = hex }
    }
    var reachedVerifying = false
    let result = try waitForLibraryArrival(
        ids: playable, aliases: aliases, verified: verified, seams: seams.arrival, policy: seams.policy,
        record: { changed in
            try store.update { adds in
                for i in adds.indices {
                    for (id, song) in changed where adds[i].submittedIDs.contains(id) || adds[i].songs[id] != nil {
                        var merged = adds[i].songs[id] ?? PendingLibraryAddSong()
                        merged.companionAlias = song.companionAlias ?? merged.companionAlias
                        merged.verifiedHex = song.verifiedHex ?? merged.verifiedHex
                        adds[i].songs[id] = merged
                    }
                }
            }
            if !reachedVerifying {
                reachedVerifying = true
                try seams.checkpoint(.verifying)
            }
        })

    switch result {
    case .complete(let hexes):
        // 5. Every song of every transaction that is now verified is done.
        try? store.update { adds in adds.removeAll { $0.unverifiedSubmittedIDs.isEmpty } }
        try seams.checkpoint(.complete)
        return .complete(hexes)
    case .partial(let found, let waiting):
        return .partial(found: found, waiting: waiting)
    case .failed(let text):
        return .refused("Stopped waiting for '\(plan.title)': \(text)")
    }
}
