// tools/music/Sources/Commands/ScrobbleCommands.swift
import ArgumentParser
import Foundation
#if canImport(Darwin)
import Darwin
#endif

struct Scrobble: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "scrobble",
        abstract: "Manage opt-in Last.fm scrobbling and Discord Rich Presence.",
        subcommands: [ScrobbleStatus.self, ScrobbleAuth.self, ScrobbleOff.self, ScrobbleDiscord.self],
        defaultSubcommand: ScrobbleStatus.self
    )
}

enum SecretReadError: Error, Equatable {
    case notATerminal
    case terminalConfigFailed
}

/// Read a secret line from an interactive terminal with echo strictly disabled (I4).
/// Fails closed if stdin is not a TTY (use `--api-secret-stdin` instead) OR if either
/// `tcgetattr` or `tcsetattr` fails — never falls through to echoed input.
func readSecretLine(
    prompt: String,
    isTTY: () -> Bool = { isatty(STDIN_FILENO) == 1 },
    getAttr: (UnsafeMutablePointer<termios>) -> Int32 = { tcgetattr(STDIN_FILENO, $0) },
    setAttr: (UnsafePointer<termios>) -> Int32 = { tcsetattr(STDIN_FILENO, TCSANOW, $0) },
    readInput: () -> String? = { readLine() },
    writeOutput: (String) -> Void = { print($0, terminator: ""); fflush(stdout) }
) -> Result<String?, SecretReadError> {
    guard isTTY() else { return .failure(.notATerminal) }
    var orig = termios()
    guard getAttr(&orig) == 0 else { return .failure(.terminalConfigFailed) }
    var noEcho = orig
    noEcho.c_lflag &= ~UInt(ECHO)
    guard setAttr(&noEcho) == 0 else { return .failure(.terminalConfigFailed) }
    defer {
        _ = setAttr(&orig)
        writeOutput("\n")
    }
    writeOutput(prompt)
    return .success(readInput()?.trimmingCharacters(in: .whitespacesAndNewlines))
}

// MARK: - music scrobble status

struct ScrobbleStatus: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show Last.fm scrobbling and Discord Rich Presence status."
    )

    @Flag(name: .long, help: "Output JSON") var json = false

    func run() throws {
        let out = Self.perform(configStore: .live, queueStore: .live, json: json)
        print(out.text)
        if out.exit != 0 { throw ExitCode(out.exit) }
    }

    /// Pure renderable status check (never exposes `api_secret` or `session_key`).
    static func perform(configStore: ScrobbleConfigStore,
                        queueStore: ScrobbleQueueStore,
                        json: Bool,
                        now: Date = Date()) -> (text: String, exit: Int32) {
        let load = configStore.loadResult()
        let queueLoad = queueStore.loadResult(now: now)
        let queued = queueLoad.items.count
        let queueCorruptReason: String?
        if case .corrupt(let r) = queueLoad { queueCorruptReason = r } else { queueCorruptReason = nil }

        switch load {
        case .malformed(let reason):
            if json {
                let dict: [String: Any] = [
                    "config_path": configStore.path,
                    "config_valid": false,
                    "error": sanitizeLyricsText(reason),
                    "lastfm_enabled": false,
                    "discord_rpc": false,
                    "queued_scrobbles": queued,
                    "queue_corrupt": queueCorruptReason != nil,
                ]
                return (OutputFormat(mode: .json).render(dict), 1)
            }
            return ("Config error at \(configStore.path): \(sanitizeLyricsText(reason))\nBoth Last.fm and Discord RPC are off until fixed.", 1)

        case .missing, .loaded:
            let cfg = load.effectiveConfig
            let issues = cfg.validationIssues
            if json {
                var dict: [String: Any] = [
                    "config_path": configStore.path,
                    "config_valid": issues.isEmpty,
                    "lastfm_enabled": cfg.isLastFMReady,
                    "lastfm_username": cfg.lastfmUsername,
                    "queued_scrobbles": queued,
                    "queue_corrupt": queueCorruptReason != nil,
                    "discord_rpc": cfg.isDiscordReady,
                    "discord_client_id_configured": ScrobbleConfig.isValidDiscordClientID(cfg.discordClientID),
                ]
                if !issues.isEmpty { dict["validation_issues"] = issues }
                if let queueCorruptReason { dict["queue_error"] = sanitizeLyricsText(queueCorruptReason) }
                return (OutputFormat(mode: .json).render(dict), issues.isEmpty ? 0 : 1)
            }
            var lines: [String] = []
            if cfg.isLastFMReady {
                let who = cfg.lastfmUsername.isEmpty ? "authenticated" : "authenticated as \(cfg.lastfmUsername)"
                lines.append("Last.fm scrobbling: ON (\(who))")
            } else if cfg.lastfmEnabled {
                lines.append("Last.fm scrobbling: OFF (config has invalid or missing credentials — run: music scrobble auth)")
            } else {
                lines.append("Last.fm scrobbling: OFF (run: music scrobble auth)")
            }
            if let queueCorruptReason {
                lines.append("Offline scrobble queue unreadable (\(sanitizeLyricsText(queueCorruptReason))) — file preserved untouched.")
            } else if queued > 0 {
                lines.append("Queued offline scrobbles: \(queued)")
            }
            if cfg.isDiscordReady {
                lines.append("Discord Rich Presence: ON (client ID configured)")
            } else if cfg.discordRPC {
                lines.append("Discord Rich Presence: OFF (discord_rpc is true, but discord_client_id is missing or invalid)")
            } else {
                lines.append("Discord Rich Presence: OFF (run: music scrobble discord on --client-id <id>)")
            }
            return (lines.joined(separator: "\n"), issues.isEmpty ? 0 : 1)
        }
    }
}

