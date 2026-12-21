// How a SpanDAC-sourced row plays on the MusicTUI output (score: data route
// and output, C-HANDOFF and C-ADD).
//
// This step seeds the two protocols and refusing stubs only; nothing calls
// them yet. Owned songs (C-HANDOFF) and not-owned songs plus Discover
// containers (C-ADD) each get a real implementation in a later step, which
// replaces only the stub, not these protocols.
import Foundation

/// Plays a SpanDAC LIBRARY row (song, album, artist's songs, playlist) on the
/// MusicTUI output by resolving each track to the exact track already owned,
/// never by a title search.
protocol MusicTUIHandoff {
    /// Plays the rows, or refuses. The report says what was left out.
    /// `startRequired` is true only when the person picked the start row
    /// (the SpanDAC output's `start_required`): an unavailable pick refuses
    /// by name, while a whole play skips unavailable songs anywhere.
    @discardableResult
    func playLibrary(rows: [MusicRow], startAt: Int, startRequired: Bool, shuffle: Bool,
                     title: String) throws -> HandoffPlayReport
    /// The same play, for rows whose read also left `skippedVideos` playlist
    /// videos out: they are part of what the play reports, and of what its
    /// confirmation says if Music does not confirm the start.
    @discardableResult
    func playLibrary(rows: [MusicRow], startAt: Int, startRequired: Bool, shuffle: Bool,
                     title: String, skippedVideos: Int) throws -> HandoffPlayReport
    /// The same play, for rows from which `repeatedSongs` entries were already
    /// removed because the song was in the set before: the report says so, and
    /// so does what its confirmation says if Music does not confirm the start.
    @discardableResult
    func playLibrary(rows: [MusicRow], startAt: Int, startRequired: Bool, shuffle: Bool,
                     title: String, skippedVideos: Int, repeatedSongs: Int) throws -> HandoffPlayReport
    /// The same play, for rows from which SpanDAC left `skippedNotInLibrary`
    /// playlist songs out because they are not in the library (2026-11-07): the
    /// count is in the report BEFORE the play starts, so the line it posts, its
    /// unconfirmed warning and a late confirmation's restored line all lead with it.
    @discardableResult
    func playLibrary(rows: [MusicRow], startAt: Int, startRequired: Bool, shuffle: Bool,
                     title: String, skippedVideos: Int, repeatedSongs: Int,
                     skippedNotInLibrary: Int) throws -> HandoffPlayReport
}

extension MusicTUIHandoff {
    /// A hand-off with no confirmation of its own (a stub, a test spy): the
    /// videos join the report it returns.
    @discardableResult
    func playLibrary(rows: [MusicRow], startAt: Int, startRequired: Bool, shuffle: Bool,
                     title: String, skippedVideos: Int) throws -> HandoffPlayReport {
        var report = try playLibrary(rows: rows, startAt: startAt, startRequired: startRequired, shuffle: shuffle,
                                     title: title)
        report.skippedVideos = skippedVideos
        return report
    }

    /// A hand-off with no confirmation of its own: the repeated songs join the
    /// report it returns.
    @discardableResult
    func playLibrary(rows: [MusicRow], startAt: Int, startRequired: Bool, shuffle: Bool,
                     title: String, skippedVideos: Int, repeatedSongs: Int) throws -> HandoffPlayReport {
        var report = try playLibrary(rows: rows, startAt: startAt, startRequired: startRequired, shuffle: shuffle,
                                     title: title, skippedVideos: skippedVideos)
        report.repeatedSongs = repeatedSongs
        return report
    }

    /// A hand-off with no confirmation of its own: the songs SpanDAC skipped join
    /// the report it returns.
    @discardableResult
    func playLibrary(rows: [MusicRow], startAt: Int, startRequired: Bool, shuffle: Bool,
                     title: String, skippedVideos: Int, repeatedSongs: Int,
                     skippedNotInLibrary: Int) throws -> HandoffPlayReport {
        var report = try playLibrary(rows: rows, startAt: startAt, startRequired: startRequired, shuffle: shuffle,
                                     title: title, skippedVideos: skippedVideos, repeatedSongs: repeatedSongs)
        report.skippedNotInLibrary = skippedNotInLibrary
        return report
    }

    /// A whole play: no row was picked.
    @discardableResult
    func playLibrary(rows: [MusicRow], startAt: Int, shuffle: Bool, title: String) throws -> HandoffPlayReport {
        try playLibrary(rows: rows, startAt: startAt, startRequired: false, shuffle: shuffle, title: title)
    }
}

/// Refuses every call. The seeded default until a later step wires the real
/// hand-off through the undocumented persistent-ID alias.
struct RefusingHandoff: MusicTUIHandoff {
    struct Refused: Error, LocalizedError {
        var errorDescription: String? { pickASpanDACOutput }
    }
    @discardableResult
    func playLibrary(rows: [MusicRow], startAt: Int, startRequired: Bool, shuffle: Bool,
                     title: String) throws -> HandoffPlayReport {
        throw Refused()
    }
}

