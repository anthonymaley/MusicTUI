// tools/music/Sources/TUI/PendingLibraryAdds.swift
//
// The write-ahead record of library adds on their way (Option B plan §1.3,
// B6): `pending-adds.json` beside `mode.json`.
//
// A consented add of a Discover album or playlist sends its songs to
// Companion and then waits for every one to appear in the library, which can
// take a minute for a long album. If MusicTUI is quit, crashes or is killed in
// that window, the next request for the same songs must not add them again:
// it reconciles READ-ONLY from this record (membership plus verification).
//
// Every entry is written BEFORE the mutation it describes:
//   1. the transaction and its first batch, as `sending`, in ONE locked step
//      that first drops every id any transaction may already have sent
//      (`beginBatch`, review B4): two MusicTUI processes can never both send
//      the same song. Each later batch is marked `sending` the same way, and
//      only while its transaction is still in the record. From `sending` on,
//      a batch's ids count as submitted: a crash before the reply leaves an
//      add whose outcome is unknown, and an id that may have been added is
//      never added again (until it expires, below);
//   2. the batch's outcome (`sent` or `unknown`) once Companion answers;
//      a CONFIRMED failure (nothing was sent, or Companion said no) removes
//      the batch, and the transaction once it has no batch left, because
//      nothing was added;
//   3. per id, what Companion's lookup reported (its persistent-ID alias)
//      and what AppleScript verified locally (exactly one library track).
//      Neither is ever trusted later without being checked again: a play
//      always re-verifies before it plays (review I3);
//   4. the transaction is removed once every id it submitted is verified;
//      so is any other transaction whose submitted ids are all verified. A
//      transaction that has submitted nothing yet is never removed by
//      another's completion.
//
// Expiry (Anthony's ruling R-1, 2026-12-20, extended by his D2 the same day):
// an id still unverified 24 hours after its transaction was recorded stops
// counting as on its way, whatever its batch says (`sending`, `unknown`, or
// `sent` by Companion's word but never seen in the library). Nothing retries
// it by itself (recovery stays read-only); a FRESH yes may add it again, and
// only when Companion's relations read still confirms it absent (the play path
// decides that from a new membership read). An entry from before `createdAt`
// existed is stamped the first time the record is LOADED (D2), with the
// record file's modification time: no later than when it was written, so it
// expires on time, and the stamp is written back at once.
//
// Concurrency (review B4): every read and every read-modify-write holds an
// exclusive `flock` on a sibling lock file (`pending-adds.json.lock`), so two
// MusicTUI processes (or two stores in one process) never interleave.
//
// Each write is atomic: a temporary file in the same directory, fsynced,
// renamed over the record, then the directory fsynced. A failed fsync of
// either is reported, never ignored. A record that exists but cannot be read
// fails closed: nothing is added while MusicTUI cannot tell what it already
// sent.
import Foundation

/// One `slice.libraryAdd` this record covers.
struct PendingLibraryAddBatch: Codable, Equatable {
    enum Outcome: String, Codable, Equatable {
        /// Written before the request left: it may or may not have been sent.
        case sending
        /// Companion said it added them.
        case sent
        /// The request may have been carried out (a timeout, a lost reply,
        /// Companion's own `outcome: unknown`).
        case unknown
    }
    let ids: [String]
    var outcome: Outcome
}

/// What is known about one catalogue id of a transaction.
struct PendingLibraryAddSong: Codable, Equatable {
    /// Companion's persistent-ID alias for it, once its lookup reported the
    /// song in the library.
    var companionAlias: String?
    /// The persistent ID (sixteen hex digits) AppleScript verified: exactly
    /// one library track carried it then. A hint for the next check, never
    /// proof by itself.
    var verifiedHex: String?
}

/// One consented add, from the person's yes to every song verified.
struct PendingLibraryAdd: Codable, Equatable {
    let txn: String
    let title: String
    let storefront: String?
    let account: String?
    /// Where the songs go: "library" (the only destination a play adds to).
    let destination: String
    /// The play's catalogue ids in container order, duplicates kept.
    let orderedIDs: [String]
    /// Ids already in the library when he agreed.
    let preexisting: [String]
    /// Ids he agreed to add (confirmed absent then).
    let authorized: [String]
    var batches: [PendingLibraryAddBatch]
    var songs: [String: PendingLibraryAddSong]
    /// When the transaction was recorded (wall clock: the expiry spans
    /// restarts). Nil only in a record written before R-1, until rewritten.
    var createdAt: Date? = nil

