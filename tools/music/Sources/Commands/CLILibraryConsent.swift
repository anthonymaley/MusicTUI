// tools/music/Sources/Commands/CLILibraryConsent.swift
//
// R1 on the CLI (Option B plan §1.2). `music play N`, `music play <song link>`
// and the `--song` / "Title" "Artist" catalogue fallback used to add a song
// that was not in the library and then play it. Now they consult the
// `PlaybackPlanner`:
//   - in the library: plays as before, with no add;
//   - CONFIRMED absent: refuses with exit code 7, saying how many songs it
//     would add and how many are already there, and names the retry bound to
//     that exact song: `music play "<song link>" --add-to-library` (review I6:
//     a retry of `play N` could otherwise read a result cache that changed);
//   - not provably either (can't be checked, owned but unresolved, ambiguous):
//     refuses with exit code 7 WITH OR WITHOUT `--add-to-library`, and names
//     the explicit `music add --id <id>` instead (review B2): a play never
//     adds a song whose membership it could not prove;
//   - `--add-to-library` on a confirmed-absent song: mints the consent, bound
//     to that one song, and runs today's add-then-play;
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

/// The Apple Music song link a refusal names for its retry, so the retry is
/// bound to this exact catalogue id (review I6): `music play` parses it back
/// to the id (`appleMusicSongID`), whatever the result cache holds by then.
/// The storefront only fills the link's shape; the id is what is read.
func cliSongLink(catalogueID: String, storefront: String?) -> String {
    let sf = storefront.flatMap { $0.count == 2 && $0.allSatisfy { $0.isASCII && $0.isLetter } ? $0.lowercased() : nil }
    return "https://music.apple.com/\(sf ?? "us")/song/\(catalogueID)"
}

/// The one song a CLI play request names (the CLI plays one song at a time),
/// only when it is a well-formed catalogue song id (review round 2, B2): a
/// malformed id is never printed as a link or a retry.
private func requestedSongID(_ request: LibraryAddConsentRequest) -> String? {
    orderedDistinct(request.ids).count == 1 ? validCatalogueSongID(request.ids.first) : nil
}

/// Said when a CLI catalogue play's song has no well-formed catalogue id.
let malformedCatalogueSongRefusal =
    "That song has no valid Apple Music id, so MusicTUI won't add or play it. Nothing was added and nothing played."

/// Whether the request's song is CONFIRMED absent (the only case
/// `--add-to-library` may add).
func cliRequestIsConfirmedAbsent(_ request: LibraryAddConsentRequest) -> Bool { request.addCount > 0 }

/// The exact retry a refusal names (pure): `music play "<link>" --add-to-library`
/// for a confirmed-absent song; `music add --id <id>` for one whose membership
/// could not be proven (a play never adds it). Nil when the request names no
/// single song.
func cliLibraryConsentRetry(_ request: LibraryAddConsentRequest) -> String? {
    guard let id = requestedSongID(request) else { return nil }
    return cliRequestIsConfirmedAbsent(request)
        ? "music play \"\(cliSongLink(catalogueID: id, storefront: request.storefront))\" --add-to-library"
        : "music add --id \(id)"
}

/// The refusal printed with exit code 7 (pure).
func cliLibraryConsentRefusal(_ request: LibraryAddConsentRequest) -> String {
    let songs = request.addCount == 1 ? "1 song" : "\(request.addCount) songs"
    let confirmed = cliRequestIsConfirmedAbsent(request)
    var lines: [String] = []
    if confirmed {
        lines.append("\(quotedSongTitle(request.title)) isn't in your library. Playing it would add \(songs) to your library "
                     + "(\(request.alreadyOwned) already there).")
    } else {
        lines.append("MusicTUI couldn't check whether \(quotedSongTitle(request.title)) is in your library, "
                     + "so it won't add it to play it.")
    }
    if request.cantCheck > 0, request.cantCheck != distinctCount(request.ids) || confirmed {
        let n = request.cantCheck == 1 ? "1 song" : "\(request.cantCheck) songs"
        lines.append("\(n) couldn't be checked.")
    }
    lines.append("Nothing was added and nothing played.")
    let id = requestedSongID(request)
    switch (confirmed, cliLibraryConsentRetry(request)) {
    case (true, let retry?):
        lines.append("To add it to your library and play it, run: \(retry)")
    case (false, let retry?):
        lines.append("To add it to your library yourself, run: \(retry)")
        if let id {
            lines.append("Then play it with: music play \"\(cliSongLink(catalogueID: id, storefront: request.storefront))\"")
        }
    case (true, nil):
        lines.append("To add it to your library and play it, run the same command with --add-to-library.")
    case (false, nil):
        lines.append("Add it to your library with music add first, then play it.")
    }
    return lines.joined(separator: "\n")
}

/// The same refusal as one JSON document (`--json`), pure. `catalogueID` and
/// `retry` bind a retry to this exact song; `flag` is null when the flag
/// cannot help (membership not proven).
func cliLibraryConsentRefusalJSON(_ request: LibraryAddConsentRequest) -> [String: Any] {
    let confirmed = cliRequestIsConfirmedAbsent(request)
    var out: [String: Any] = [
        "played": false, "needsLibraryConsent": true, "title": request.title, "addCount": request.addCount,
        "alreadyInLibrary": request.alreadyOwned, "cantCheck": request.cantCheck,
        "membershipConfirmed": confirmed,
        "flag": confirmed ? "--add-to-library" as Any : NSNull(),
        "exitCode": Int(libraryConsentRequiredExitCode)]
    if let id = requestedSongID(request) {
        out["catalogueID"] = id
        out["songLink"] = cliSongLink(catalogueID: id, storefront: request.storefront)
    }
    if let retry = cliLibraryConsentRetry(request) { out["retry"] = retry }
    return out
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
    // Review round 2, B2: the id goes on to the consent, the add and a
    // printed retry, so a malformed one stops here, whatever membership said.
    guard isCatalogueSongID(song.id) else { return .refuse(malformedCatalogueSongRefusal) }
    let plan = PlaybackPlanner.plan(PlaybackPlanInput(surface: surface, kind: .song, membership: membership,
                                                      output: .musicAppPlain, companion: .absent,
                                                      listenOnMacRequested: policy.listenOnMac))
    switch plan {
    case .playExisting:
        return .playOwned
    case .requiresConsent(let addCount, let owned, let cantCheck):
        // The add sends the song's own id. Only a song membership CONFIRMED
        // absent may be added from a play, and only on --add-to-library (B2);
        // the consent is bound to `addCount`, so it can add nothing else. One
        // that could not be checked refuses even with the flag and names the
        // explicit `music add --id` instead.
        let request = LibraryAddConsentRequest.addSongs(title: song.title, ids: [song.id], addCount: max(addCount, 0),
                                                        alreadyOwned: owned, cantCheck: cantCheck,
                                                        storefront: storefront)
        guard policy.addToLibrary, cliRequestIsConfirmedAbsent(request),
              membership.statuses[song.id] == .absent else { return .refuseNeedsConsent(request) }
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