/// Adds a SpanDAC CATALOGUE row (search result, link, history row, Discover
/// track) to the library so it can play on the MusicTUI output, and makes or
/// finds a library playlist for a Discover container's tracks.
///
/// **R1 (2026-12-20).** The two `send…` requirements are TRANSPORT ONLY and
/// are called from nowhere but the consent-checking wrappers in the extension
/// below (`add`, `addBatch`, `ensurePlaylist`); a source-scan test
/// pins that. So every conformer, the real client and every test fake alike,
/// is reached only after the consent was checked and spent.
protocol SpanDACLibraryAdding {
    /// Whether a WRITE may be sent: the library ops are served AND the
    /// Companion validates the consent object on its own side
    /// (`library.consent_v1`, required since Phase 2).
    var canAdd: Bool { get }
    /// Whether the library READS (lookup, relations) are served, whatever the
    /// consent capability: what owned songs need to play by identity. A
    /// conformer that does not say defaults to `canAdd`.
    var offersLibraryReads: Bool { get }
    /// The capabilities the last `slice.status` read named, when this
    /// conformer read one (`offersLibraryReads` / `canAdd` read it); nil when
    /// none was read. The prompt asks it whether Companion listens on this
    /// Mac (`output.listen_mac`) without reading the status again.
    var advertisedCapabilities: [String]? { get }
    func lookup(catalogueIDs: [String]) throws -> [String: String?]
    /// Transport for `slice.libraryAdd`. Call `add(catalogueIDs:consent:)`.
    func sendLibraryAdd(catalogueIDs: [String], consent: LibraryAddConsent) throws
    /// Transport for `slice.libraryEnsurePlaylist`. Call
    /// `ensurePlaylist(name:catalogueIDs:consent:)`.
    func sendEnsurePlaylist(name: String, catalogueIDs: [String],
                            consent: LibraryAddConsent) throws -> (created: Bool, id: String, alias: String?)
}

extension SpanDACLibraryAdding {
    var offersLibraryReads: Bool { canAdd }
    var advertisedCapabilities: [String]? { nil }

    /// Whether a write may go: from the capabilities already read when there
    /// were any (no second status read), else `canAdd`.
    var consentValidated: Bool {
        advertisedCapabilities.map {
            spandacLibraryOpNames.allSatisfy($0.contains) && $0.contains(companionLibraryConsentCapability)
        } ?? canAdd
    }

    /// Adds catalogue songs to the library. A WRITE: `consent` is checked and
    /// spent first; a mismatch throws `LibraryAddConsentError` and sends nothing.
    /// `storefront`: the writer's, when known (checked against the consent's).
    func add(catalogueIDs: [String], consent: LibraryAddConsent, storefront: String? = nil) throws {
        try consent.consume(for: .addSongs(catalogueIDs, storefront: storefront))
        try sendLibraryAdd(catalogueIDs: catalogueIDs, consent: consent)
    }

    /// ONE batch of a consented add that is split across several writes
    /// (Companion takes at most `companionMaxIDsPerCall` ids a call). A WRITE:
    /// `consent.consumeBatch` checks the fence and that every id is agreed to
    /// and not sent in an earlier batch, and records the batch, before
    /// anything is sent; a mismatch throws and sends nothing.
    func addBatch(catalogueIDs: [String], consent: LibraryAddConsent, storefront: String? = nil) throws {
        guard catalogueIDs.count <= companionMaxIDsPerCall else {
            throw LibraryAddConsentError.tooMany(max: companionMaxIDsPerCall, attempted: catalogueIDs.count)
        }
        try consent.consumeBatch(for: .addSongs(catalogueIDs, storefront: storefront))
        try sendLibraryAdd(catalogueIDs: catalogueIDs, consent: consent)
    }

    /// Ensures a library playlist with exactly this name, seeded with these
    /// catalogue songs (which adds them). A WRITE, checked like `add`.
    func ensurePlaylist(name: String, catalogueIDs: [String],
                        consent: LibraryAddConsent) throws -> (created: Bool, id: String, alias: String?) {
        try consent.consume(for: .createPlaylist(name, ids: catalogueIDs))
        return try sendEnsurePlaylist(name: name, catalogueIDs: catalogueIDs, consent: consent)
    }
}

/// Refuses every call and reports no capability to add. The seeded default
/// until a later step wires the real `slice.libraryAdd` / `libraryLookup` /
/// `libraryEnsurePlaylist` ops.
struct RefusingLibraryAdding: SpanDACLibraryAdding {
    struct Refused: Error, LocalizedError {
        var errorDescription: String? { pickASpanDACOutput }
    }
    var canAdd: Bool { false }
    func lookup(catalogueIDs: [String]) throws -> [String: String?] { throw Refused() }
    func sendLibraryAdd(catalogueIDs: [String], consent: LibraryAddConsent) throws { throw Refused() }
    func sendEnsurePlaylist(name: String, catalogueIDs: [String],
                            consent: LibraryAddConsent) throws -> (created: Bool, id: String, alias: String?) {
        throw Refused()
    }
}