/// Wait for Enter from the controlling terminal (`/dev/tty`) when stdin was
/// consumed by a pipe (e.g. `--api-secret-stdin`), falling back to `readLine()`
/// only when stdin itself is a TTY. Returns `false` if no interactive TTY exists
/// or EOF is received.
func waitForBrowserApprovalConfirmation(
    isStdinTTY: () -> Bool = { isatty(STDIN_FILENO) == 1 },
    readStdinLine: () -> String? = { readLine() },
    readControllingTTYLine: () -> String? = {
        guard let tty = fopen("/dev/tty", "r") else { return nil }
        defer { fclose(tty) }
        var buf = [CChar](repeating: 0, count: 64)
        guard fgets(&buf, Int32(buf.count), tty) != nil else { return nil }
        return String(cString: buf)
    }
) -> Bool {
    if isStdinTTY() {
        return readStdinLine() != nil
    }
    return readControllingTTYLine() != nil
}

// MARK: - music scrobble auth

struct ScrobbleAuth: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "auth",
        abstract: "Authenticate with Last.fm and enable scrobbling."
    )

    @Option(name: .long, help: "Last.fm API key (prompts interactively if omitted)") var apiKey: String?
    @Flag(name: .long, help: "Read Last.fm shared secret from standard input (avoids shell history/argv)") var apiSecretStdin = false

    func run() throws {
        let key: String
        if let provided = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !provided.isEmpty {
            key = provided
        } else {
            print("Last.fm API key (from https://www.last.fm/api/account/create):")
            guard let line = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty else {
                print("Aborted.")
                throw ExitCode.failure
            }
            key = line
        }

        let secret: String
        if apiSecretStdin {
            guard let line = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty else {
                print("Aborted (no shared secret read from stdin).")
                throw ExitCode.failure
            }
            secret = line
        } else {
            switch readSecretLine(prompt: "Last.fm shared secret (hidden): ") {
            case .success(let line):
                guard let line, !line.isEmpty else {
                    print("Aborted.")
                    throw ExitCode.failure
                }
                secret = line
            case .failure(.notATerminal):
                print("Cannot prompt for hidden secret without an interactive terminal (use --api-secret-stdin).")
                throw ExitCode.failure
            case .failure(.terminalConfigFailed):
                print("Aborted: unable to disable terminal echo for hidden secret input.")
                throw ExitCode.failure
            }
        }

        let out = Self.perform(
            apiKey: key,
            apiSecret: secret,
            configStore: .live,
            client: .live,
            promptApproval: { url in
                print("")
                print("Approve MusicTUI in your browser:")
                print("  \(url)")
                print("")
                print("Press Enter after clicking 'Yes, allow access'...")
                return waitForBrowserApprovalConfirmation()
            }
        )
        print(out.text)
        if out.exit != 0 { throw ExitCode(out.exit) }
    }

    static func perform(apiKey: String,
                        apiSecret: String,
                        configStore: ScrobbleConfigStore,
                        client: LastFMClient,
                        promptApproval: (String) -> Bool) -> (text: String, exit: Int32) {
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSecret = apiSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ScrobbleConfig.isValidLastFMCredential(cleanKey) else {
            return ("Invalid Last.fm API key format (expected 8-128 ASCII alphanumeric characters).", 1)
        }
        guard ScrobbleConfig.isValidLastFMCredential(cleanSecret) else {
            return ("Invalid Last.fm shared secret format (expected 8-128 ASCII alphanumeric characters).", 1)
        }

        if case .malformed(let reason) = configStore.loadResult() {
            return ("Refusing to overwrite malformed config at \(configStore.path): \(sanitizeLyricsText(reason))", 1)
        }

        let token: String
        switch client.fetchAuthToken(apiKey: cleanKey, apiSecret: cleanSecret) {
        case .success(let t):
            token = t
        case .failure(let err):
            return ("Couldn't start Last.fm auth: \(sanitizeLyricsText(err.localizedDescription))", 1)
        }

        let approvalURL = "https://www.last.fm/api/auth/?api_key=\(formURLEncodeComponent(cleanKey))&token=\(formURLEncodeComponent(token))"
        guard promptApproval(approvalURL) else {
            return ("No interactive terminal available to wait for browser approval. Re-run in a terminal.", 1)
        }

        let sessionKey: String
        let username: String
        switch client.fetchSession(apiKey: cleanKey, apiSecret: cleanSecret, token: token) {
        case .success(let s):
            guard ScrobbleConfig.isValidLastFMCredential(s.sessionKey),
                  ScrobbleConfig.isValidLastFMUsername(s.username) else {
                return ("Last.fm returned an invalid session or username.", 1)
            }
            sessionKey = s.sessionKey
            username = s.username
        case .failure(let err):
            return ("Couldn't complete Last.fm auth: \(sanitizeLyricsText(err.localizedDescription))", 1)
        }

        // Re-read and merge under exclusive file lock AFTER the browser wait so
        // concurrent edits (e.g. toggling Discord RPC or corrupting the file) are
        // never clobbered by a stale pre-auth snapshot (I5).
        var mergeError: String? = nil
        do {
            try configStore.update { latest in
                if case .malformed(let reason) = latest {
                    mergeError = "Refusing to overwrite malformed config at \(configStore.path): \(sanitizeLyricsText(reason))"
                    return nil
                }
                var cfg = latest.effectiveConfig
                cfg.lastfmEnabled = true
                cfg.lastfmAPIKey = cleanKey
                cfg.lastfmAPISecret = cleanSecret
                cfg.lastfmSessionKey = sessionKey
                cfg.lastfmUsername = username
                return cfg
            }
        } catch {
            return ("Couldn't save config to \(configStore.path).", 1)
        }
        if let mergeError { return (mergeError, 1) }

        let who = username.isEmpty ? "your Last.fm account" : username
        return ("Last.fm scrobbling enabled for \(who). Saved to \(configStore.path) (mode 0600).", 0)
    }
}

