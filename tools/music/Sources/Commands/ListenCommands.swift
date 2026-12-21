// tools/music/Sources/Commands/ListenCommands.swift
//
// Listening on this Mac without adding, on the CLI (Option B §2.2, §2.3):
//
//   music play <song link> --listen-on-mac
//   music play N --listen-on-mac        (a cached search result)
//   music output                        (where the sound is, and the session)
//   music output return                 (Return: back to the saved output)
//
// While a session holds, the transport verbs go to MusicTUI Companion's
// engine (`cliListenRedirect`, the first thing `cliDispatch` does), and every
// other Music.app play or transport is refused by the routing coordinator in
// the CLI's own sentence ("Run music output return to go back to <saved>
// first."). Each command reads the record afresh, so the CLI always uses the
// session and queue token the last process wrote: it attaches to whatever
// the TUI started, and the TUI to whatever it started.
import ArgumentParser
import Foundation

// MARK: - Sentences

/// The line a session's start prints.
func listenStartedLine(title: String, savedName: String) -> String {
    "Listening on this Mac without adding: \(terminalSafeLine(title)) · AAC 44.1 observed · Library unchanged. "
        + "Run music output return to go back to \(terminalSafeLine(savedName))."
}

let listenOnMacUsage =
    "--listen-on-mac plays an Apple Music song link or a search result number: "
    + "music play \"https://music.apple.com/…/song/…\" --listen-on-mac, or music play N --listen-on-mac."
let listenOnMacAddsNothing = "--listen-on-mac adds nothing to your library, so it can't be combined with --add-to-library."

// MARK: - play --listen-on-mac

/// What `--listen-on-mac` plays: one catalogue song and its title.
func listenOnMacTarget(args: [String], playlist: String?, album: String?, song: String?, artist: String?,
                       readSongs: () throws -> [SongResult]) throws -> (id: String, title: String) {
    guard playlist == nil, album == nil, song == nil, artist == nil, args.count == 1 else {
        throw ActionError(message: listenOnMacUsage)
    }
    let arg = args[0]
    if let id = appleMusicSongID(from: arg) { return (id, unnamedSongTitle) }
    if let n = Int(arg) {
        let rows = (try? readSongs()) ?? []
        guard let row = rows.first(where: { $0.index == n }) else {
            throw ActionError(message: "No result \(n). Run music search first.")
        }
        let id = row.bridgeID.flatMap(validCatalogueSongID) ?? validCatalogueSongID(row.catalogId)
        guard let id, row.origin != .bridgeLibrary else {
            throw ActionError(message: "Result \(n) is not an Apple Music catalogue song, so it can't be listened to on this Mac.")
        }
        return (id, row.title)
    }
    throw ActionError(message: listenOnMacUsage)
}

/// `music play ... --listen-on-mac`: starts (or replaces) the session.
func runPlayListenOnMac(args: [String], playlist: String?, album: String?, song: String?, artist: String?,
                        json: Bool, addToLibrary: Bool, env: CLIBridgeEnv,
                        readSongs: (() throws -> [SongResult])? = nil) throws {
    let readSongs = readSongs ?? { try env.cache.readSongs() }
    do {
        if addToLibrary { throw ActionError(message: listenOnMacAddsNothing) }
        guard let listen = env.listen else { throw ActionError(message: updateCompanionToListenOnMac) }
        let target = try listenOnMacTarget(args: args, playlist: playlist, album: album, song: song, artist: artist,
                                           readSongs: readSongs)
        let record: ListenSessionRecord
        let status: ListenStatus
        switch try listen.start(ids: [target.id], startIndex: 0, title: target.title) {
        case .started(let r, let s): record = r; status = s
        }
        let title = status.now?.title ?? target.title
        if json {
            env.out(OutputFormat(mode: .json).render(listenNowJSON(record: record, status: status)))
        } else {
            env.out(listenStartedLine(title: title, savedName: record.savedRoute.displayName))
        }
    } catch let error as ActionError {
        env.out(cliFailureText(error.message, json: json))
        throw ExitCode.failure
    }
}

// MARK: - The transport, redirected

