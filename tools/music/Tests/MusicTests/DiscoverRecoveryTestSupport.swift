import Foundation
@testable import music

// What an earlier version left on the disk, for the recovery tests. MusicTUI
// itself can no longer write a new entry or a before-set, so only tests do.

/// Adds `entries` to the journal file at `paths`, as an earlier version wrote it.
func seedDiscoverJournal(_ entries: [DiscoverCopyEntry], at paths: DiscoverCopyPaths) throws {
    struct Body: Encodable { let format: Int; let entries: [DiscoverCopyEntry] }
    let all = try FileDiscoverCopyJournalStore(paths: paths).entries() + entries
    try FileManager.default.createDirectory(at: paths.directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    try encoder.encode(Body(format: discoverCopyJournalWriteFormat(all), entries: all)).write(to: paths.journal)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: paths.journal.path)
}

/// Writes B's side file for `txn` beside the journal, and returns its name.
@discardableResult
func seedDiscoverBeforeSet(txn: String, ids: [String], at paths: DiscoverCopyPaths) throws -> String {
    struct Body: Encodable { let format = 1; let txn: String; let ids: [String] }
    try FileManager.default.createDirectory(at: paths.directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    let file = "before-\(txn).json"
    try JSONEncoder().encode(Body(txn: txn, ids: ids)).write(to: paths.directory.appendingPathComponent(file))
    return file
}

/// The read-only copies lookup, scripted. `copiesResults` is a queue: each call
/// takes the first; when one is left it is answered again, and an empty queue
/// answers `[]`. `calls` is the ordered record, `"copies:<id>"`.
final class FakePlaylistCopies {
    var copiesResults: [Result<[CatalogPlaylistCopy], Error>] = []
    private(set) var calls: [String] = []

    func copies(ofCatalogPlaylist id: String) throws -> [CatalogPlaylistCopy] {
        calls.append("copies:\(id)")
        guard !copiesResults.isEmpty else { return [] }
        let next = copiesResults.count > 1 ? copiesResults.removeFirst() : copiesResults[0]
        return try next.get()
    }
}

/// The journal replay's seams over a real journal file in a temporary
/// directory (or `journal`), with every outside call recorded.
final class DFHC2Fixture {
    static let hexA = "0000000000001234"     // alias "4660"
    static let copyA = CatalogPlaylistCopy(alias: "4660")
    static let copyB = CatalogPlaylistCopy(alias: "4661")
    static let playlistID = "pl.mix"
    static let title = "Mix"

    let root: URL
    let paths: DiscoverCopyPaths
    let journal: DiscoverRecoveryJournal
    let ops = FakePlaylistCopies()

    var spandacSelected = true
    var deleteResult: (String) -> DiscoverCopyDeleteResult = { _ in .kept }
    var onRestore: ((String) -> Void)?

    private(set) var toasts: [DiscoverToast] = []
    private(set) var deleteCalls: [String] = []
    private(set) var restoreCalls: [String] = []
    private(set) var adoptCalls: [String] = []
    private(set) var logs: [String] = []

    init(journal injected: DiscoverRecoveryJournal? = nil) {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("dfh-c2-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        paths = DiscoverCopyPaths(directory: root.appendingPathComponent("discover-copies"))
        journal = injected ?? FileDiscoverCopyJournalStore(paths: paths)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var seams: DiscoverRecoverySeams {
        DiscoverRecoverySeams(
            journal: journal,
            findCopies: { [self] id in try ops.copies(ofCatalogPlaylist: id) },
            deleteIfOwned: { [self] txn in
                deleteCalls.append(txn)
                return deleteResult(txn)
            },
            restoreModes: { [self] txn in
                restoreCalls.append(txn)
                onRestore?(txn)
            },
            adopt: { [self] txn, hex in adoptCalls.append("\(txn):\(hex)") },
            spandacDataSelected: { [self] in spandacSelected },
            now: Date.init,
            log: { [self] line in logs.append(line) })
    }

    func post(_ toast: DiscoverToast) { toasts.append(toast) }

    func seed(_ entries: DiscoverCopyEntry...) throws { try seedDiscoverJournal(entries, at: paths) }

    /// What is on the disk now, through a store of its own.
    func onDisk() throws -> [DiscoverCopyEntry] { try FileDiscoverCopyJournalStore(paths: paths).entries() }

    static func entry(_ txn: String, _ state: DiscoverCopyState, hex: String? = nil,
                      copySeen: Bool = false, told: Bool = false, watching: Bool = false,
                      priorShuffle: Bool? = nil, priorRepeat: String? = nil,
                      title: String = DFHC2Fixture.title) -> DiscoverCopyEntry {
        DiscoverCopyEntry(txn: txn, playlistID: playlistID, title: title, state: state, hex: hex,
                          copiesRead: 0, watching: watching, copySeen: copySeen, toldAtLaunch: told,
                          priorShuffle: priorShuffle, priorRepeat: priorRepeat, createdAt: 5, updatedAt: 5)
    }
}