    /// Every id a batch carried that may have reached Companion.
    var submittedIDs: Set<String> { Set(batches.flatMap(\.ids)) }

    /// Submitted ids not yet verified in the library.
    var unverifiedSubmittedIDs: Set<String> {
        submittedIDs.filter { songs[$0]?.verifiedHex == nil }
    }

    /// Whether `expiry` has passed since it was recorded. An entry with no
    /// `createdAt` has not; the store stamps every such entry as it loads
    /// the record (D2), so none is ever seen here without one.
    func isExpired(now: Date, expiry: TimeInterval) -> Bool {
        guard let createdAt else { return false }
        return now.timeIntervalSince(createdAt) >= expiry
    }

    /// The ids that still stop a re-add at `now`: every unverified submitted
    /// id until the entry expires, then none (R-1 for `sending`/`unknown`,
    /// D2 for `sent`: a song Companion said it added but that never appeared
    /// is not blocked forever either).
    func blockingIDs(now: Date, expiry: TimeInterval) -> Set<String> {
        isExpired(now: now, expiry: expiry) ? [] : unverifiedSubmittedIDs
    }
}

/// The phases the write-ahead record passes through, in order: a durable
/// write ends each one. Tests stop a transaction right after one to stand in
/// for a crash there. `batchSending` is the transaction and its first batch
/// together (one locked write, review B4), then each later batch.
enum PendingLibraryAddPhase: String, CaseIterable, Equatable {
    case batchSending, batchSent, verifying, complete
}

/// Said when the record exists but cannot be read or written.
let pendingAddsUnreadable = "MusicTUI couldn't read its record of songs on their way to your library, so nothing was added."
let pendingAddsUnwritable = "MusicTUI couldn't save its record of songs on their way to your library, so nothing was added."
/// Said when the record was written but the disk would not confirm it is kept
/// (an fsync of the file's directory failed).
let pendingAddsNotDurable = "MusicTUI couldn't make sure its record of songs on their way to your library was saved, so nothing more was added."
/// Said when a batch's transaction is no longer in the record (another
/// MusicTUI removed it): nothing is sent without it.
let pendingAddsTransactionGone = "MusicTUI's record of this add was removed before it finished, so nothing more was added."

struct PendingLibraryAddsError: Error, Equatable, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

final class PendingLibraryAddsStore {
    let path: String
    /// The sibling lock file every access holds an exclusive `flock` on.
    var lockPath: String { path + ".lock" }
    /// The wall clock the 24-hour expiry is measured on (tests inject one).
    var now: () -> Date = { Date() }
    /// R-1: how long an unconfirmed submission blocks a re-add.
    static let expiry: TimeInterval = 24 * 60 * 60
    /// fsync for the file and its directory; a test makes it fail.
    var sync: (Int32) -> Int32 = { fsync($0) }

    /// Serialises this instance's own threads; the `flock` serialises
    /// everyone else (another process, another store on the same path).
    private let lock = NSLock()

    private struct File: Codable {
        var version = 1
        var adds: [PendingLibraryAdd]
    }

    init(path: String) { self.path = path }

    /// Beside `mode.json`, sharing its directory (a temp mode store gives a
    /// temp file), as `MacRouteStore` is.
    convenience init(beside modes: PlaybackModeStore) {
        let dir = (modes.lockPath as NSString).deletingLastPathComponent
        self.init(path: (dir as NSString).appendingPathComponent("pending-adds.json"))
    }

    // MARK: Reading

    /// Every pending transaction. No file: none. A file that cannot be read
    /// throws (fail closed).
    func load() throws -> [PendingLibraryAdd] {
        try locked { try loadMigratingLocked() }
    }

    /// Every id any pending transaction may have sent, has not verified, and
    /// that has not expired (R-1): what a later request never adds again.
    func unverifiedSubmittedIDs() throws -> Set<String> {
        let at = now()
        return try load().reduce(into: Set<String>()) {
            $0.formUnion($1.blockingIDs(now: at, expiry: Self.expiry))
        }
    }

