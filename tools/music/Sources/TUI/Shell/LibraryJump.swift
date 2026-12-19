// tools/music/Sources/TUI/Shell/LibraryJump.swift
import Foundation

/// What a single-key jump from Now Playing wants `LibraryScene` to open.
enum LibraryJumpTarget: Equatable {
    case artist(name: String)
    case album(title: String, artist: String)

    var subView: LibrarySubView {
        switch self {
        case .artist: return .artists
        case .album:  return .albums
        }
    }

    /// Honest toast when the loaded library has no matching entry (ANSI-sanitized).
    var notFoundMessage: String {
        switch self {
        case .artist(let name):
            return "'\(sanitizeLyricsText(name))' isn't in your library."
        case .album(let title, _):
            return "'\(sanitizeLyricsText(title))' isn't in your library."
        }
    }

    /// Honest toast when multiple library entries match without a unique disambiguator.
    var ambiguousMessage: String {
        switch self {
        case .artist(let name):
            return "Multiple '\(sanitizeLyricsText(name))' artists in your library — open Library to choose."
        case .album(let title, _):
            return "Multiple '\(sanitizeLyricsText(title))' albums in your library — open Library to choose."
        }
    }

    /// Honest toast when Companion's snapshot remained stale through bounded re-ask exhaustion.
    static var staleLibraryMessage: String {
        "\(companionName)'s library is still refreshing — try again in a moment."
    }
}

/// Shared ownership of quick-jump status toasts across `NowPlayingScene`, `Shell`, and
/// `LibraryScene` so a subsequent jump attempt cleanly withdraws a prior jump-failure
/// toast by ID without touching unrelated playback feedback.
final class JumpToastTracker {
    private let lock = NSLock()
    private var lastID: Int? = nil

    func post(_ text: String, error: Bool = false, to status: StatusStore) {
        lock.lock()
        let prev = lastID
        lock.unlock()
        if let prev { status.withdraw(prev) }
        let id = status.post(text, error: error)
        lock.lock()
        lastID = id
        lock.unlock()
    }

    func withdraw(from status: StatusStore) {
        lock.lock()
        let prev = lastID
        lastID = nil
        lock.unlock()
        if let prev { status.withdraw(prev) }
    }
}

/// Outcome of matching a jump target against a (possibly still streaming or refreshing) library list.
enum LibraryJumpMatchResult: Equatable {
    case matched(Int)
    case waitForMore
    case notFound
    case ambiguous
}

/// Synchronous pre-switch check run on `LibraryScene` before leaving Now Playing.
/// Only rejects without switching when the target list is already authoritatively loaded
/// for the current provenance (no stale re-ask or undrained replacement pending).
enum LibraryJumpPrecheck: Equatable {
    case readyToSwitch
    case notInLoadedLibrary(String)
    case ambiguousInLoadedLibrary(String)
}

/// Outcome of validating a Now Playing quick-jump keypress against current playback.
enum LibraryJumpResolution: Equatable {
    case jump(LibraryJumpTarget)
    case unavailable(String)
}

/// Pure keymap & metadata validation for Now Playing's library quick-jump keys:
/// - `a` / `A` → jump to current track's Artist in Library
/// - `b` / `B` → jump to current track's Album in Library
///
/// Returns `nil` for any other key.
func resolveLibraryJump(for key: KeyPress, active: NowPlayingState?) -> LibraryJumpResolution? {
    let wantArtist: Bool
    switch key {
    case .char("a"), .char("A"): wantArtist = true
    case .char("b"), .char("B"): wantArtist = false
    default: return nil
    }

    guard let active,
          !active.track.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return .unavailable("Nothing playing.")
    }

    if wantArtist {
        let artist = active.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !artist.isEmpty else {
            return .unavailable("No artist metadata for this track.")
        }
        return .jump(.artist(name: artist))
    } else {
        let album = active.album.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !album.isEmpty else {
            return .unavailable("No album metadata for this track.")
        }
        let artist = active.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        return .jump(.album(title: album, artist: artist))
    }
}