/// Whether `action` was answered by the listen engine (true) or must route as
/// usual (false). Only the transport verbs and `now` are redirected; anything
/// else that touches playback is refused by the coordinator while the record
/// holds.
func cliListenRedirect(_ action: MusicTUIAction, json: Bool, env: CLIBridgeEnv) throws -> Bool {
    guard let listen = env.listen else { return false }
    guard case .held(let record) = listen.refresh() else { return false }
    let op: ListenTransportOp
    switch action {
    case .playPause, .stop: op = .pause
    case .cliPlayResume: op = .resume
    case .next: op = .next
    case .previous: op = .previous
    case .nowStatus: op = .status
    default: return false
    }
    do {
        var status: ListenStatus?
        if op == .status {
            // `music now` (Gemini I2): ONE poll; when it says the session
            // needs settling, recover (in the fence) and say what that found.
            let poll = listen.poll()
            status = poll?.status
            if poll?.needsRecovery == true || status == nil {
                switch try listen.recover() {
                case .ended(let line):
                    env.out(json ? OutputFormat(mode: .json).render(["listening": false, "line": line]) : line)
                    return true
                case .unreachable(let line):
                    if status == nil { throw ActionError(message: line) }
                case .none:
                    env.out(json ? OutputFormat(mode: .json).render(["listening": false]) : notListeningOnMacLine)
                    return true
                case .resumed, .inFlight:
                    break
                }
                // C-I4: render the reconciled record with ITS status only.
                status = listen.lastStatus
            }
        } else {
            status = try listen.transport(op)
        }
        // The record as it stands now, and only a status that is about it.
        guard let now = listen.refresh().heldRecord else {
            env.out(json ? OutputFormat(mode: .json).render(["listening": false]) : notListeningOnMacLine)
            return true
        }
        if let s = status, !ListenSessionController.isOurs(s, now) { status = nil }
        _ = record
        if json {
            env.out(OutputFormat(mode: .json).render(listenNowJSON(record: now, status: status)))
        } else {
            listenNowLines(record: now, status: status).forEach(env.out)
        }
        return true
    } catch let error as ActionError {
        env.out(cliFailureText(error.message, json: json))
        throw ExitCode.failure
    }
}

/// `music seek` while listening: relative positions read the engine's own.
func cliListenSeek(position: String, json: Bool, env: CLIBridgeEnv) throws -> Bool {
    guard let listen = env.listen, case .held = listen.refresh() else { return false }
    do {
        guard let target = parseSeekTarget(position) else { throw ActionError(message: seekPositionUsage) }
        // A relative seek reads the engine's position in the same fence as
        // the seek (I4): never a position read earlier.
        let status = try target.delta.map { try listen.seek(by: Double($0)) }
            ?? listen.seek(toSeconds: Double(target.absolute ?? 0))
        let record = listen.current.heldRecord
        if json {
            env.out(OutputFormat(mode: .json).render(record.map { listenNowJSON(record: $0, status: status) } ?? [:]))
        } else {
            // Gemini O3: where Companion says it is now (it clamps).
            let at = status.position.map { Int($0) } ?? (target.absolute ?? 0)
            env.out("Seeked to \(formatTime(max(0, at))) (listening on this Mac).")
        }
        return true
    } catch let error as ActionError {
        env.out(cliFailureText(error.message, json: json))
        throw ExitCode.failure
    }
}

// MARK: - now

func listenNowLines(record: ListenSessionRecord, status: ListenStatus?) -> [String] {
    var lines: [String] = []
    let title = status?.now?.title ?? record.title
    let artist = status?.now?.artist ?? ""
    let state: String
    switch status?.state {
    case .playing?: state = "Playing"
    case .starting?: state = "Starting"
    case .paused?: state = "Paused"
    case .stopped?: state = "Stopped"
    case nil: state = record.phase == .recovering ? "\(companionName) not reachable" : "Listening"
    }
    let song = artist.isEmpty ? terminalSafeLine(title) : "\(terminalSafeLine(title)) \u{2014} \(terminalSafeLine(artist))"
    lines.append("\(state): \(song)")
    if let pos = status?.position, let dur = status?.duration, dur > 0 {
        lines.append("\(formatTime(Int(pos))) / \(formatTime(Int(dur)))")
    }
    lines.append("Listening on this Mac without adding · AAC 44.1 observed · Library unchanged")
    lines.append("Run music output return to go back to \(terminalSafeLine(record.savedRoute.displayName)).")
    return lines
}