    /// What Companion and AppleScript said about `ids` earlier, across every
    /// pending transaction: hints for the next check, never proof.
    func knownSongs(_ ids: [String]) throws -> [String: PendingLibraryAddSong] {
        var out: [String: PendingLibraryAddSong] = [:]
        let wanted = Set(ids)
        for add in try load() {
            for (id, song) in add.songs where wanted.contains(id) {
                var merged = out[id] ?? PendingLibraryAddSong()
                merged.companionAlias = merged.companionAlias ?? song.companionAlias
                merged.verifiedHex = merged.verifiedHex ?? song.verifiedHex
                out[id] = merged
            }
        }
        return out
    }

    // MARK: Writing

    /// Reads, changes and writes the record as one step, under the lock.
    /// Nothing is written when `body` throws. An empty record removes the
    /// file. Entries with no `createdAt` are stamped; expired entries that
    /// block nothing any more are dropped (R-1).
    func update(_ body: (inout [PendingLibraryAdd]) throws -> Void) throws {
        try locked {
            var adds = try loadMigratingLocked()
            try body(&adds)
            try writeLocked(tidy(adds))
        }
    }

    /// ONE locked step (review B4): drops from `ids` every id any transaction
    /// may already have sent (unexpired), then records the rest as a
    /// `sending` batch of `txn`. With `recording`, the transaction is added
    /// first when it is not in the record; without it, a missing transaction
    /// throws `pendingAddsTransactionGone` and nothing is written. Returns
    /// the ids to send now (empty: nothing to send, and nothing written).
    func beginBatch(txn: String, ids: [String], recording entry: PendingLibraryAdd? = nil) throws -> [String] {
        var toSend: [String] = []
        try update { adds in
            let at = now()
            let blocked = adds.reduce(into: Set<String>()) {
                $0.formUnion($1.blockingIDs(now: at, expiry: Self.expiry))
            }
            toSend = orderedDistinct(ids).filter { !blocked.contains($0) }
            if !adds.contains(where: { $0.txn == txn }) {
                guard var entry, entry.txn == txn else {
                    throw PendingLibraryAddsError(message: pendingAddsTransactionGone)
                }
                guard !toSend.isEmpty else { return }
                entry.createdAt = entry.createdAt ?? at
                adds.append(entry)
            }
            guard !toSend.isEmpty, let i = adds.firstIndex(where: { $0.txn == txn }) else { return }
            adds[i].batches.append(PendingLibraryAddBatch(ids: toSend, outcome: .sending))
        }
        return toSend
    }

    /// Companion answered for `ids` of `txn`: `sent` or `unknown`. A
    /// transaction already gone (completed meanwhile) needs nothing.
    func finishBatch(txn: String, ids: [String], outcome: PendingLibraryAddBatch.Outcome) throws {
        try update { adds in
            guard let i = adds.firstIndex(where: { $0.txn == txn }),
                  let b = adds[i].batches.lastIndex(where: { $0.ids == ids }) else { return }
            adds[i].batches[b].outcome = outcome
        }
    }

    /// A CONFIRMED failure: nothing of `ids` was added. The batch goes, and
    /// the transaction with it once it has no batch left.
    func dropBatch(txn: String, ids: [String]) throws {
        try update { adds in
            guard let i = adds.firstIndex(where: { $0.txn == txn }) else { return }
            if let b = adds[i].batches.lastIndex(where: { $0.ids == ids }) { adds[i].batches.remove(at: b) }
            if adds[i].batches.isEmpty { adds.remove(at: i) }
        }
    }

    /// What a poll learned, into every transaction that names the id.
    func recordSongs(_ changed: [String: PendingLibraryAddSong]) throws {
        try update { adds in
            for i in adds.indices {
                for (id, song) in changed where adds[i].submittedIDs.contains(id) || adds[i].songs[id] != nil {
                    var merged = adds[i].songs[id] ?? PendingLibraryAddSong()
                    merged.companionAlias = song.companionAlias ?? merged.companionAlias
                    merged.verifiedHex = song.verifiedHex ?? merged.verifiedHex
                    adds[i].songs[id] = merged
                }
            }
        }
    }

