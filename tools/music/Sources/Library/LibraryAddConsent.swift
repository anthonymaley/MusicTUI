// tools/music/Sources/Library/LibraryAddConsent.swift
//
// Anthony's standing rule R1 (2026-12-20): never add songs, albums or playlists
// to a person's library without their explicit consent, on every surface (TUI,
// CLI, the Claude Code plugin). This file makes the rule mechanical.
//
// A `LibraryAddConsent` is bound to ONE mutation: its operation and declared
// side effects, the exact ids (ordered, duplicates kept) and a maximum add
// count, the storefront and account when known, the destination, and the
// routing fence at minting when there is one. It is single-use, and a newer
// fence supersedes it.
//
// It is checked AT THE MUTATION BOUNDARY: every function that can write to the
// library (`RESTAPIBackend.addToLibrary/createPlaylist/addTracksToPlaylist`,
// the Companion client's `add`, `ensurePlaylist` and `addCatalogPlaylist`, the
// AppleScript `duplicateLibraryTrack` and `createEmptyPlaylistViaAppleScript`)
// takes one and calls `consume(for:)` before it acts. A mismatch throws and
// nothing is written.
//
// It is MINTED only by the three named constructors below, and a source-scan
// test (`LibraryAddConsentScanTests`) fails when any of them is called outside
// its allowed files:
//   - `explicitCommand`: a command whose whole purpose is the add (`music add`,
//     `music playlist create/add/create-from/temp`, `music mix`, the
//     similar/suggest/new-releases picker's add and create-playlist keys);
//   - `fromConsentPrompt`: the TUI prompt's [A];
//   - `fromAddToLibraryFlag`: the CLI's `--add-to-library`.
//
// Exempt, by Anthony's current default (plan Q1): `__album__` internal
// containers of tracks he already owns (`AlbumContainerBuilder.swift`). They
// add no songs and are swept; they do not go through this type.
import Foundation

// MARK: - What a write is

/// The kinds of library mutation MusicTUI can make.
enum LibraryWriteOperation: String, Equatable, CaseIterable {
    /// Catalogue songs into the library: REST `POST /v1/me/library`,
    /// Companion `slice.libraryAdd`.
    case addSongs = "add_songs"
    /// A new library playlist, optionally seeded: REST
    /// `POST /v1/me/library/playlists`, AppleScript `make new playlist`,
    /// Companion `slice.libraryEnsurePlaylist`.
    case createPlaylist = "create_playlist"
    /// Tracks into an existing library playlist: REST
    /// `POST /v1/me/library/playlists/{id}/tracks`, AppleScript `duplicate` of
    /// an owned track.
    case addToPlaylist = "add_to_playlist"
    /// Apple's own library copy of a catalogue playlist: Companion
    /// `slice.libraryAddPlaylist`.
    case addCatalogPlaylist = "add_catalog_playlist"
}

/// What a write does to the library, declared by whoever mints the consent and
/// by the boundary that makes the write. The boundary's set must be inside the
/// consent's.
struct LibraryWriteSideEffects: OptionSet, Hashable, CustomStringConvertible {
    let rawValue: Int
    /// Songs that were not in the library are in it afterwards.
    static let addsSongsToLibrary = LibraryWriteSideEffects(rawValue: 1 << 0)
    /// A new playlist exists afterwards.
    static let createsPlaylist = LibraryWriteSideEffects(rawValue: 1 << 1)
    /// An existing playlist's tracks change.
    static let editsPlaylist = LibraryWriteSideEffects(rawValue: 1 << 2)
    /// A catalogue playlist (Apple's copy) is in the library afterwards.
    static let addsPlaylistToLibrary = LibraryWriteSideEffects(rawValue: 1 << 3)

    var names: [String] {
        var out: [String] = []
        if contains(.addsSongsToLibrary) { out.append("adds_songs_to_library") }
        if contains(.createsPlaylist) { out.append("creates_playlist") }
        if contains(.editsPlaylist) { out.append("edits_playlist") }
        if contains(.addsPlaylistToLibrary) { out.append("adds_playlist_to_library") }
        return out
    }
    var description: String { names.joined(separator: ",") }
}