// MARK: - music scrobble off

struct ScrobbleOff: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "off",
        abstract: "Disable Last.fm scrobbling (and optionally Discord Rich Presence)."
    )

    @Flag(name: .long, help: "Also disable Discord Rich Presence") var all = false

    func run() throws {
        let out = Self.perform(configStore: .live, includeDiscord: all)
        print(out.text)
        if out.exit != 0 { throw ExitCode(out.exit) }
    }

    static func perform(configStore: ScrobbleConfigStore, includeDiscord: Bool) -> (text: String, exit: Int32) {
        // Fast path for missing config: never create a lock or config file when already off.
        if case .missing = configStore.loadResult() {
            return (includeDiscord ? "Last.fm scrobbling and Discord Rich Presence are already off."
                                   : "Last.fm scrobbling is already off.", 0)
        }
        var outcome: (String, Int32) = ("", 0)
        do {
            try configStore.update { latest in
                switch latest {
                case .missing:
                    outcome = (includeDiscord ? "Last.fm scrobbling and Discord Rich Presence are already off."
                                              : "Last.fm scrobbling is already off.", 0)
                    return nil
                case .malformed(let reason):
                    outcome = ("Refusing to overwrite malformed config at \(configStore.path): \(sanitizeLyricsText(reason))", 1)
                    return nil
                case .loaded(var cfg):
                    cfg.lastfmEnabled = false
                    if includeDiscord { cfg.discordRPC = false }
                    outcome = (includeDiscord ? "Disabled Last.fm scrobbling and Discord Rich Presence."
                                              : "Disabled Last.fm scrobbling.", 0)
                    return cfg
                }
            }
        } catch {
            return ("Couldn't save config to \(configStore.path).", 1)
        }
        return outcome
    }
}