/// Extract the normalized primary artist name by stripping common featuring
/// suffixes (`feat.`, `ft.`, `featuring`, optionally parenthesized/bracketed).
/// Uses `normalizeArtist` (Unicode whitespace collapse, lowercase, Swift canonical
/// string equality; deliberately does not fold diacritics like `Björk` → `Bjork`).
/// Used ONLY as an authoritative post-load fallback after exact matching fails.
func primaryArtistName(_ raw: String) -> String {
    let norm = normalizeArtist(raw)
    guard !norm.isEmpty else { return "" }
    let markers = [
        " (feat. ", " (feat ", " (ft. ", " (ft ", " (featuring ",
        " [feat. ", " [feat ", " [ft. ", " [ft ", " [featuring ",
        " feat. ", " feat ", " ft. ", " ft ", " featuring ",
    ]
    var bestEnd = norm.endIndex
    for marker in markers {
        if let range = norm.range(of: marker), range.lowerBound < bestEnd {
            bestEnd = range.lowerBound
        }
    }
    let prefix = String(norm[..<bestEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
    return prefix.isEmpty ? norm : prefix
}

/// Match an artist name against `artists`.
///
/// - A unique exact normalized match resolves immediately (even while streaming/refreshing;
///   intentional low-latency trade-off rather than blocking every jump until the final page).
/// - Multiple exact normalized matches already present return `.ambiguous` rather than
///   selecting an arbitrary row.
/// - Primary-artist (`feat.`-stripped) fallback runs ONLY once `authoritative == true`
///   so a literal `"A feat. B"` artist row on a later page or replacement still wins first.
func matchLibraryArtist(name: String, in artists: [LibraryArtist], authoritative: Bool) -> LibraryJumpMatchResult {
    let norm = normalizeArtist(name)
    guard !norm.isEmpty else { return .notFound }

    let exactMatches = artists.indices.filter { normalizeArtist(artists[$0].name) == norm }
    if exactMatches.count == 1 { return .matched(exactMatches[0]) }
    if exactMatches.count > 1 { return .ambiguous }
    guard authoritative else { return .waitForMore }

    let primary = primaryArtistName(name)
    if primary != norm {
        let primaryMatches = artists.indices.filter { normalizeArtist(artists[$0].name) == primary }
        if primaryMatches.count == 1 { return .matched(primaryMatches[0]) }
        if primaryMatches.count > 1 { return .ambiguous }
    }
    return .notFound
}

/// Match an album `(title, artist)` against `albums`.
///
/// Precedence:
/// 1. Unique exact normalized `(title, artist)` — resolves immediately even while streaming/refreshing
///    (multiple exact normalized duplicates already present return `.ambiguous`).
/// 2. (Authoritative only, when artist metadata is EMPTY) Unique exact normalized title,
///    or `.ambiguous` when multiple albums share that title.
/// 3. (Authoritative only, when artist metadata is PRESENT) Require credible artist or
///    compilation evidence — NEVER open an unrelated artist's album just because its title
///    is unique in the local library (B2):
///    - Exact bare-primary artist match (`normalizeArtist(album.artist) == primaryArtistName(artist)`
///      when the track had a featuring suffix; does NOT equate two different collaborations).
///    - Sole `"Various Artists"` compilation with that exact title (when no non-compilation
///      same-title album competes).
///    - Multiple same-title albums with no artist match → `.ambiguous` (honest prompt).
///    - Single same-title album by an unrelated artist → `.notFound`.
func matchLibraryAlbum(title: String, artist: String, in albums: [LibraryAlbum], authoritative: Bool) -> LibraryJumpMatchResult {
    let normTitle = normalizeArtist(title)
    let normArtist = normalizeArtist(artist)
    guard !normTitle.isEmpty else { return .notFound }

    // Tier 1: exact (title, artist) match is unambiguous when unique; multiple exact
    // normalized duplicates return `.ambiguous` instead of guessing an arbitrary row.
    if !normArtist.isEmpty {
        let exactMatches = albums.indices.filter {
            normalizeArtist(albums[$0].name) == normTitle && normalizeArtist(albums[$0].artist) == normArtist
        }
        if exactMatches.count == 1 { return .matched(exactMatches[0]) }
        if exactMatches.count > 1 { return .ambiguous }
    }

    // Defer fallbacks, ambiguity, and absence until the list is authoritative (fully loaded
    // and no stale-snapshot replacement is pending).
    guard authoritative else { return .waitForMore }

    let titleMatches = albums.indices.filter { normalizeArtist(albums[$0].name) == normTitle }
    guard !titleMatches.isEmpty else { return .notFound }

    // Missing artist metadata: title-only match is valid when unique, ambiguous otherwise.
    if normArtist.isEmpty {
        return titleMatches.count == 1 ? .matched(titleMatches[0]) : .ambiguous
    }

    // Tier 2: exact bare primary artist credit (e.g. track "Daft Punk feat. Pharrell"
    // matching album artist "Daft Punk"). Never equates two different collaborations.
    let primary = primaryArtistName(artist)
    if primary != normArtist {
        let barePrimaryMatches = titleMatches.filter { normalizeArtist(albums[$0].artist) == primary }
        if barePrimaryMatches.count == 1 { return .matched(barePrimaryMatches[0]) }
        if barePrimaryMatches.count > 1 { return .ambiguous }
    }

    // Tier 3: compilation album ("Various Artists") ONLY when it is the sole album with
    // that title (no competing non-compilation candidate).
    if titleMatches.count == 1,
       normalizeArtist(albums[titleMatches[0]].artist) == "various artists" {
        return .matched(titleMatches[0])
    }

    // Multiple same-title albums exist in the library, none matching the track's artist -> ambiguous.
    if titleMatches.count > 1 {
        return .ambiguous
    }

    // Single same-title album belongs to an unrelated artist -> not found (never jump to wrong artist).
    return .notFound
}