    /// Every song the wait needed is verified: removes `txn` when every id it
    /// submitted is verified, and any other transaction that SUBMITTED
    /// something and has all of it verified. A transaction that has
    /// submitted nothing yet (another add, between its record and its
    /// send) is left alone.
    func complete(txn: String?) throws {
        try update { adds in
            adds.removeAll { add in
                if add.txn == txn { return add.unverifiedSubmittedIDs.isEmpty }
                return !add.submittedIDs.isEmpty && add.unverifiedSubmittedIDs.isEmpty
            }
        }
    }

    // MARK: Inside the lock

    /// `loadLocked`, with D2's migration: an entry with no `createdAt` (written
    /// before R-1) is stamped with the record file's modification time (when
    /// it cannot be read, now), and the stamp is written back before anything
    /// else reads or changes the record. The file's time is never earlier than
    /// the entry's creation, so the entry expires no sooner than it should,
    /// and no later than 24 hours after its record was last written. A
    /// migration that cannot be written is reported (thrown): the store fails
    /// closed rather than keep an entry that could block adds forever.
    private func loadMigratingLocked() throws -> [PendingLibraryAdd] {
        var adds = try loadLocked()
        guard adds.contains(where: { $0.createdAt == nil }) else { return adds }
        let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        let stamp = modified ?? now()
        for i in adds.indices where adds[i].createdAt == nil { adds[i].createdAt = stamp }
        try writeLocked(adds)
        return adds
    }

    /// Stamps entries that have no `createdAt` (a belt: loading already
    /// stamped them), and drops expired entries, which block nothing (R-1, D2).
    private func tidy(_ adds: [PendingLibraryAdd]) -> [PendingLibraryAdd] {
        let at = now()
        return adds.compactMap { add in
            var add = add
            if add.createdAt == nil { add.createdAt = at; return add }
            if add.isExpired(now: at, expiry: Self.expiry), add.blockingIDs(now: at, expiry: Self.expiry).isEmpty {
                return nil
            }
            return add
        }
    }

    /// Runs `body` holding this instance's lock and an exclusive `flock` on
    /// the sibling lock file. A lock file that cannot be opened fails closed.
    private func locked<T>(_ body: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let fd = open(lockPath, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { throw PendingLibraryAddsError(message: pendingAddsUnreadable) }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { throw PendingLibraryAddsError(message: pendingAddsUnreadable) }
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    private func loadLocked() throws -> [PendingLibraryAdd] {
        guard FileManager.default.fileExists(atPath: path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let raw = FileManager.default.contents(atPath: path),
              let file = try? decoder.decode(File.self, from: raw), file.version == 1 else {
            throw PendingLibraryAddsError(message: pendingAddsUnreadable)
        }
        return file.adds
    }

    private func writeLocked(_ adds: [PendingLibraryAdd]) throws {
        if adds.isEmpty {
            if FileManager.default.fileExists(atPath: path) {
                do { try FileManager.default.removeItem(atPath: path) } catch {
                    throw PendingLibraryAddsError(message: pendingAddsUnwritable)
                }
                try syncDirectory()
            }
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(File(adds: adds)) else {
            throw PendingLibraryAddsError(message: pendingAddsUnwritable)
        }
        let dir = (path as NSString).deletingLastPathComponent
        let temp = (dir as NSString).appendingPathComponent(".pending-adds.\(UUID().uuidString).tmp")
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw PendingLibraryAddsError(message: pendingAddsUnwritable) }
        let wrote = data.withUnsafeBytes { buffer -> Bool in
            var offset = 0
            while offset < buffer.count {
                let n = write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
        let synced = sync(fd) == 0
        close(fd)
        guard wrote, synced, rename(temp, path) == 0 else {
            unlink(temp)
            throw PendingLibraryAddsError(message: pendingAddsUnwritable)
        }
        try syncDirectory()
    }

    /// fsyncs the record's directory, so the rename (or removal) is kept.
    /// A failure is reported: the caller must not act as if it were durable.
    private func syncDirectory() throws {
        let dir = (path as NSString).deletingLastPathComponent
        let fd = open(dir, O_RDONLY)
        guard fd >= 0 else { throw PendingLibraryAddsError(message: pendingAddsNotDurable) }
        defer { close(fd) }
        guard sync(fd) == 0 else { throw PendingLibraryAddsError(message: pendingAddsNotDurable) }
    }
}