func listenNowJSON(record: ListenSessionRecord, status: ListenStatus?) -> [String: Any] {
    var dict: [String: Any] = [
        "output": "listen_mac", "phase": record.phase.rawValue, "libraryUnchanged": true,
        "savedOutput": record.savedRoute.displayName,
    ]
    if let status {
        dict["state"] = status.state.rawValue
        if let t = status.now?.title, !t.isEmpty { dict["track"] = t }
        if let a = status.now?.artist, !a.isEmpty { dict["artist"] = a }
        if let p = status.position { dict["position"] = Int(p) }
        if let d = status.duration { dict["duration"] = Int(d) }
        dict["format"] = status.format ?? NSNull()
    }
    return dict
}

// MARK: - music output [return]

struct OutputCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "output",
        abstract: "Where MusicTUI's sound goes, and going back after listening on this Mac.",
        subcommands: [OutputStatus.self, OutputReturn.self],
        defaultSubcommand: OutputStatus.self)
}

struct OutputStatus: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status", abstract: "Say whether MusicTUI is listening on this Mac, and where it goes back to.")
    @Flag(name: .long, help: "Output JSON") var json = false
    func run() throws { try runOutputStatus(json: json, env: .live()) }
}

struct OutputReturn: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "return",
        abstract: "Stop listening on this Mac and go back to your output. MusicTUI stays paused.")
    @Flag(name: .long, help: "Output JSON") var json = false
    func run() throws { try runOutputReturn(json: json, env: .live()) }
}

func runOutputStatus(json: Bool, env: CLIBridgeEnv) throws {
    guard let listen = env.listen else {
        env.out(json ? OutputFormat(mode: .json).render(["listening": false]) : notListeningOnMacLine)
        return
    }
    switch listen.refresh() {
    case .none:
        env.out(json ? OutputFormat(mode: .json).render(["listening": false]) : notListeningOnMacLine)
    case .unreadable(let why):
        env.out(cliFailureText(listenRecordUnreadableRefusal(why, surface: .cli), json: json))
        throw ExitCode.failure
    case .held(let record):
        let status = listen.poll()?.status
        if json {
            var dict = listenNowJSON(record: record, status: status)
            dict["listening"] = true
            env.out(OutputFormat(mode: .json).render(dict))
        } else {
            listenNowLines(record: record, status: status).forEach(env.out)
        }
    }
}

func runOutputReturn(json: Bool, env: CLIBridgeEnv) throws {
    guard let listen = env.listen else {
        env.out(json ? OutputFormat(mode: .json).render(["returned": false, "listening": false]) : notListeningOnMacLine)
        return
    }
    do {
        let outcome = try listen.returnToSavedOutput()
        if json {
            var dict: [String: Any] = ["line": outcome.line]
            switch outcome {
            case .notListening: dict["returned"] = false; dict["listening"] = false
            case .reset: dict["returned"] = true; dict["reset"] = true
            case .returned(let name, let route, let paused, _):
                dict["returned"] = true
                dict["output"] = name
                dict["musicTUIPauseConfirmed"] = paused
                // G-B2: every value a JSON one (no tuple from a multi-value case).
                switch route {
                case .verified:
                    dict["airplayVerified"] = true
                case .mismatch(let found, let missing, let failed):
                    dict["airplayVerified"] = false
                    dict["airplayFound"] = found
                    dict["airplayMissing"] = missing
                    dict["airplayFailed"] = failed
                case .notChecked(let why, let incomplete):
                    dict["airplayNotChecked"] = why
                    dict["routeUnverified"] = incomplete
                case .skipped(let why):
                    dict["airplaySkipped"] = why
                }
            }
            env.out(OutputFormat(mode: .json).render(dict))
        } else {
            env.out(outcome.line)
        }
    } catch let error as ActionError {
        env.out(cliFailureText(error.message, json: json))
        throw ExitCode.failure
    }
}