/// Where a write lands.
enum LibraryWriteDestination: Equatable, CustomStringConvertible {
    /// The library itself (songs, or a catalogue playlist's copy).
    case library
    /// The library playlist with exactly this name.
    case playlist(String)
    /// CONSENT SIDE ONLY: any playlist whose name starts with this prefix. A
    /// temporary container is named by the code that makes it, after the
    /// person agreed, so the consent names the prefix; the write names the
    /// full name and is checked against it.
    case temporaryContainer(prefix: String)

    var description: String {
        switch self {
        case .library: return "library"
        case .playlist(let name): return "playlist:\(name)"
        case .temporaryContainer(let prefix): return "container:\(prefix)*"
        }
    }

    /// Whether a consent for `self` covers a write to `write`.
    func covers(_ write: LibraryWriteDestination) -> Bool {
        switch (self, write) {
        case (.library, .library): return true
        case (.playlist(let a), .playlist(let b)): return a == b
        case (.temporaryContainer(let prefix), .playlist(let name)): return !prefix.isEmpty && name.hasPrefix(prefix)
        default: return false
        }
    }
}

/// One write, as the boundary is about to make it.
struct LibraryWrite: Equatable, CustomStringConvertible {
    let operation: LibraryWriteOperation
    let sideEffects: LibraryWriteSideEffects
    /// Catalogue ids, in the order sent, duplicates kept. For an AppleScript
    /// duplicate of an owned track (no catalogue id) the id is
    /// `ownedTrackIdentity(title:artist:)`.
    let ids: [String]
    let destination: LibraryWriteDestination
    /// When the writer knows it (the web API's storefront; nil from
    /// Companion, which does not report one). Checked against the consent's
    /// only when both name one.
    var storefront: String? = nil
    var account: String? = nil

    var description: String {
        "\(operation.rawValue) ids=\(ids.count) to=\(destination) effects=\(sideEffects)"
    }

    // The writes MusicTUI makes, one constructor each, so every boundary
    // declares the same effects for the same operation.

    /// Catalogue songs into the library.
    static func addSongs(_ ids: [String], storefront: String? = nil) -> LibraryWrite {
        LibraryWrite(operation: .addSongs, sideEffects: .addsSongsToLibrary, ids: ids,
                     destination: .library, storefront: storefront)
    }

    /// A new playlist, seeded with catalogue songs when `ids` is not empty
    /// (which adds them to the library).
    static func createPlaylist(_ name: String, ids: [String], storefront: String? = nil) -> LibraryWrite {
        LibraryWrite(operation: .createPlaylist,
                     sideEffects: ids.isEmpty ? .createsPlaylist : [.createsPlaylist, .addsSongsToLibrary],
                     ids: ids, destination: .playlist(name), storefront: storefront)
    }

    /// Catalogue songs into an existing playlist. Apple adds a catalogue song
    /// put in a library playlist to the library as well, so that is declared.
    static func addCatalogSongsToPlaylist(_ name: String, ids: [String], storefront: String? = nil) -> LibraryWrite {
        LibraryWrite(operation: .addToPlaylist, sideEffects: [.editsPlaylist, .addsSongsToLibrary],
                     ids: ids, destination: .playlist(name), storefront: storefront)
    }

    /// A track the person already owns, duplicated into a playlist: no song is
    /// added to the library.
    static func addOwnedTrackToPlaylist(_ name: String, title: String, artist: String) -> LibraryWrite {
        LibraryWrite(operation: .addToPlaylist, sideEffects: .editsPlaylist,
                     ids: [ownedTrackIdentity(title: title, artist: artist)], destination: .playlist(name))
    }

    /// Apple's library copy of a catalogue playlist (a subscription copy).
    static func addCatalogPlaylist(_ playlistID: String) -> LibraryWrite {
        LibraryWrite(operation: .addCatalogPlaylist, sideEffects: [.addsPlaylistToLibrary, .addsSongsToLibrary],
                     ids: [playlistID], destination: .library)
    }
}

/// The identity a consent and a boundary use for an owned track that has no
/// catalogue id (an AppleScript duplicate by title and artist).
func ownedTrackIdentity(title: String, artist: String) -> String {
    "owned:\(title)\u{1F}\(artist)"
}

// MARK: - What a play path asks for