// MARK: - music scrobble discord

struct ScrobbleDiscord: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "discord",
        abstract: "Enable or disable opt-in Discord Rich Presence."
    )

    @Argument(help: "'on' or 'off'") var mode: String
    @Option(name: .long, help: "Discord application Client ID (17-20 digit snowflake)") var clientId: String?

    func run() throws {
        let out = Self.perform(mode: mode, clientID: clientId, configStore: .live)
        print(out.text)
        if out.exit != 0 { throw ExitCode(out.exit) }
    }

    static func perform(mode: String, clientID: String?, configStore: ScrobbleConfigStore) -> (text: String, exit: Int32) {
        let normalized = mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized == "on" || normalized == "off" else {
            return ("Expected 'on' or 'off' (got '\(sanitizeLyricsText(mode))').", 1)
        }
        if normalized == "off", case .missing = configStore.loadResult() {
            return ("Discord Rich Presence is already off.", 0)
        }

        var outcome: (String, Int32) = ("", 0)
        do {
            try configStore.update { latest in
                if case .malformed(let reason) = latest {
                    outcome = ("Refusing to overwrite malformed config at \(configStore.path): \(sanitizeLyricsText(reason))", 1)
                    return nil
                }
                if normalized == "off" {
                    if case .missing = latest {
                        outcome = ("Discord Rich Presence is already off.", 0)
                        return nil
                    }
                    var cfg = latest.effectiveConfig
                    cfg.discordRPC = false
                    outcome = ("Disabled Discord Rich Presence.", 0)
                    return cfg
                }

                var cfg = latest.effectiveConfig
                if let provided = clientID?.trimmingCharacters(in: .whitespacesAndNewlines), !provided.isEmpty {
                    guard ScrobbleConfig.isValidDiscordClientID(provided) else {
                        outcome = ("Invalid Discord client ID: expected a valid non-zero 17-20 digit snowflake.", 1)
                        return nil
                    }
                    cfg.discordClientID = provided
                }
                guard ScrobbleConfig.isValidDiscordClientID(cfg.discordClientID) else {
                    outcome = ("Discord Rich Presence requires --client-id <17-20 digit Discord app ID>.", 1)
                    return nil
                }
                cfg.discordRPC = true
                outcome = ("Discord Rich Presence enabled. Saved to \(configStore.path) (mode 0600).", 0)
                return cfg
            }
        } catch {
            return ("Couldn't save config to \(configStore.path).", 1)
        }
        return outcome
    }
}
