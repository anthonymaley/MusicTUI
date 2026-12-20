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
//   1. the transaction (`recorded`): ordered catalogue ids with duplicates
//      kept, which were already his, which he agreed to add, the
//      destination, and the storefront and account when known;
//   2. the batch, as `sending`, before it goes to Companion
//      (`batchSending`). From here on its ids count as submitted: a crash
//      before the reply leaves an add whose outcome is unknown, and an id
//      that may have been added is never added again;
//   3. the batch's outcome (`sent` or `unknown`) once Companion answers;
//      a CONFIRMED failure (nothing was sent, or Companion said no) removes
//      the batch, because nothing was added;
//   4. per id, what Companion's lookup reported (its persistent-ID alias)
//      and what AppleScript verified locally (exactly one library track);
//   5. the transaction is removed once every submitted id is verified.
//
// Each write is atomic: a temporary file in the same directory, fsynced,
// renamed over the record, then the directory fsynced. A record that exists
// but cannot be read fails closed: nothing is added while MusicTUI cannot
// tell what it already sent.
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
    /// one library track carries it.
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

    /// Every id a batch carried that may have reached Companion.
    var submittedIDs: Set<String> { Set(batches.flatMap(\.ids)) }

    /// Submitted ids not yet verified in the library.
    var unverifiedSubmittedIDs: Set<String> {
        submittedIDs.filter { songs[$0]?.verifiedHex == nil }
    }
}

/// The phases the write-ahead record passes through, in order: a durable
/// write ends each one. Tests stop a transaction right after one to stand in
/// for a crash there.
enum PendingLibraryAddPhase: String, CaseIterable, Equatable {
    case recorded, batchSending, batchSent, verifying, complete
}

/// Said when the record exists but cannot be read or written.
let pendingAddsUnreadable = "MusicTUI couldn't read its record of songs on their way to your library, so nothing was added."
let pendingAddsUnwritable = "MusicTUI couldn't save its record of songs on their way to your library, so nothing was added."

struct PendingLibraryAddsError: Error, Equatable, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

final class PendingLibraryAddsStore {
    let path: String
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

    /// Every pending transaction. No file: none. A file that cannot be read
    /// throws (fail closed).
    func load() throws -> [PendingLibraryAdd] {
        lock.lock(); defer { lock.unlock() }
        return try loadLocked()
    }

    /// Reads, changes and writes the record as one step. Nothing is written
    /// when `body` throws. An empty record removes the file.
    func update(_ body: (inout [PendingLibraryAdd]) throws -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        var adds = try loadLocked()
        try body(&adds)
        try writeLocked(adds)
    }

    /// Every id any pending transaction may have sent and has not verified:
    /// what a later request never adds again.
    func unverifiedSubmittedIDs() throws -> Set<String> {
        try load().reduce(into: Set<String>()) { $0.formUnion($1.unverifiedSubmittedIDs) }
    }

    /// What Companion and AppleScript already said about `ids`, across every
    /// pending transaction.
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

    private func loadLocked() throws -> [PendingLibraryAdd] {
        guard FileManager.default.fileExists(atPath: path) else { return [] }
        guard let raw = FileManager.default.contents(atPath: path),
              let file = try? JSONDecoder().decode(File.self, from: raw), file.version == 1 else {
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
                fsyncDirectory()
            }
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(File(adds: adds)) else {
            throw PendingLibraryAddsError(message: pendingAddsUnwritable)
        }
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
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
        let synced = fsync(fd) == 0
        close(fd)
        guard wrote, synced, rename(temp, path) == 0 else {
            unlink(temp)
            throw PendingLibraryAddsError(message: pendingAddsUnwritable)
        }
        fsyncDirectory()
    }

    private func fsyncDirectory() {
        let dir = (path as NSString).deletingLastPathComponent
        let fd = open(dir, O_RDONLY)
        guard fd >= 0 else { return }
        _ = fsync(fd)
        close(fd)
    }
}