/// What a play path would have to add, said when it refuses for want of a
/// consent. The TUI prompt and the CLI's refusal are built from it, and
/// `LibraryAddConsent.fromConsentPrompt` / `.fromAddToLibraryFlag` mint a
/// consent for exactly this write.
struct LibraryAddConsentRequest: Equatable {
    /// What the person picked ("Kid A", a song's title).
    let title: String
    let operation: LibraryWriteOperation
    let sideEffects: LibraryWriteSideEffects
    /// The ids the write would send, ordered, duplicates kept.
    let ids: [String]
    let destination: LibraryWriteDestination
    var storefront: String? = nil
    var account: String? = nil
    /// Songs confirmed absent: what "Add N songs" counts. Never more than the
    /// distinct ids.
    let addCount: Int
    /// Songs confirmed in the library already.
    var alreadyOwned: Int = 0
    /// Songs whose membership could not be proven either way (owned but
    /// unresolved, ambiguous, or unreadable). Never added by this request.
    var cantCheck: Int = 0

    /// A request to add catalogue songs to the library.
    static func addSongs(title: String, ids: [String], addCount: Int? = nil, alreadyOwned: Int = 0,
                         cantCheck: Int = 0, storefront: String? = nil) -> LibraryAddConsentRequest {
        LibraryAddConsentRequest(title: title, operation: .addSongs, sideEffects: .addsSongsToLibrary, ids: ids,
                                 destination: .library, storefront: storefront,
                                 addCount: addCount ?? distinctCount(ids), alreadyOwned: alreadyOwned,
                                 cantCheck: cantCheck)
    }
}

// MARK: - The fence

/// The routing generation (or any other fence) a consent was minted under. A
/// consent whose fence has moved is superseded: a newer command, a source
/// flip or an output switch landed between the person's yes and the write.
struct LibraryAddFence {
    let label: String
    let minted: [Int]
    /// The fence now; nil when it cannot be read, which supersedes too.
    let read: () -> [Int]?
    /// For a fence minted for a REPLAY (`routingForReplay`): the play serial
    /// the replay must be admitted after, so it can pass it to the
    /// coordinator's `expectingPlaySerial` and be refused before admission
    /// (an admitted stale replay would itself supersede a newer play's
    /// reservation). Nil for any other fence.
    var replayAfterPlaySerial: Int? = nil

    init(label: String, minted: [Int], read: @escaping () -> [Int]?, replayAfterPlaySerial: Int? = nil) {
        self.label = label
        self.minted = minted
        self.read = read
        self.replayAfterPlaySerial = replayAfterPlaySerial
    }

    /// The routing coordinator's two epochs AND its play serial, as they stand
    /// now: an output switch, a data-source flip or any newer chosen-music
    /// play (even on the same output) after this supersedes the consent. Use
    /// it for a consent the play running NOW consumes (inside its branch).
    static func routing(_ coordinator: RoutingCoordinator) -> LibraryAddFence {
        let now = coordinator.consentStamp
        return routing(coordinator, minted: [now.epoch, now.dataEpoch, now.playSerial])
    }

    /// The fence for a consent a LATER play consumes: the prompt's [A]
    /// re-runs the play that raised the prompt, and that replay's own
    /// admission moves the play serial by exactly one. So the fence binds to
    /// the serial the prompt was raised under PLUS ONE. Mint it inside the
    /// branch that raises the prompt. Any other chosen-music play admitted
    /// between the prompt and the replay, or while the replay's add and wait
    /// run, makes the serial differ and supersedes the yes; so does a switch.
    /// Until the replay is admitted `isCurrent` is false by design.
    static func routingForReplay(_ coordinator: RoutingCoordinator) -> LibraryAddFence {
        let now = coordinator.consentStamp
        var fence = routing(coordinator, minted: [now.epoch, now.dataEpoch, now.playSerial + 1])
        fence.replayAfterPlaySerial = now.playSerial
        return fence
    }

    /// `routingForReplay` for a prompt raised AFTER its play's branch returned
    /// (review I1: membership is read outside the coordinator's lock): the
    /// fence binds to the reservation the branch took, never to the serial as
    /// it stands when the prompt is raised, so a play admitted in between can
    /// never make a stale prompt look current.
    static func routingForReplay(_ coordinator: RoutingCoordinator,
                                 reservation: RoutingReservation) -> LibraryAddFence {
        var fence = routing(coordinator, minted: [reservation.epoch, reservation.dataEpoch,
                                                  reservation.playSerial + 1])
        fence.replayAfterPlaySerial = reservation.playSerial
        return fence
    }

