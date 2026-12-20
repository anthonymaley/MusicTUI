// tools/music/Sources/Commands/CLILibraryConsent.swift
//
// R1 on the CLI (Option B plan §1.2). `music play N`, `music play <song link>`
// and the `--song` / "Title" "Artist" catalogue fallback used to add a song
// that was not in the library and then play it. Now they consult the
// `PlaybackPlanner`:
//   - in the library: plays as before, with no add;
//   - not (or not provably) in the library: refuses with exit code 7 and names
//     `--add-to-library`, saying how many songs it would add and how many are
//     already there;
//   - `--add-to-library`: mints the consent and runs today's add-then-play;
//   - `--listen-on-mac`: accepted, refused until Phase 2.
import ArgumentParser
import Foundation

/// The CLI's exit code for "playing this would add to your library and you
/// did not say --add-to-library". Distinct from 1 (failure) and 64
/// (ArgumentParser's usage error), so a script or the plugin can tell it apart
/// and ask the person.
let libraryConsentRequiredExitCode: Int32 = 7

/// What the person said on the command line about adding.
struct CLILibraryAddPolicy: Equatable {
    var addToLibrary = false
    var listenOnMac = false
    static let none = CLILibraryAddPolicy()
}

/// `--listen-on-mac` is reserved for Phase 2: refused, before anything is
/// read or played, on every output.
func refuseListenOnMac(_ policy: CLILibraryAddPolicy) throws {
    guard policy.listenOnMac else { return }
    // An ActionError, not print + ExitCode: thrown from inside `cliDispatch`
    // an ExitCode was reported a second time as "(ArgumentParser.ExitCode
    // error 1.)" (seen live 2026-12-20).
    throw ActionError(message: macListenArrivesLater)
}

/// The title a song link carries before its name is known. Never quoted in
/// a sentence: "That song isn't in your library", not "'That song' isn't".
let unnamedSongTitle = "That song"

/// `'Title'` for a real title, the bare placeholder for an unnamed song.
func quotedSongTitle(_ title: String) -> String {
    title == unnamedSongTitle ? title : "'\(title)'"
}

/// The refusal printed with exit code 7 (pure).
func cliLibraryConsentRefusal(_ request: LibraryAddConsentRequest) -> String {
    let songs = request.addCount == 1 ? "1 song" : "\(request.addCount) songs"
    var lines: [String] = []
    if request.addCount == 0 {
        lines.append("MusicTUI couldn't check whether \(quotedSongTitle(request.title)) is in your library, "
                     + "and playing it here could add it.")
    } else {
        lines.append("\(quotedSongTitle(request.title)) isn't in your library. Playing it would add \(songs) to your library "
                     + "(\(request.alreadyOwned) already there).")
    }
    if request.cantCheck > 0 {
        let n = request.cantCheck == 1 ? "1 song" : "\(request.cantCheck) songs"
        lines.append("\(n) couldn't be checked.")
    }
    lines.append("Nothing was added and nothing played.")
    lines.append("To add it to your library and play it, run the same command with --add-to-library.")
    return lines.joined(separator: "\n")
}

/// The same refusal as one JSON document (`--json`), pure.
func cliLibraryConsentRefusalJSON(_ request: LibraryAddConsentRequest) -> [String: Any] {
    ["played": false, "needsLibraryConsent": true, "title": request.title, "addCount": request.addCount,
     "alreadyInLibrary": request.alreadyOwned, "cantCheck": request.cantCheck, "flag": "--add-to-library",
     "exitCode": Int(libraryConsentRequiredExitCode)]
}

/// Prints the refusal and throws exit code 7.
func refuseForLibraryConsent(_ request: LibraryAddConsentRequest, json: Bool,
                             out: (String) -> Void = { print($0) }) throws -> Never {
    out(json ? OutputFormat(mode: .json).render(cliLibraryConsentRefusalJSON(request))
             : cliLibraryConsentRefusal(request))
    throw ExitCode(libraryConsentRequiredExitCode)
}

/// What a CLI catalogue play does, decided from the plan and the flags (pure).
enum CLICatalogPlayDecision: Equatable {
    /// In the library: play it with no add.
    case playOwned
    /// `--add-to-library`: add with this consent, then play.
    case addThenPlay(LibraryAddConsent)
    /// Exit 7 with this request's refusal.
    case refuseNeedsConsent(LibraryAddConsentRequest)
    /// Exit 1 with this sentence.
    case refuse(String)
}

func cliCatalogPlayDecision(song: CatalogSong, surface: PlaybackSurface, membership: LibraryMembershipSummary,
                            policy: CLILibraryAddPolicy, storefront: String?) -> CLICatalogPlayDecision {
    let plan = PlaybackPlanner.plan(PlaybackPlanInput(surface: surface, kind: .song, membership: membership,
                                                      output: .musicAppPlain, companion: .absent,
                                                      listenOnMacRequested: policy.listenOnMac))
    switch plan {
    case .playExisting:
        return .playOwned
    case .requiresConsent(let addCount, let owned, let cantCheck):
        // The add sends the song's own id: one song, whatever the counts say
        // (a song that cannot be checked is added only on --add-to-library,
        // which is the person's explicit yes to adding it).
        let request = LibraryAddConsentRequest.addSongs(title: song.title, ids: [song.id], addCount: max(addCount, 0),
                                                        alreadyOwned: owned, cantCheck: cantCheck,
                                                        storefront: storefront)
        guard policy.addToLibrary else { return .refuseNeedsConsent(request) }
        return .addThenPlay(.fromAddToLibraryFlag(request))
    case .playCompanion:
        return .refuse(pickASpanDACOutput)
    case .unavailable(let why):
        return .refuse(why)
    }
}

/// The web-API catalogue play, gated (R1): membership by the web API's
/// `relate=library` read (never a title match), the planner, then either a
/// play of the owned row with no add, today's add-then-play under the
/// `--add-to-library` consent, or the exit-7 refusal.
func playCatalogSongGated(api: RESTAPIBackend, backend: AppleScriptBackend, song: CatalogSong,
                          surface: PlaybackSurface, policy: CLILibraryAddPolicy,
                          membership: LibraryMembership? = nil) throws -> Bool {
    let source = membership ?? makeLibraryMembership(companion: nil, api: api)
    let summary = LibraryMembershipSummary(ids: [song.id], membership: source)
    switch cliCatalogPlayDecision(song: song, surface: surface, membership: summary, policy: policy,
                                  storefront: api.storefront) {
    case .playOwned:
        // Already his: the shipped resolution finds the owned row (no new row
        // appears, so it resolves the pre-existing one) and plays it. No add.
        return try addCatalogRowAndPlayBounded(backend: backend, title: song.title, artist: song.artist,
                                               album: song.album, resolveAttempts: 1, addToLibrary: {})
    case .addThenPlay(let consent):
        return try addCatalogRowAndPlayBounded(
            backend: backend, title: song.title, artist: song.artist, album: song.album,
            addToLibrary: { try syncRun { try await api.addToLibrary(songIDs: [song.id], consent: consent) } })
    case .refuseNeedsConsent(let request):
        try refuseForLibraryConsent(request, json: Music.isJSON)
    case .refuse(let why):
        print(why)
        throw ExitCode.failure
    }
}
