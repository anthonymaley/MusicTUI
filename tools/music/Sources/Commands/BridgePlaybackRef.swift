import Foundation

/// What the CLI asks Bridge to play (score D2). Exhaustive switches over it
/// force every new case to be decided where a reference becomes a request.
enum BridgePlaybackRef: Equatable {
    /// `slice.play`: resume whatever Bridge has loaded.
    case resume
    /// `slice.queue` with `library_ids`.
    case libraryQueue(ids: [String], startRequired: Bool)
    /// `slice.queue` with `ids`: catalogue ids a Bridge op produced (a
    /// `.bridgeCatalog` row) or a song link named (Part 2 D6, D7).
    case catalogueQueue(ids: [String])
    /// `slice.playStation` {`id`,`name`} (Part 2 D6, P7): `music radio play`.
    /// `name` travels for Bridge's refusal of a station Apple does not carry.
    case station(id: String, name: String)
}

/// Bridge `play N`: queue the row, or refuse it with a sentence.
enum BridgeIndexRoute: Equatable {
    case queue(BridgePlaybackRef)
    case refuse(String)
}

/// Music.app `play N`: re-resolve the row by title as shipped, or refuse it.
enum MusicAppIndexRoute: Equatable {
    case reResolveByTitle
    case refuse(String)
}

/// The only way a cached row becomes a Bridge reference. Decides by `origin`
/// and never reads the id's text, so a catalogue or Music.app row whose id
/// happens to look like a library (or catalogue) id is still refused (score
/// D3; Part 2 D6). The origin names the namespace: a `.bridgeLibrary` id is
/// queued as a library id, a `.bridgeCatalog` id as a catalogue id.
func bridgeRef(forCachedRow row: SongResult, index: Int) -> BridgeIndexRoute {
    switch row.origin {
    case .bridgeLibrary:
        guard let id = row.bridgeID, !id.isEmpty else {
            return .refuse("Result \(index) has no \(companionName) id; run the search again.")
        }
        return .queue(.libraryQueue(ids: [id], startRequired: true))
    case .bridgeCatalog:
        guard let id = row.bridgeID, !id.isEmpty else {
            return .refuse("Result \(index) has no \(companionName) id; run the search again.")
        }
        return .queue(.catalogueQueue(ids: [id]))
    case .catalog, .library:
        // D10 (Part 2): replaces Part 1's `search --library` hint, since a
        // Bridge catalogue search now produces playable rows too.
        return .refuse("Result \(index) came from a MusicTUI or catalogue listing, so \(companionName) can't play it by its own id. With \(companionName) selected, run: music search \"\(row.title)\"  then  music play N")
    }
}

/// Music.app `play N` for a cached row: a Bridge row, library or catalogue,
/// with or without its id, is refused; every other origin keeps the shipped
/// re-resolve (score D3; Part 2 D6, D10). The refusal is about the saved row
/// on this route (the shipped MusicTUI `play N` body): it carries no identity this route can
/// use, so it is never re-resolved by title. It does not mean such rows can
/// never play on the MusicTUI output.
func musicAppIndexRoute(forCachedRow row: SongResult, index: Int) -> MusicAppIndexRoute {
    switch row.origin {
    case .bridgeLibrary:
        return .refuse("Result \(index) came from \(companionName)'s library, and that saved result can't be used on this route. Search again and pick from the current list, or switch Output to a \(companionName).")
    case .bridgeCatalog:
        return .refuse("Result \(index) came from \(companionName)'s catalogue search, and that saved result can't be used on this route. Search again and pick from the current list, or switch Output to a \(companionName).")
    case .catalog, .library:
        return .reResolveByTitle
    }
}

/// `add N` and `playlist create/add` with indices: if ANY resolved row is a
/// Bridge row (library or catalogue), the whole command is refused, naming
/// every Bridge row. nil when there are none. Called before any token read,
/// AppleScript or REST. A `.bridgeCatalog` row is refused by Anthony's Q3
/// default (Part 2 P6A, which would allow it, is out).
func bridgeRowsRefusal(_ rows: [SongResult]) -> String? {
    let bridgeIndices: [Int] = rows.compactMap { row in
        switch row.origin {
        case .bridgeLibrary, .bridgeCatalog: return row.index
        case .catalog, .library: return nil
        }
    }
    guard !bridgeIndices.isEmpty else { return nil }
    let list = bridgeIndices.map(String.init).joined(separator: ", ")
    return "Result(s) \(list) came from \(companionName) and can't be added to your library or a playlist yet. Search again with MusicTUI's own music data; if \(companionShortName) still supplies it, first choose \"\(stopUsingSpanDACText)\" on the Output tab."
}

/// Print a cached-row refusal the way the Bridge gate prints its refusals
/// (`refuseInBridge`): the sentence, or `{"ok":false,"error":…}` under `--json`.
/// The caller throws `ExitCode.failure`.
func printCachedRowRefusal(_ why: String, json: Bool) {
    print(cliFailureText(why, json: json))
}

/// The two inputs `add` and `playlist create/add` read before their shipped
/// bodies run (score S3, Revision 3's seam). Everything after them is the
/// shipped body calling the shipped concrete helpers; AppleScript and REST
/// effects in tests are counted and stopped by `ExternalCallTripwire`.
struct CachedRowCommandDeps {
    var readSongs: () throws -> [SongResult]
    /// Replaces every `AuthManager()` read on these paths. Throws only where
    /// the shipped command threw (`add`'s `require*` reads).
    var readAuth: () throws -> (dev: String?, user: String?, storefront: String)

    /// `playlist create/add`: tokens are optional reads, as shipped.
    static var live: CachedRowCommandDeps {
        CachedRowCommandDeps(
            readSongs: { try ResultCache().readSongs() },
            readAuth: {
                let auth = AuthManager()
                return (dev: try? auth.requireDeveloperToken(), user: auth.userToken(),
                        storefront: auth.storefront())
            })
    }

    /// `add`: both tokens are required and a missing or broken one throws the
    /// same `AuthError` it always has, in the same order.
    static var liveRequiringTokens: CachedRowCommandDeps {
        CachedRowCommandDeps(
            readSongs: { try ResultCache().readSongs() },
            readAuth: {
                let auth = AuthManager()
                let dev = try auth.requireDeveloperToken()
                let user = try auth.requireUserToken()
                return (dev: dev, user: user, storefront: auth.storefront())
            })
    }
}