    private static func routing(_ coordinator: RoutingCoordinator, minted: [Int]) -> LibraryAddFence {
        LibraryAddFence(label: "routing", minted: minted,
                        read: { [weak coordinator] in
                            guard let coordinator else { return nil }
                            let now = coordinator.consentStamp
                            return [now.epoch, now.dataEpoch, now.playSerial]
                        })
    }

    var isCurrent: Bool { read() == minted }
}

// MARK: - The consent

/// Who said yes.
enum LibraryAddConsentOrigin: Equatable {
    case explicitCommand(ExplicitLibraryCommand)
    /// The TUI prompt's [A].
    case consentPrompt
    /// The CLI's `--add-to-library`.
    case addToLibraryFlag

    var wireName: String {
        switch self {
        case .explicitCommand(let command): return "command:\(command.rawValue)"
        case .consentPrompt: return "prompt"
        case .addToLibraryFlag: return "add_to_library_flag"
        }
    }
}

/// The commands whose whole purpose is a library or playlist write.
enum ExplicitLibraryCommand: String, Equatable, CaseIterable {
    case add = "music add"
    case playlistCreate = "music playlist create"
    case playlistAdd = "music playlist add"
    case playlistCreateFrom = "music playlist create-from"
    case playlistTemp = "music playlist temp"
    case mix = "music mix"
    /// The similar / suggest / new-releases picker's `a` (add) and `c`
    /// (create playlist) keys.
    case discoveryPicker = "music similar/suggest/new-releases picker"
}

/// Why a write was refused at the boundary. Nothing was written.
enum LibraryAddConsentError: Error, Equatable, LocalizedError {
    /// A play path needs the person's yes and does not have it.
    case required(LibraryAddConsentRequest)
    case alreadyUsed
    case superseded(fence: String)
    case wrongOperation(consented: LibraryWriteOperation, attempted: LibraryWriteOperation)
    case undeclaredSideEffects(LibraryWriteSideEffects)
    case wrongIDs
    case tooMany(max: Int, attempted: Int)
    case wrongDestination(consented: String, attempted: String)
    case wrongStorefront(consented: String, attempted: String)
    case wrongAccount

    var errorDescription: String? {
        switch self {
        case .required(let request):
            return libraryConsentRequiredLine(request)
        case .alreadyUsed:
            return "Nothing was added to your library: that permission was already used."
        case .superseded:
            return "Nothing was added to your library: something changed after you said yes. Try again."
        case .wrongOperation, .undeclaredSideEffects, .wrongIDs, .wrongDestination, .wrongStorefront,
             .wrongAccount:
            return "Nothing was added to your library: the add didn't match what you agreed to."
        case .tooMany(let max, let attempted):
            return "Nothing was added to your library: \(attempted) songs is more than the \(max) you agreed to."
        }
    }
}

/// The one-line refusal a play path gives when it needs a yes it does not
/// have. The TUI prompt (Phase 1, worker B) replaces it on screen; the CLI
/// prints `cliLibraryConsentRefusal` instead.
func libraryConsentRequiredLine(_ request: LibraryAddConsentRequest) -> String {
    let songs = request.addCount == 1 ? "1 song" : "\(request.addCount) songs"
    var line = request.addCount == 0
        ? "MusicTUI couldn't check whether '\(request.title)' is in your library, and playing it here could add it"
        : "'\(request.title)' isn't in your library. Playing it here would add \(songs) to your library"
    var extras: [String] = []
    if request.alreadyOwned > 0 { extras.append("\(request.alreadyOwned) already yours") }
    if request.cantCheck > 0 { extras.append("\(request.cantCheck) can't be checked") }
    if !extras.isEmpty { line += " (" + extras.joined(separator: ", ") + ")" }
    return line + "; nothing was added."
}

/// Consent to ONE library mutation. A reference type: being spent is state
/// every holder of it shares, so a copy cannot be spent twice.
///
/// Two ways to spend it, never both:
///   - `consume(for:)`: the whole agreed write, once.
///   - `consumeBatch(for:)` (`.addSongs` only): the agreed songs split across
///     several writes, as Companion's 100-id limit needs. Each agreed song may
///     be sent in at most ONE batch (a song is never re-added under it), a
///     song not agreed to never, the fence is checked at every batch, and the
///     distinct songs across all batches never exceed `maxAddCount`.
final class LibraryAddConsent: Equatable, CustomStringConvertible {
    let origin: LibraryAddConsentOrigin
    let operation: LibraryWriteOperation
    let sideEffects: LibraryWriteSideEffects
    /// Ordered, duplicates kept.
    let ids: [String]
    /// The most distinct ids the write (or all batches together) may carry.
    /// For a play's `.addSongs` request it is the request's `addCount`, the
    /// songs CONFIRMED absent: never the id count, so a request whose songs
    /// could not be checked (`addCount == 0`) adds nothing at all.
    let maxAddCount: Int
    let destination: LibraryWriteDestination
    let storefront: String?
    let account: String?
    let fence: LibraryAddFence?
    let nonce: UUID
    /// When the yes was given (A3): Companion refuses a consent older than
    /// 24 h, or more than 5 min in the future (`consent_refused`).
    let mintedAt: Date

    private enum Use {
        case unspent
        /// Spent whole on this write.
        case spent(LibraryWrite)
        /// Spent in batches; the distinct ids sent so far, in order.
        case batches(sent: [String])
    }

    private let lock = NSLock()
    private var use: Use = .unspent

    private init(origin: LibraryAddConsentOrigin, operation: LibraryWriteOperation,
                 sideEffects: LibraryWriteSideEffects, ids: [String], maxAddCount: Int,
                 destination: LibraryWriteDestination, storefront: String?, account: String?,
                 fence: LibraryAddFence?) {
        self.origin = origin
        self.operation = operation
        self.sideEffects = sideEffects
        self.ids = ids
        self.maxAddCount = maxAddCount
        self.destination = destination
        self.storefront = storefront
        self.account = account
        self.fence = fence
        self.nonce = UUID()
        self.mintedAt = Date()
    }

    // MARK: Minting (the ONLY three ways; the scan test pins where they are called)

    /// An explicit command whose whole purpose is this write. Minted right
    /// before the write it names, for exactly that write.
    static func explicitCommand(_ command: ExplicitLibraryCommand, for write: LibraryWrite,
                                account: String? = nil) -> LibraryAddConsent {
        LibraryAddConsent(origin: .explicitCommand(command), operation: write.operation,
                          sideEffects: write.sideEffects, ids: write.ids, maxAddCount: distinctCount(write.ids),
                          destination: write.destination, storefront: write.storefront,
                          account: account ?? write.account, fence: nil)
    }

    /// The TUI prompt's [A], for exactly the request the play path refused
    /// with. `fence` is the routing fence the replay must still hold when it
    /// writes (`LibraryAddFence.routingForReplay(_:)`, minted where the prompt
    /// was raised): a switch or a newer play after it supersedes the yes.
    static func fromConsentPrompt(_ request: LibraryAddConsentRequest,
                                  fence: LibraryAddFence?) -> LibraryAddConsent {
        LibraryAddConsent(request, origin: .consentPrompt, fence: fence)
    }

    /// The CLI's `--add-to-library`, for exactly the request the play path
    /// would otherwise have refused with.
    static func fromAddToLibraryFlag(_ request: LibraryAddConsentRequest,
                                     fence: LibraryAddFence? = nil) -> LibraryAddConsent {
        LibraryAddConsent(request, origin: .addToLibraryFlag, fence: fence)
    }

    private convenience init(_ request: LibraryAddConsentRequest, origin: LibraryAddConsentOrigin,
                             fence: LibraryAddFence?) {
        // A play's add is bounded by what membership CONFIRMED absent
        // (`addCount`), never by how many ids the request carries (B2).
        // Playlist-shaped writes are bound to their exact ids instead.
        let max = request.operation == .addSongs
            ? min(Swift.max(request.addCount, 0), distinctCount(request.ids))
            : distinctCount(request.ids)
        self.init(origin: origin, operation: request.operation, sideEffects: request.sideEffects,
                  ids: request.ids, maxAddCount: max, destination: request.destination,
                  storefront: request.storefront, account: request.account, fence: fence)
    }

    // MARK: Checking

    /// Whether it has been used at all (whole, or any batch).
    var isSpent: Bool {
        lock.lock(); defer { lock.unlock() }
        if case .unspent = use { return false }
        return true
    }

    /// The boundary's check: throws, and leaves the consent unspent, when
    /// `write` is not exactly what was agreed; otherwise spends it. Call it
    /// immediately before the write, and write only when it returns.
    func consume(for write: LibraryWrite) throws {
        lock.lock(); defer { lock.unlock() }
        guard case .unspent = use else { throw LibraryAddConsentError.alreadyUsed }
        try validate(write)
        use = .spent(write)
    }

    /// Whether `consume(for: write)` would succeed now, without spending it.
    func permits(_ write: LibraryWrite) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard case .unspent = use else { return false }
        return (try? validate(write)) != nil
    }

    /// The batch boundary's check (`.addSongs` only): throws, spending
    /// nothing, unless `write` is one more batch of songs agreed to and not
    /// sent in an earlier batch, under a fence that still holds, with the
    /// distinct songs of all batches within `maxAddCount`. Otherwise records
    /// the batch as sent. Call it immediately before each batch's write.
    func consumeBatch(for write: LibraryWrite) throws {
        lock.lock(); defer { lock.unlock() }
        let sent: [String]
        switch use {
        case .spent: throw LibraryAddConsentError.alreadyUsed
        case .unspent: sent = []
        case .batches(let earlier): sent = earlier
        }
        try validateBatch(write, sent: sent)
        use = .batches(sent: sent + write.ids)
    }

    /// Whether `consumeBatch(for: write)` would succeed now, without spending.
    func permitsBatch(_ write: LibraryWrite) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let sent: [String]
        switch use {
        case .spent: return false
        case .unspent: sent = []
        case .batches(let earlier): sent = earlier
        }
        return (try? validateBatch(write, sent: sent)) != nil
    }

    /// Why `consumeBatch(for: write)` would refuse now, spending nothing; nil
    /// when it would succeed. The play path says THIS reason (superseded,
    /// already used, not what was agreed), never a stand-in (review I3).
    func batchRefusal(_ write: LibraryWrite) -> LibraryAddConsentError? {
        lock.lock(); defer { lock.unlock() }
        let sent: [String]
        switch use {
        case .spent: return .alreadyUsed
        case .unspent: sent = []
        case .batches(let earlier): sent = earlier
        }
        do { try validateBatch(write, sent: sent) } catch let refusal as LibraryAddConsentError {
            return refusal
        } catch {
            return .wrongIDs
        }
        return nil
    }

    /// The agreed songs no batch has sent yet, in agreed order, each once
    /// (empty once the consent was spent whole).
    var unsentBatchIDs: [String] {
        lock.lock(); defer { lock.unlock() }
        switch use {
        case .spent: return []
        case .unspent: return orderedDistinct(ids)
        case .batches(let sent):
            let done = Set(sent)
            return orderedDistinct(ids).filter { !done.contains($0) }
        }
    }

    /// Throws `.superseded` when the fence has moved (or cannot be read);
    /// spends nothing. For a caller between batches or before a final play.
    func checkFence() throws {
        if let fence, !fence.isCurrent { throw LibraryAddConsentError.superseded(fence: fence.label) }
    }

    /// Whether the fence has moved (a switch, a source flip or a newer play).
    var isSuperseded: Bool { (try? checkFence()) == nil }

    private func validateBatch(_ write: LibraryWrite, sent: [String]) throws {
        guard operation == .addSongs else {
            throw LibraryAddConsentError.wrongOperation(consented: operation, attempted: write.operation)
        }
        try validateShape(write)
        // A batch names each song once, only songs agreed to, none sent before.
        guard Set(write.ids).count == write.ids.count, write.ids.allSatisfy(Set(ids).contains) else {
            throw LibraryAddConsentError.wrongIDs
        }
        guard Set(write.ids).isDisjoint(with: Set(sent)) else { throw LibraryAddConsentError.alreadyUsed }
        let total = Set(sent).union(write.ids).count
        guard total <= maxAddCount else { throw LibraryAddConsentError.tooMany(max: maxAddCount, attempted: total) }
    }

    private func validate(_ write: LibraryWrite) throws {
        try validateShape(write)
        let attempted = distinctCount(write.ids)
        guard attempted <= maxAddCount else {
            throw LibraryAddConsentError.tooMany(max: maxAddCount, attempted: attempted)
        }
        switch operation {
        case .addSongs:
            // Fewer is allowed (a song that turned up owned in the meantime is
            // not re-added); anything not agreed to is not.
            guard isSubMultiset(write.ids, of: ids) else { throw LibraryAddConsentError.wrongIDs }
        case .createPlaylist, .addToPlaylist, .addCatalogPlaylist:
            // A playlist is its order: exactly what was agreed.
            guard write.ids == ids else { throw LibraryAddConsentError.wrongIDs }
        }
    }

    /// Fence, operation, side effects, destination, storefront and account.
    private func validateShape(_ write: LibraryWrite) throws {
        try checkFence()
        guard write.operation == operation else {
            throw LibraryAddConsentError.wrongOperation(consented: operation, attempted: write.operation)
        }
        let undeclared = write.sideEffects.subtracting(sideEffects)
        guard undeclared.isEmpty else { throw LibraryAddConsentError.undeclaredSideEffects(undeclared) }
        guard destination.covers(write.destination) else {
            throw LibraryAddConsentError.wrongDestination(consented: destination.description,
                                                          attempted: write.destination.description)
        }
        if let mine = storefront, let theirs = write.storefront, mine.lowercased() != theirs.lowercased() {
            throw LibraryAddConsentError.wrongStorefront(consented: mine, attempted: theirs)
        }
        if let mine = account, let theirs = write.account, mine != theirs {
            throw LibraryAddConsentError.wrongAccount
        }
    }

    // MARK: Wire

    /// The `consent` object every Companion write carries (`library.consent_v1`,
    /// required since Phase 2).
    var wireObject: [String: Any] {
        var destinationWire: [String: Any]
        switch destination {
        case .library: destinationWire = ["kind": "library"]
        case .playlist(let name): destinationWire = ["kind": "playlist", "name": name]
        case .temporaryContainer(let prefix): destinationWire = ["kind": "container", "prefix": prefix]
        }
        return [
            "op": operation.rawValue,
            "side_effects": sideEffects.names,
            "ids": ids,
            "max_add": maxAddCount,
            "storefront": storefront as Any? ?? NSNull(),
            "destination": destinationWire,
            "fence": fence.map { ["label": $0.label, "value": $0.minted] as [String: Any] } as Any? ?? NSNull(),
            "origin": origin.wireName,
            "nonce": nonce.uuidString,
            // A3: Unix seconds.
            "minted_at": Int(mintedAt.timeIntervalSince1970),
        ]
    }

    var description: String {
        "LibraryAddConsent(\(origin.wireName), \(operation.rawValue), ids=\(ids.count), max=\(maxAddCount), "
            + "to=\(destination))"
    }

    static func == (lhs: LibraryAddConsent, rhs: LibraryAddConsent) -> Bool { lhs === rhs }
}

/// The capability a Companion advertises when it validates a `consent` object
/// on its own side (Phase 2, private repo).
///
/// REQUIRED since Phase 2 (2026-12-20, the release gate review B3 set for
/// v3.31.0): `SpanDACLibraryAdd.canAdd` demands it, and every Companion write
/// boundary (`slice.libraryAdd`, `slice.libraryEnsurePlaylist`,
/// `slice.libraryAddPlaylist`) refuses with `updateCompanionToAddFromHere`
/// and sends nothing to a Companion that has not advertised it. The consent
/// object always travels with a write. Explicit `music add` through
/// MusicTUI's own path (Music.app / the web API) is unaffected.
let companionLibraryConsentCapability = "library.consent_v1"

// MARK: - Helpers

func distinctCount(_ ids: [String]) -> Int { Set(ids).count }

/// Whether every element of `sub` occurs in `whole` at least as often.
func isSubMultiset(_ sub: [String], of whole: [String]) -> Bool {
    var counts: [String: Int] = [:]
    for id in whole { counts[id, default: 0] += 1 }
    for id in sub {
        guard let n = counts[id], n > 0 else { return false }
        counts[id] = n - 1
    }
    return true
}
