// tools/music/Tests/MusicTests/MouseSupportTests.swift
import XCTest
#if canImport(Darwin)
import Darwin
#endif
@testable import music

private final class MouseScriptedInput {
    private var queue: [UInt8?]

    init(_ queue: [UInt8?]) {
        self.queue = queue
    }

    func next() -> UInt8? {
        guard !queue.isEmpty else { return nil }
        return queue.removeFirst()
    }

    func nextWithin(_ ms: Int32) -> UInt8? {
        guard !queue.isEmpty else { return nil }
        return queue.removeFirst()
    }
}

final class MouseSupportTests: XCTestCase {

    private let idle = NowPlayingSnapshot(outcome: .stopped, history: [], surrounding: [])

    override func tearDown() {
        KeyPress.resetInputForTesting()
        super.tearDown()
    }

    private func script(_ bytes: [UInt8?]) {
        let scripted = MouseScriptedInput(bytes)
        KeyPress.input = KeyPress.ByteInput(next: scripted.next, nextWithin: scripted.nextWithin)
    }

    private func sgrBytes(_ payload: String) -> [UInt8?] {
        [0x1B, 0x5B, 0x3C] + Array(payload.utf8).map { Optional($0) }
    }

    private func makeRouting(_ mode: PlaybackMode,
                             transport: @escaping (String, String) throws -> String = { _, _ in
                                 #"{"ok":true,"op":"slice.status","status":{"playback":"idle","contract":3,"authorization":"authorized","capabilities":[]}}"#
                             }) -> (RoutingCoordinator, PlaybackModeStore) {
        let dir = NSTemporaryDirectory() + "mouse-route-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let store = PlaybackModeStore(path: dir + "/mode.json")
        store.set(mode)
        let dataStore = DataProviderStore(path: dir + "/data.json")
        if mode != .musicApp { _ = dataStore.accept() }
        let rc = RoutingCoordinator(
            store: store,
            surface: .tui,
            dataStore: dataStore,
            makeSourceFor: { m in m.networkSourceID == nil ? SourceAppClient(path: "/nonexistent", transport: transport) : .failing(.notPaired) },
            makeDataClient: { SourceAppClient(path: "/nonexistent", transport: transport) },
            starter: NeverStartsMacSpanDAC()
        )
        return (rc, store)
    }

    // MARK: - SGR 1006 Exact Allowlist & Bounded Recovery

    func testSGRParserExactAllowlistAndMalformedRejection() {
        // Exact allowlist: 0 (left click), 64 (scroll up), 65 (scroll down), plus >223 coords.
        XCTAssertEqual(parseSGRMousePayload("0;12;5M"), MouseEvent(kind: .leftClick, col: 12, row: 5))
        XCTAssertEqual(parseSGRMousePayload("0;300;250M"), MouseEvent(kind: .leftClick, col: 300, row: 250))
        XCTAssertEqual(parseSGRMousePayload("64;42;18M"), MouseEvent(kind: .scrollUp, col: 42, row: 18))
        XCTAssertEqual(parseSGRMousePayload("65;42;18M"), MouseEvent(kind: .scrollDown, col: 42, row: 18))
        XCTAssertEqual(parseSGRMousePayload("0;10000;10000M"), MouseEvent(kind: .leftClick, col: 10_000, row: 10_000))

        // Releases, motion, modifiers, non-left buttons, horizontal wheel, auxiliary codes (B4).
        for rejected in [
            "0;12;5m", "64;12;5m",
            "32;12;5M", "35;12;5M",
            "1;12;5M", "2;12;5M", "3;12;5M",
            "4;12;5M", "8;12;5M", "16;12;5M", "68;12;5M",
            "66;12;5M", "67;12;5M",
            "128;12;5M", "192;12;5M", "193;12;5M", "256;12;5M",
            "0;0;5M", "0;12;0M", "0;10001;5M", "0;12;10001M",
            "0;12M", "0;12;5;1M", ";12;5M", "-1;12;5M", "0;12;5", "0;12;5X",
        ] {
            XCTAssertNil(parseSGRMousePayload(rejected), "Expected nil for \(rejected)")
        }
    }

    func testKeyPressDrainsMalformedAndOversizedSGRWithoutLeakingIntoKeysOrTextCapture() {
        // Normal click, release, scroll, trailing sentinel.
        script(sgrBytes("0;25;7M") + sgrBytes("0;25;7m") + sgrBytes("65;10;11M") + [UInt8(ascii: "q")])
        XCTAssertEqual(KeyPress.read(), .mouse(MouseEvent(kind: .leftClick, col: 25, row: 7)))
        XCTAssertNil(KeyPress.read())
        XCTAssertEqual(KeyPress.read(), .mouse(MouseEvent(kind: .scrollDown, col: 10, row: 11)))
        XCTAssertEqual(KeyPress.read(), .char("q"))

        // Oversized SGR (>256 bytes: 500 digits + 1;2;3M) drains across bounded reads with zero residue (B3).
        let hugeDigits = String(repeating: "9", count: 500)
        script(sgrBytes(hugeDigits + "1;2;3M") + [UInt8(ascii: "q")])
        var receivedAfterHuge: KeyPress?
        for _ in 0..<25 {
            if let k = KeyPress.read() { receivedAfterHuge = k; break }
        }
        XCTAssertEqual(receivedAfterHuge, .char("q"))

        // Malformed negative button code drains cleanly without leaking '-' to volume-down.
        script(sgrBytes("-1;2;3M") + [UInt8(ascii: "q")])
        XCTAssertNil(KeyPress.read())
        XCTAssertEqual(KeyPress.read(), .char("q"))

        // Unknown CSI final byte 'X' after 3 fields discards without leaking 'X' to Quiet.
        script(sgrBytes("0;1;2X") + [UInt8(ascii: "q")])
        XCTAssertNil(KeyPress.read())
        XCTAssertEqual(KeyPress.read(), .char("q"))

        // Immediate printable interruption on incomplete prefix (`ESC[<0;q`, 0ms gap) preserves 'q' (B3).
        script([0x1B, 0x5B, 0x3C, UInt8(ascii: "0"), UInt8(ascii: ";"), UInt8(ascii: "q")])
        XCTAssertNil(KeyPress.read())
        XCTAssertEqual(KeyPress.read(), .char("q"))

        // Truncated SGR + timeout + short delay (30ms < 250ms) drains delayed suffix (`12;5M`) and delivers 'q' (B3).
        var nowNs: UInt64 = 1_000_000_000
        KeyPress.monotonicNowNs = { nowNs }
        script([0x1B, 0x5B, 0x3C, UInt8(ascii: "0"), UInt8(ascii: ";"), nil]
            + Array("12;5Mq".utf8).map { Optional($0) })
        XCTAssertNil(KeyPress.read()) // timed out -> .afterTimeout
        nowNs += 30_000_000 // 30ms later
        XCTAssertNil(KeyPress.read()) // delayed suffix drained
        XCTAssertEqual(KeyPress.read(), .char("q"))

        // Truncated SGR + timeout + prolonged idle (5s >= 250ms) expires recovery so Space + q deliver intact (B3).
        script([0x1B, 0x5B, 0x3C, UInt8(ascii: "0"), UInt8(ascii: ";"), nil, 0x20, UInt8(ascii: "q")])
        XCTAssertNil(KeyPress.read()) // timed out -> .afterTimeout
        nowNs += 5_000_000_000 // 5 seconds idle
        XCTAssertEqual(KeyPress.read(), .space)
        XCTAssertEqual(KeyPress.read(), .char("q"))

        // Slow continuous malformed stream (10ms per byte across 80 digits = >800ms total > 250ms idle window):
        // draining refreshes the idle deadline from the LAST byte consumed, so zero digits leak into keys (B3).
        var slowBytes: [UInt8?] = [0x1B, 0x5B, 0x3C]
            + Array(String(repeating: "9", count: 80).utf8).map { Optional($0) }
            + Array("1;2;3Mq".utf8).map { Optional($0) }
        KeyPress.input = KeyPress.ByteInput(
            next: {
                guard !slowBytes.isEmpty else { return nil }
                nowNs += 10_000_000 // 10ms per byte
                return slowBytes.removeFirst()
            },
            nextWithin: { _ in
                guard !slowBytes.isEmpty else { return nil }
                nowNs += 10_000_000 // 10ms per byte
                return slowBytes.removeFirst()
            }
        )
        var afterSlow: KeyPress?
        for _ in 0..<10 {
            if let k = KeyPress.read() { afterSlow = k; break }
        }
        XCTAssertEqual(afterSlow, .char("q"))
        KeyPress.resetInputForTesting()

        // Truncated SGR + timeout followed immediately by a real keypress ('q') delivers 'q' intact.
        script([0x1B, 0x5B, 0x3C, UInt8(ascii: "0"), UInt8(ascii: ";"), nil, UInt8(ascii: "q")])
        XCTAssertNil(KeyPress.read())
        XCTAssertEqual(KeyPress.read(), .char("q"))

        // Interrupting Ctrl-C (0x03) with 0ms gap is pushed back and delivered intact.
        script([0x1B, 0x5B, 0x3C, UInt8(ascii: "0"), UInt8(ascii: ";"), 0x03])
        XCTAssertNil(KeyPress.read())
        XCTAssertEqual(KeyPress.read(), .ctrlC)

        // Interrupting fresh escape sequence (Up arrow) with 0ms gap is pushed back intact.
        script([0x1B, 0x5B, 0x3C, UInt8(ascii: "0"), 0x1B, 0x5B, 0x41])
        XCTAssertNil(KeyPress.read())
        XCTAssertEqual(KeyPress.read(), .up)

        // Malformed/oversized SGR inside a text-capturing Library filter types zero residue.
        let (rc, _) = makeRouting(.musicApp)
        let status = StatusStore()
        let lib = LibraryScene(
            backend: AppleScriptBackend(executable: "/usr/bin/true"),
            routing: rc,
            sources: LibraryDataSources(onAlbums: { _ in true }, onSongs: { _ in true },
                                        onArtists: { _ in true }, onAlbumTracks: { _, _ in [] },
                                        onArtistAlbums: { _ in [] }, onAlbumCover: { _ in nil }),
            appQueue: AppQueueStore(),
            status: status,
            actions: ActionRunner(status: status),
            warmUpSleep: { _ in },
            resultCache: temporaryResultCache().cache
        )
        _ = lib.handle(.char("/"))
        XCTAssertTrue(lib.capturesAllInput)
        script(sgrBytes("999999999999999999999999999999991;2;3M") + sgrBytes("-1;2;3M") + [UInt8(ascii: "z")])
        for _ in 0..<10 {
            if let k = KeyPress.read() {
                if case .mouse = k { continue }
                _ = lib.handle(k)
            }
        }
        let frame = shellLayout(width: 100, height: 30)
        let rendered = lib.render(frame: frame, snapshot: idle)
        XCTAssertTrue(rendered.contains("/\u{1B}[0m \u{1B}[97mz"))
        XCTAssertFalse(rendered.contains("999"))
        XCTAssertFalse(rendered.contains("-1"))
    }

    // MARK: - Async-Signal-Safe C Handler & Real PTY Subprocess Verification (B1, B2, I7)

    func testSignalMouseOffBytesAndDisarmedState() {
        let expected = Array("\u{1B}[?1006l\u{1B}[?1000l".utf8)
        XCTAssertEqual(terminalMouseOffBytes.count, expected.count)
        let actual = Array(UnsafeRawBufferPointer(start: terminalMouseOffBytes.base,
                                                  count: terminalMouseOffBytes.count))
        XCTAssertEqual(actual, expected)
        XCTAssertEqual(actual, Array(ANSICode.mouseTrackingOff.utf8))
        XCTAssertEqual(terminalMouseArmed, 0)
    }

    func testPTYRawModeNormalExitAndFatalSignalsRestoreTermiosAndMouseMode() throws {
        let pkgRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // MusicTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // tools/music
        let cSource = pkgRoot.appendingPathComponent("CTerminalSignal/TerminalSignalC.c")
        let includeDir = pkgRoot.appendingPathComponent("CTerminalSignal/include")
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("pty-signal-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let driverC = tmpDir.appendingPathComponent("driver.c")
        let driverBin = tmpDir.appendingPathComponent("driver")
        let driverSource = """
        #include "TerminalSignalC.h"
        #include <signal.h>
        #include <stdio.h>
        #include <stdlib.h>
        #include <string.h>
        #include <termios.h>
        #include <unistd.h>

        int main(int argc, char **argv) {
            int mouse = (argc > 1 && strcmp(argv[1], "mouse") == 0) ? 1 : 0;
            const char *mode = (argc > 2) ? argv[2] : "exit";
            if (strcmp(mode, "preserve_ign") == 0) {
                signal(SIGTERM, SIG_IGN);
            }
            if (!music_terminal_enter_raw_mode(mouse)) {
                return 2;
            }
            struct termios cur;
            if (tcgetattr(STDIN_FILENO, &cur) != 0) {
                return 3;
            }
            if ((cur.c_lflag & (ECHO | ICANON | ISIG)) != 0) {
                return 4;
            }
            const char *ready = "READY\\n";
            (void)write(STDOUT_FILENO, ready, strlen(ready));
            if (strcmp(mode, "wait") == 0) {
                for (;;) { pause(); }
            }
            if (strcmp(mode, "ctrlc") == 0) {
                unsigned char ch = 0;
                if (read(STDIN_FILENO, &ch, 1) != 1 || ch != 0x03) {
                    music_terminal_exit_raw_mode();
                    return 5;
                }
                music_terminal_exit_raw_mode();
                return 0;
            }
            music_terminal_exit_raw_mode();
            if (strcmp(mode, "preserve_ign") == 0) {
                struct sigaction cur_sa;
                if (sigaction(SIGTERM, NULL, &cur_sa) != 0 || cur_sa.sa_handler != SIG_IGN) {
                    return 6;
                }
            }
            return 0;
        }
        """
        try driverSource.write(to: driverC, atomically: true, encoding: .utf8)

        let cc = Process()
        cc.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        cc.arguments = ["-I", includeDir.path, cSource.path, driverC.path, "-o", driverBin.path]
        try cc.run()
        cc.waitUntilExit()
        XCTAssertEqual(cc.terminationStatus, 0, "Failed to compile C PTY signal driver")

        func runInPTY(mouse: Bool, mode: String, signalToSend: Int32? = nil, writeByte: UInt8? = nil) throws -> (output: String, exitCode: Int32, restoredLflag: tcflag_t) {
            var master: Int32 = -1
            var slave: Int32 = -1
            XCTAssertEqual(openpty(&master, &slave, nil, nil, nil), 0)
            defer {
                if master >= 0 { close(master) }
                if slave >= 0 { close(slave) }
            }

            var initial = termios()
            XCTAssertEqual(tcgetattr(slave, &initial), 0)
            initial.c_lflag |= tcflag_t(ECHO | ICANON | ISIG)
            XCTAssertEqual(tcsetattr(slave, TCSANOW, &initial), 0)

            let child = Process()
            child.executableURL = driverBin
            child.arguments = [mouse ? "mouse" : "nomouse", mode]
            let slaveHandle = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
            child.standardInput = slaveHandle
            child.standardOutput = slaveHandle
            child.standardError = slaveHandle
            try child.run()

            // Set master non-blocking and collect output until READY, then signal or send byte.
            let flags = fcntl(master, F_GETFL)
            _ = fcntl(master, F_SETFL, flags | O_NONBLOCK)
            var collected = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            var acted = false
            let deadline = Date().addingTimeInterval(5.0)
            while Date() < deadline {
                let n = Darwin.read(master, &buf, buf.count)
                if n > 0 {
                    collected.append(buf, count: n)
                }
                if !acted, let str = String(data: collected, encoding: .utf8), str.contains("READY") {
                    if let sig = signalToSend {
                        acted = true
                        kill(child.processIdentifier, sig)
                    } else if var b = writeByte {
                        acted = true
                        _ = Darwin.write(master, &b, 1)
                    }
                }
                if !child.isRunning {
                    // Drain any trailing bytes written by the exit/signal handler.
                    for _ in 0..<20 {
                        let m = Darwin.read(master, &buf, buf.count)
                        if m > 0 { collected.append(buf, count: m) }
                        else { usleep(5_000) }
                    }
                    break
                }
                usleep(5_000)
            }
            if child.isRunning {
                kill(child.processIdentifier, SIGKILL)
                child.waitUntilExit()
                XCTFail("PTY child timed out")
            }

            var after = termios()
            XCTAssertEqual(tcgetattr(slave, &after), 0)
            return (String(data: collected, encoding: .utf8) ?? "", child.terminationStatus, after.c_lflag)
        }

        let expectedFlags = tcflag_t(ECHO | ICANON | ISIG)

        // 1. Normal exit with mouse enabled.
        let normalMouse = try runInPTY(mouse: true, mode: "exit")
        XCTAssertEqual(normalMouse.exitCode, 0)
        XCTAssertTrue(normalMouse.output.contains(ANSICode.mouseTrackingOn))
        XCTAssertTrue(normalMouse.output.contains(ANSICode.mouseTrackingOff + ANSICode.showCursor + ANSICode.altScreenOff))
        XCTAssertEqual(normalMouse.restoredLflag & expectedFlags, expectedFlags)

        // 2. Normal exit with mouse disabled (--no-mouse opt-out).
        let normalNoMouse = try runInPTY(mouse: false, mode: "exit")
        XCTAssertEqual(normalNoMouse.exitCode, 0)
        XCTAssertFalse(normalNoMouse.output.contains(ANSICode.mouseTrackingOn))
        XCTAssertFalse(normalNoMouse.output.contains(ANSICode.mouseTrackingOff))
        XCTAssertTrue(normalNoMouse.output.contains(ANSICode.showCursor + ANSICode.altScreenOff))
        XCTAssertEqual(normalNoMouse.restoredLflag & expectedFlags, expectedFlags)

        // 3. Typed Ctrl-C (0x03) over raw PTY stdin triggers clean teardown (I7).
        let typedCtrlC = try runInPTY(mouse: true, mode: "ctrlc", writeByte: 0x03)
        XCTAssertEqual(typedCtrlC.exitCode, 0)
        XCTAssertTrue(typedCtrlC.output.contains(ANSICode.mouseTrackingOff + ANSICode.showCursor + ANSICode.altScreenOff))
        XCTAssertEqual(typedCtrlC.restoredLflag & expectedFlags, expectedFlags)

        // 4. Prior signal disposition (SIG_IGN) is preserved across enter/exit (I9).
        let preserved = try runInPTY(mouse: true, mode: "preserve_ign")
        XCTAssertEqual(preserved.exitCode, 0)

        // 5. Non-TTY stdin causes music_terminal_enter_raw_mode to return failure (0 -> exit 2) (I8).
        let nonTTY = Process()
        nonTTY.executableURL = driverBin
        nonTTY.arguments = ["mouse", "exit"]
        nonTTY.standardInput = FileHandle.nullDevice
        nonTTY.standardOutput = FileHandle.nullDevice
        nonTTY.standardError = FileHandle.nullDevice
        try nonTTY.run()
        nonTTY.waitUntilExit()
        XCTAssertEqual(nonTTY.terminationStatus, 2)

        // 6. Fatal signals SIGINT, SIGTERM, SIGHUP with mouse enabled.
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            let res = try runInPTY(mouse: true, mode: "wait", signalToSend: sig)
            XCTAssertEqual(res.exitCode, 128 + sig, "Expected 128+\(sig) exit status")
            XCTAssertTrue(res.output.contains(ANSICode.mouseTrackingOff + ANSICode.showCursor + ANSICode.altScreenOff),
                          "Missing mouse-off + restore bytes on signal \(sig)")
            XCTAssertEqual(res.restoredLflag & expectedFlags, expectedFlags,
                           "termios not restored on signal \(sig)")
        }

        // 7. SIGTERM with mouse disabled omits mouse-off while restoring terminal.
        let sigtermNoMouse = try runInPTY(mouse: false, mode: "wait", signalToSend: SIGTERM)
        XCTAssertEqual(sigtermNoMouse.exitCode, 128 + SIGTERM)
        XCTAssertFalse(sigtermNoMouse.output.contains(ANSICode.mouseTrackingOff))
        XCTAssertTrue(sigtermNoMouse.output.contains(ANSICode.showCursor + ANSICode.altScreenOff))
        XCTAssertEqual(sigtermNoMouse.restoredLflag & expectedFlags, expectedFlags)
    }

    // MARK: - Config, Opt-Out Precedence, and ArgumentParser CLI Verification (I5)

    func testTUIConfigStoreHandlesValidMalformedAndSymlinkFiles() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tui-config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let missing = dir.appendingPathComponent("missing.json")
        XCTAssertEqual(TUIConfigStore(path: missing.path).load(), TUIConfig(mouse: true))

        let disabled = dir.appendingPathComponent("disabled.json")
        try #"{"mouse": false, "futureKey": 42}"#.write(to: disabled, atomically: true, encoding: .utf8)
        XCTAssertEqual(TUIConfigStore(path: disabled.path).load(), TUIConfig(mouse: false))

        let enabled = dir.appendingPathComponent("enabled.json")
        try #"{"mouse": true}"#.write(to: enabled, atomically: true, encoding: .utf8)
        XCTAssertEqual(TUIConfigStore(path: enabled.path).load(), TUIConfig(mouse: true))

        let wrongType = dir.appendingPathComponent("wrong-type.json")
        try #"{"mouse": 0}"#.write(to: wrongType, atomically: true, encoding: .utf8)
        XCTAssertEqual(TUIConfigStore(path: wrongType.path).load(), TUIConfig(mouse: true))

        let malformed = dir.appendingPathComponent("bad.json")
        try "{not json".write(to: malformed, atomically: true, encoding: .utf8)
        XCTAssertEqual(TUIConfigStore(path: malformed.path).load(), TUIConfig(mouse: true))

        let link = dir.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: disabled)
        XCTAssertEqual(TUIConfigStore(path: link.path).load(), TUIConfig(mouse: true))
    }

    func testResolveMouseEnabledPrecedence() {
        XCTAssertTrue(resolveMouseEnabled(cliNoMouse: false, env: [:], config: TUIConfig(mouse: true)))
        XCTAssertFalse(resolveMouseEnabled(cliNoMouse: true, env: [:], config: TUIConfig(mouse: true)))
        XCTAssertFalse(resolveMouseEnabled(cliNoMouse: false, env: ["MUSICTUI_NO_MOUSE": "1"], config: TUIConfig(mouse: true)))
        XCTAssertFalse(resolveMouseEnabled(cliNoMouse: false, env: ["MUSICTUI_NO_MOUSE": "true"], config: TUIConfig(mouse: true)))
        XCTAssertFalse(resolveMouseEnabled(cliNoMouse: false, env: ["MUSICTUI_NO_MOUSE": " YES "], config: TUIConfig(mouse: true)))
        XCTAssertTrue(resolveMouseEnabled(cliNoMouse: false, env: ["MUSICTUI_NO_MOUSE": "0"], config: TUIConfig(mouse: true)))
        XCTAssertFalse(resolveMouseEnabled(cliNoMouse: false, env: ["MUSICTUI_NO_MOUSE": "0"], config: TUIConfig(mouse: false)))
        XCTAssertFalse(resolveMouseEnabled(cliNoMouse: false, env: [:], config: TUIConfig(mouse: false)))
    }

    func testMusicRootArgumentParserAndLaunchDecision() throws {
        func parseNow(_ args: [String]) throws -> Now {
            let cmd = try Music.parseAsRoot(args)
            guard let now = cmd as? Now else {
                XCTFail("Expected Now command for \(args), got \(type(of: cmd))")
                throw NSError(domain: "test", code: 1)
            }
            return now
        }

        let bare = try parseNow([])
        XCTAssertFalse(bare.json); XCTAssertFalse(bare.noMouse)
        XCTAssertTrue(shouldLaunchTUI(json: bare.json, isTTY: true))
        XCTAssertFalse(shouldLaunchTUI(json: bare.json, isTTY: false))

        let bareNoMouse = try parseNow(["--no-mouse"])
        XCTAssertFalse(bareNoMouse.json); XCTAssertTrue(bareNoMouse.noMouse)
        XCTAssertTrue(shouldLaunchTUI(json: bareNoMouse.json, isTTY: true))

        let explicitNow = try parseNow(["now"])
        XCTAssertFalse(explicitNow.json); XCTAssertFalse(explicitNow.noMouse)
        XCTAssertTrue(shouldLaunchTUI(json: explicitNow.json, isTTY: true))

        let explicitNowNoMouse = try parseNow(["now", "--no-mouse"])
        XCTAssertFalse(explicitNowNoMouse.json); XCTAssertTrue(explicitNowNoMouse.noMouse)
        XCTAssertTrue(shouldLaunchTUI(json: explicitNowNoMouse.json, isTTY: true))

        let trailingDashDash = try parseNow(["now", "--"])
        XCTAssertFalse(trailingDashDash.json); XCTAssertFalse(trailingDashDash.noMouse)
        XCTAssertTrue(shouldLaunchTUI(json: trailingDashDash.json, isTTY: true))

        let jsonOnly = try parseNow(["--json"])
        XCTAssertTrue(jsonOnly.json); XCTAssertFalse(jsonOnly.noMouse)
        XCTAssertFalse(shouldLaunchTUI(json: jsonOnly.json, isTTY: true))

        let jsonAndNoMouse = try parseNow(["now", "--no-mouse", "--json"])
        XCTAssertTrue(jsonAndNoMouse.json); XCTAssertTrue(jsonAndNoMouse.noMouse)
        XCTAssertFalse(shouldLaunchTUI(json: jsonAndNoMouse.json, isTTY: true))

        // ArgumentParser is case-sensitive on subcommand names and rejects unknown pre-subcommand flags.
        XCTAssertThrowsError(try Music.parseAsRoot(["NOW", "--no-mouse"]))
        XCTAssertThrowsError(try Music.parseAsRoot(["--no-mouse", "now"]))
    }

    // MARK: - Rendered ANSI Alignment for Tab Strip & Library Header (I6, I7)

    func testRenderedTabStripMatchesHitTestingAcrossFullDigitsHiddenAndClippedWidths() {
        let tabs: [(id: SceneID, title: String)] = [
            (.nowPlaying, "Now"), (.discover, "Discover"), (.library, "Library"),
            (.playlists, "Playlists"), (.radio, "Radio"), (.speakers, "Output"),
        ]

        // Full tier: parse ACTUAL rendered ANSI cells and verify exact column match.
        let full = shellLayout(width: 100, height: 30)
        let fullANSI = renderTabStrip(active: .nowPlaying, tabs: tabs, frame: full)
        let fullCells = parseRenderedRowCells(fullANSI)[full.tabsY] ?? [:]
        XCTAssertEqual(fullCells[3], "\u{266B}")
        XCTAssertEqual(String((6...8).compactMap { fullCells[$0] }), "Now")
        XCTAssertEqual(String((12...19).compactMap { fullCells[$0] }), "Discover")
        XCTAssertEqual(hitTestTab(col: 5, row: full.tabsY, tabs: tabs, frame: full), nil)
        XCTAssertEqual(hitTestTab(col: 6, row: full.tabsY, tabs: tabs, frame: full), .nowPlaying)
        XCTAssertEqual(hitTestTab(col: 9, row: full.tabsY, tabs: tabs, frame: full), nil)
        XCTAssertEqual(hitTestTab(col: 12, row: full.tabsY, tabs: tabs, frame: full), .discover)
        XCTAssertEqual(hitTestTab(col: 12, row: full.tabsY + 1, tabs: tabs, frame: full), nil)

        // Digits tier (height 15...18): "1" at col 6, "·" at col 7, "2" at col 8.
        let digits = shellLayout(width: 45, height: 17)
        let digitsANSI = renderTabStrip(active: .discover, tabs: tabs, frame: digits)
        let digitsCells = parseRenderedRowCells(digitsANSI)[digits.tabsY] ?? [:]
        XCTAssertEqual(digitsCells[6], "1")
        XCTAssertEqual(digitsCells[7], "\u{00B7}")
        XCTAssertEqual(digitsCells[8], "2")
        XCTAssertEqual(hitTestTab(col: 6, row: digits.tabsY, tabs: tabs, frame: digits), .nowPlaying)
        XCTAssertEqual(hitTestTab(col: 7, row: digits.tabsY, tabs: tabs, frame: digits), nil)
        XCTAssertEqual(hitTestTab(col: 8, row: digits.tabsY, tabs: tabs, frame: digits), .discover)

        // Hidden tier (bare): nothing rendered or clickable.
        let bare = shellLayout(width: 30, height: 10)
        XCTAssertEqual(renderTabStrip(active: .nowPlaying, tabs: tabs, frame: bare), "")
        XCTAssertTrue(tabHitRanges(tabs: tabs, frame: bare).isEmpty)

        // Narrow clipped full frame: rendered ANSI NEVER exceeds frame.width and matches hit ranges.
        let clipped = ShellFrame(width: 15, height: 24, barTier: .compact, tabStyle: .full,
                                 labelY: 1, tabsY: 2, ruleY: 3, bodyY: 5, bodyHeight: 16,
                                 barY: 0, barHeight: 0, footerY: 23, cellW: 8, cellH: 16)
        let clippedANSI = renderTabStrip(active: .nowPlaying, tabs: tabs, frame: clipped)
        let clippedCells = parseRenderedRowCells(clippedANSI)[2] ?? [:]
        XCTAssertLessThanOrEqual(clippedCells.keys.max() ?? 0, 15)
        XCTAssertEqual(String((12...15).compactMap { clippedCells[$0] }), "Disc")
        XCTAssertEqual(hitTestTab(col: 15, row: 2, tabs: tabs, frame: clipped), .discover)
        XCTAssertNil(hitTestTab(col: 16, row: 2, tabs: tabs, frame: clipped))
    }

    func testShellMouseDecisionGuardsDisabledResizeAndCapturingStates() {
        let tabs: [(id: SceneID, title: String)] = [(.nowPlaying, "Now"), (.library, "Library")]
        let frame = shellLayout(width: 100, height: 30)
        let clickLibrary = MouseEvent(kind: .leftClick, col: 12, row: frame.tabsY)
        let clickNow = MouseEvent(kind: .leftClick, col: 6, row: frame.tabsY)
        let clickBody = MouseEvent(kind: .leftClick, col: 20, row: frame.bodyY + 2)

        XCTAssertEqual(decideShellMouseAction(event: clickLibrary, mouseEnabled: false, terminalResized: false,
                                              sceneCapturing: false, activeScene: .nowPlaying, tabs: tabs, frame: frame), .ignore)
        // Pending SIGWINCH defers mouse dispatch so pre-resize geometry is never hit-tested (I1).
        XCTAssertEqual(decideShellMouseAction(event: clickLibrary, mouseEnabled: true, terminalResized: true,
                                              sceneCapturing: false, activeScene: .nowPlaying, tabs: tabs, frame: frame), .deferForResize)
        XCTAssertEqual(decideShellMouseAction(event: clickLibrary, mouseEnabled: true, terminalResized: false,
                                              sceneCapturing: true, activeScene: .nowPlaying, tabs: tabs, frame: frame), .ignore)
        XCTAssertEqual(decideShellMouseAction(event: clickNow, mouseEnabled: true, terminalResized: false,
                                              sceneCapturing: false, activeScene: .nowPlaying, tabs: tabs, frame: frame), .ignore)
        XCTAssertEqual(decideShellMouseAction(event: clickLibrary, mouseEnabled: true, terminalResized: false,
                                              sceneCapturing: false, activeScene: .nowPlaying, tabs: tabs, frame: frame), .switchTab(.library))
        XCTAssertEqual(decideShellMouseAction(event: clickBody, mouseEnabled: true, terminalResized: false,
                                              sceneCapturing: false, activeScene: .nowPlaying, tabs: tabs, frame: frame), .forwardToScene(clickBody))
    }

    func testHelpOverlayMouseScrollSwallowsClicksAndAdvertisesMouseOptOut() {
        var state = HelpOverlayState(isOpen: true, scrollOffset: 0)
        XCTAssertEqual(stepHelpOverlay(&state, key: .mouse(MouseEvent(kind: .scrollUp, col: 10, row: 10)),
                                       sceneCapturing: false, maxScroll: 3), .handled(needsRender: false))
        XCTAssertEqual(stepHelpOverlay(&state, key: .mouse(MouseEvent(kind: .scrollDown, col: 10, row: 10)),
                                       sceneCapturing: false, maxScroll: 3), .handled(needsRender: true))
        XCTAssertEqual(state.scrollOffset, 1)
        XCTAssertEqual(stepHelpOverlay(&state, key: .mouse(MouseEvent(kind: .leftClick, col: 6, row: 2)),
                                       sceneCapturing: false, maxScroll: 3), .handled(needsRender: false))
        XCTAssertTrue(state.isOpen)

        let globals = helpSections(for: .nowPlaying, mode: .musicApp)[1].entries
        XCTAssertTrue(globals.contains { $0.key == "Mouse" && $0.action.contains("--no-mouse") })
    }

    // MARK: - Progress Bar Seek Math, AppleScript Compilation, and Provenance Fencing (B5)

    func testProgressBarSeekTargetBoundariesAndAppleScriptCompilation() throws {
        let hit = ProgressBarHit(row: 15, startCol: 10, endCol: 29, duration: 200,
                                 stampEpoch: 1, stampDataEpoch: 1, track: "Track", artist: "Artist", album: "Album",
                                 bridgePersistentID: nil, bridgeQueueToken: nil, bridgeQueueIndex: nil)
        XCTAssertEqual(progressBarSeekTargetSeconds(col: 10, row: 15, hit: hit), 0)
        XCTAssertEqual(progressBarSeekTargetSeconds(col: 29, row: 15, hit: hit), 199)
        let mid = progressBarSeekTargetSeconds(col: 19, row: 15, hit: hit) ?? -1
        XCTAssertTrue((90...110).contains(Int(mid)))
        XCTAssertNil(progressBarSeekTargetSeconds(col: 9, row: 15, hit: hit))
        XCTAssertNil(progressBarSeekTargetSeconds(col: 30, row: 15, hit: hit))
        XCTAssertNil(progressBarSeekTargetSeconds(col: 15, row: 16, hit: hit))

        let oneSec = ProgressBarHit(row: 10, startCol: 5, endCol: 12, duration: 1,
                                    stampEpoch: 1, stampDataEpoch: 1, track: "Track", artist: "Artist", album: "Album",
                                    bridgePersistentID: nil, bridgeQueueToken: nil, bridgeQueueIndex: nil)
        XCTAssertEqual(progressBarSeekTargetSeconds(col: 12, row: 10, hit: oneSec), 0)

        // Verify generated AppleScript (with quotes, backslashes, album & duration guard) compiles cleanly with osacompile.
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("osacompile-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let body = absoluteSeekMusicAppScript(targetSeconds: 123,
                                              expectedTrack: #"Say "Hello" \ World"#,
                                              expectedArtist: #"A "B" Artist"#,
                                              expectedAlbum: #"Live "2026""#,
                                              expectedDuration: 240)
        let fullScript = "tell application \"Music\"\n\(body)\nend tell\n"
        let scpt = dir.appendingPathComponent("seek.scpt")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osacompile")
        proc.arguments = ["-o", scpt.path, "-e", fullScript]
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0, "Generated seek AppleScript failed to compile")
    }

    func testNowPlayingClickToSeekFencedAgainstOutputSwitchAndSameMetadataRecordingChange() throws {
        let seekSem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var livePlayback = "playing"
        var liveTitle = "Everything In Its Right Place"
        let liveArtist = "Radiohead"
        var liveDuration = 300.0
        var livePersistentID = "1001"
        var seekPositions: [Double] = []
        let (rc, _) = makeRouting(.source) { _, line in
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let op = obj["op"] as? String else {
                return #"{"ok":false}"#
            }
            if op == "slice.seek", let pos = obj["position"] as? Double {
                lock.lock(); seekPositions.append(pos); lock.unlock()
                seekSem.signal()
                return #"{"ok":true,"op":"slice.seek"}"#
            }
            lock.lock()
            let pb = livePlayback; let t = liveTitle; let a = liveArtist
            let dur = liveDuration; let pid = livePersistentID
            lock.unlock()
            return #"{"ok":true,"op":"slice.status","status":{"playback":"\#(pb)","title":"\#(t)","artist":"\#(a)","duration_s":\#(dur),"persistent_id":"\#(pid)","contract":3,"authorization":"authorized","capabilities":["seek"]}}"#
        }
        let status = StatusStore()
        let actions = ActionRunner(status: status)
        let scene = NowPlayingScene(
            backend: AppleScriptBackend(executable: "/usr/bin/true"),
            appQueue: AppQueueStore(),
            status: status,
            actions: actions,
            routing: rc,
            restArtworkAPI: nil,
            kittyEnabled: false
        )
        let frame = shellLayout(width: 110, height: 34)
        let np = NowPlayingState(track: "Everything In Its Right Place", artist: "Radiohead",
                                 album: "Kid A", duration: 300, position: 30, state: "playing")
        let bridge = BridgeNow(link: .answering, playback: "playing", title: np.track, artist: np.artist,
                               queue: .none, index: nil, persistentID: "1001", rawPersistentID: "1001")
        let snap = NowPlayingSnapshot(outcome: .active(np), history: [], surrounding: [], bridge: bridge)
        _ = scene.tick(snapshot: snap)
        let rendered = scene.render(frame: frame, snapshot: snap)
        let barRow = try XCTUnwrap(findRow(containing: "0:30 ", in: rendered))

        // 1. Happy path: seeks to 0.0 when output, playback state, persistent ID, and duration match.
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .leftClick, col: 8, row: barRow), frame: frame), .redraw)
        XCTAssertEqual(seekSem.wait(timeout: .now() + 2.0), .success)
        lock.lock(); XCTAssertEqual(seekPositions, [0.0]); lock.unlock()

        func runBlockedClickAndDrain(mutate: () -> Void) {
            let gate = DispatchSemaphore(value: 0)
            actions.run("Blocker") { _ = gate.wait(timeout: .now() + 2.0) }
            XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .leftClick, col: 15, row: barRow), frame: frame), .redraw)
            mutate()
            gate.signal()
            let drain = DispatchSemaphore(value: 0)
            actions.run("Drain") { drain.signal() }
            XCTAssertEqual(drain.wait(timeout: .now() + 2.0), .success)
        }

        // 2. Same title+artist recording with different duration (300s -> 120s) aborts seek (B5).
        runBlockedClickAndDrain { lock.lock(); liveDuration = 120.0; lock.unlock() }
        lock.lock(); XCTAssertEqual(seekPositions, [0.0]); liveDuration = 300.0; lock.unlock()

        // 3. Same title+artist+duration recording with different persistent ID aborts seek (B5).
        runBlockedClickAndDrain { lock.lock(); livePersistentID = "2002"; lock.unlock() }
        lock.lock(); XCTAssertEqual(seekPositions, [0.0]); livePersistentID = "1001"; lock.unlock()

        // 4. Stopped live status aborts seek (B5).
        runBlockedClickAndDrain { lock.lock(); livePlayback = "stopped"; lock.unlock() }
        lock.lock(); XCTAssertEqual(seekPositions, [0.0]); livePlayback = "playing"; lock.unlock()

        // 5. Different track title aborts seek (B5).
        runBlockedClickAndDrain { lock.lock(); liveTitle = "Kid A"; lock.unlock() }
        lock.lock(); XCTAssertEqual(seekPositions, [0.0]); liveTitle = "Everything In Its Right Place"; lock.unlock()

        // 6. Output switch before execution aborts seek via routing stamp (B5).
        let gate2 = DispatchSemaphore(value: 0)
        actions.run("Blocker2") { _ = gate2.wait(timeout: .now() + 2.0) }
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .leftClick, col: 15, row: barRow), frame: frame), .redraw)
        _ = try rc.switchMode(to: .musicApp, readiness: { .ready }, pauseOutgoing: { _ in true }, dropQueue: { _ in })
        gate2.signal()
        let drain2 = DispatchSemaphore(value: 0)
        actions.run("Drain2") { drain2.signal() }
        XCTAssertEqual(drain2.wait(timeout: .now() + 2.0), .success)
        lock.lock(); XCTAssertEqual(seekPositions, [0.0]); lock.unlock()

        // 7. Unknown position (-1728 / positionKnown: false) omits the progress bar and ignores clicks.
        let unknownNP = NowPlayingState(track: "Radio Stream", artist: "NTS", album: "",
                                        duration: 300, position: 0, state: "playing", positionKnown: false)
        let unknownSnap = NowPlayingSnapshot(outcome: .active(unknownNP), history: [], surrounding: [], bridge: bridge)
        _ = scene.tick(snapshot: unknownSnap)
        _ = scene.render(frame: frame, snapshot: unknownSnap)
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .leftClick, col: 8, row: barRow), frame: frame), .none)
    }

    func testRealPollerEnrichedPersistentIDAndRawQueueTokenWithoutUpNext() throws {
        // Real PlaybackPoller tick: (a) Companion omits persistent_id while poller enriches cover
        // persistentID from sent-row alias -> click-to-seek must STILL succeed; (b) Companion reports
        // queue_token with no reconstructed Up Next rows -> live queue_token drift must ABORT seek (B5).
        let seekSem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var liveToken = "tok-live"
        var seekCalls: [Double] = []
        let (rc, _) = makeRouting(.source) { _, line in
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let op = obj["op"] as? String else {
                return #"{"ok":false}"#
            }
            if op == "slice.seek", let pos = obj["position"] as? Double {
                lock.lock(); seekCalls.append(pos); lock.unlock()
                seekSem.signal()
                return #"{"ok":true,"op":"slice.seek"}"#
            }
            lock.lock(); let tok = liveToken; lock.unlock()
            // Note: NO `persistent_id`, and NO `row` / `next_rows` when testing token-without-Up-Next below.
            return #"{"ok":true,"op":"slice.status","status":{"playback":"playing","title":"Nude","artist":"Radiohead","position_s":25,"duration_s":255,"queue_token":"\#(tok)","row":0,"contract":3,"authorization":"authorized","capabilities":["seek"]}}"#
        }
        // Record a sent row with an alias so PlaybackPoller enriches `status.persistentID = "-999"` for art.
        let sentRow = MusicRow(id: "s1", title: "Nude", artist: "Radiohead", album: "In Rainbows",
                               kind: .song, alias: "-999")
        rc.recordSpanDACPlay([sentRow], token: "tok-live")

        let store = NowPlayingStore()
        let poller = PlaybackPoller(store: store, backend: AppleScriptBackend(executable: "/usr/bin/true"),
                                    appQueue: AppQueueStore(), queueStore: QueueStore(), routing: rc)
        poller.tick()
        let snap1 = store.read()
        XCTAssertEqual(snap1.bridge?.persistentID, "-999", "Poller should enrich cover persistentID from alias")
        XCTAssertNil(snap1.bridge?.rawPersistentID, "Raw wire persistentID must remain nil when omitted on wire")
        XCTAssertEqual(snap1.bridge?.rawQueueToken, "tok-live")

        let status = StatusStore()
        let actions = ActionRunner(status: status)
        let scene = NowPlayingScene(backend: AppleScriptBackend(executable: "/usr/bin/true"),
                                    appQueue: AppQueueStore(), status: status, actions: actions,
                                    routing: rc, restArtworkAPI: nil, kittyEnabled: false)
        let frame = shellLayout(width: 110, height: 34)
        _ = scene.tick(snapshot: snap1)
        let rendered1 = scene.render(frame: frame, snapshot: snap1)
        let barRow1 = try XCTUnwrap(findRow(containing: "0:25 ", in: rendered1))

        // Click succeeds despite alias enrichment!
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .leftClick, col: 8, row: barRow1), frame: frame), .redraw)
        XCTAssertEqual(seekSem.wait(timeout: .now() + 2.0), .success)
        lock.lock(); XCTAssertEqual(seekCalls, [0.0]); lock.unlock()

        // Part (b): Token present on wire with NO reconstructed Up Next rows (`spanDACQueueToken == nil`).
        rc.recordSpanDACPlay([], token: nil) // clears sent rows -> no Up Next rows reconstructed
        poller.tick()
        let snap2 = store.read()
        XCTAssertNil(snap2.spanDACQueueToken, "No Up Next rows shown")
        XCTAssertEqual(snap2.bridge?.rawQueueToken, "tok-live", "Raw queue_token still retained on BridgeNow")
        _ = scene.tick(snapshot: snap2)
        let rendered2 = scene.render(frame: frame, snapshot: snap2)
        let barRow2 = try XCTUnwrap(findRow(containing: "0:25 ", in: rendered2))

        // Block action queue and change live queue_token -> seek MUST abort!
        let gate = DispatchSemaphore(value: 0)
        actions.run("BlockTok") { _ = gate.wait(timeout: .now() + 2.0) }
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .leftClick, col: 15, row: barRow2), frame: frame), .redraw)
        lock.lock(); liveToken = "tok-other"; lock.unlock()
        gate.signal()
        let drain = DispatchSemaphore(value: 0)
        actions.run("DrainTok") { drain.signal() }
        XCTAssertEqual(drain.wait(timeout: .now() + 2.0), .success)
        lock.lock(); XCTAssertEqual(seekCalls, [0.0]); lock.unlock()
    }

    // MARK: - NowPlayingScene Stale Up Next, Wheel Bounds, Focus, Lyrics & DJ Box (B6, I2)

    func testNowPlayingUpNextStaleReplacementWheelFocusLyricsAndDJIsolation() throws {
        let (rc, _) = makeRouting(.musicApp)
        let status = StatusStore()
        let appQueue = AppQueueStore()
        let tracksA = [
            TrackListEntry(index: 1, name: "Track 1", artist: "Artist", isCurrent: true),
            TrackListEntry(index: 2, name: "Track 2", artist: "Artist", isCurrent: false),
            TrackListEntry(index: 3, name: "Track 3", artist: "Artist", isCurrent: false),
        ]
        appQueue.set(AppQueue(playlistName: "Chill", tracks: tracksA, currentIndex: 1))

        let lyricsLoader = LyricsLoader(cache: nil, fetcher: { _, _ in
            let lines = (1...30).map { LyricsLine(timeSeconds: Double($0 * 5), text: "Lyric line \($0)") }
            return .content(.synced(lines))
        })
        let scene = NowPlayingScene(
            backend: AppleScriptBackend(executable: "/usr/bin/true"),
            appQueue: appQueue,
            status: status,
            actions: ActionRunner(status: status),
            routing: rc,
            restArtworkAPI: nil,
            kittyEnabled: false,
            lyricsLoader: lyricsLoader
        )
        let frame = shellLayout(width: 110, height: 34)
        let np = NowPlayingState(track: "Track 1", artist: "Artist", album: "Album",
                                 duration: 200, position: 10, state: "playing")
        let snapA = NowPlayingSnapshot(outcome: .active(np), history: [], surrounding: tracksA)
        _ = scene.tick(snapshot: snapA)
        let rendered = scene.render(frame: frame, snapshot: snapA)
        let listX = 3 + nowPlayingLeftWidth(frameWidth: frame.width) + 2
        let firstRow = try XCTUnwrap(findRow(containing: "Track 2", in: rendered)) - 1

        // Wheel over tab strip / footer / left pane does NOTHING (I2).
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .scrollDown, col: 10, row: frame.tabsY), frame: frame), .none)
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .scrollDown, col: 10, row: frame.footerY), frame: frame), .none)
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .scrollDown, col: 5, row: firstRow), frame: frame), .none)

        // Focus control grid, then scrollUp at row 0 of Up Next: changing focus returns .redraw (never silent mutation!),
        // and a second scrollUp at row 0 (already focused) returns .none (I2).
        _ = scene.handle(.left)
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .scrollUp, col: listX + 2, row: firstRow), frame: frame), .redraw)
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .scrollUp, col: listX + 2, row: firstRow), frame: frame), .none)

        // Click Track 3 -> selects row 2; second click activates Enter and jumps appQueue to 3.
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .leftClick, col: listX + 2, row: firstRow + 2), frame: frame), .redraw)
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .leftClick, col: listX + 2, row: firstRow + 2), frame: frame), .redraw)
        let jumpDeadline = Date().addingTimeInterval(2.0)
        while Date() < jumpDeadline, appQueue.read()?.currentIndex != 3 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(appQueue.read()?.currentIndex, 3)

        // Equal-length stale Up Next replacement invalidates hit region and requests repaint (B6).
        let tracksB = [
            TrackListEntry(index: 1, name: "Other 1", artist: "Other", isCurrent: true),
            TrackListEntry(index: 2, name: "Other 2", artist: "Other", isCurrent: false),
            TrackListEntry(index: 3, name: "Other 3", artist: "Other", isCurrent: false),
        ]
        let snapB = NowPlayingSnapshot(outcome: .active(np), history: [], surrounding: tracksB)
        XCTAssertTrue(scene.tick(snapshot: snapB), "Row identity change must signal repaint")
        // Before repainting snapB, clicking the stale row position must be rejected.
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .leftClick, col: listX + 2, row: firstRow + 2), frame: frame), .none)

        // Blocked AppQueue replacement (both BEFORE repainting and AFTER enqueueing) & removal with spy backend (B6, I7).
        let spyDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("mouse-spy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: spyDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: spyDir) }
        let spyLog = spyDir.appendingPathComponent("calls.log")
        let spyBin = spyDir.appendingPathComponent("spy-osascript.sh")
        try "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"\(spyLog.path)\"\n".write(to: spyBin, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: spyBin.path)

        let actions2 = ActionRunner(status: status)
        let appQueue2 = AppQueueStore()
        appQueue2.set(AppQueue(playlistName: "Playlist A", tracks: tracksA, currentIndex: 1))
        let qID_A = appQueue2.snapshotProvenance().queueID
        let snapQueueA = NowPlayingSnapshot(outcome: .active(np), history: [], surrounding: tracksA,
                                            appQueueProvenance: .appQueue(qID_A))
        let scene2 = NowPlayingScene(
            backend: AppleScriptBackend(executable: spyBin.path),
            appQueue: appQueue2,
            status: status,
            actions: actions2,
            routing: rc,
            restArtworkAPI: nil,
            kittyEnabled: false
        )
        _ = scene2.tick(snapshot: snapQueueA)
        _ = scene2.render(frame: frame, snapshot: snapQueueA)
        // Select row 2 (Track 3).
        XCTAssertEqual(scene2.handleMouse(MouseEvent(kind: .leftClick, col: listX + 2, row: firstRow + 2), frame: frame), .redraw)

        // Case 1: Queue replaced with identical metadata BEFORE repainting unchanged snapQueueA (Codex B6 repro).
        appQueue2.set(AppQueue(playlistName: "Playlist B", tracks: tracksA, currentIndex: 1))
        // Disarms hit regions without spinning repaints while waiting for PlaybackPoller to refresh.
        XCTAssertFalse(scene2.tick(snapshot: snapQueueA), "Stale live-queue drift must disarm without repaint spin")
        _ = scene2.render(frame: frame, snapshot: snapQueueA) // repaints unchanged snapQueueA
        XCTAssertEqual(scene2.handleMouse(MouseEvent(kind: .leftClick, col: listX + 2, row: firstRow + 2), frame: frame), .none,
                       "Repainting stale snapQueueA must NEVER legitimize replacement queue B")
        XCTAssertFalse(scene2.tick(snapshot: snapQueueA), "Repeated ticks with stale snapshot must not spin repaints")
        XCTAssertEqual(appQueue2.read()?.playlistName, "Playlist B")
        XCTAssertEqual(appQueue2.read()?.currentIndex, 1)

        // Case 2: Queue replaced AFTER enqueueing on blocked action queue (identical metadata).
        let qID_B = appQueue2.snapshotProvenance().queueID
        let snapQueueB = NowPlayingSnapshot(outcome: .active(np), history: [], surrounding: tracksA,
                                            appQueueProvenance: .appQueue(qID_B))
        _ = scene2.tick(snapshot: snapQueueB)
        _ = scene2.render(frame: frame, snapshot: snapQueueB)
        let qGate1 = DispatchSemaphore(value: 0)
        actions2.run("BlockQ1") { _ = qGate1.wait(timeout: .now() + 2.0) }
        XCTAssertEqual(scene2.handleMouse(MouseEvent(kind: .leftClick, col: listX + 2, row: firstRow + 2), frame: frame), .redraw)
        appQueue2.set(AppQueue(playlistName: "Playlist C", tracks: tracksA, currentIndex: 1))
        qGate1.signal()
        let qDrain1 = DispatchSemaphore(value: 0)
        actions2.run("DrainQ1") { qDrain1.signal() }
        XCTAssertEqual(qDrain1.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(appQueue2.read()?.playlistName, "Playlist C")
        XCTAssertEqual(appQueue2.read()?.currentIndex, 1)

        // Case 3: Blocked AppQueue removal executes ZERO AppleScript / native playback fallback calls (B6, I7).
        let qID_C = appQueue2.snapshotProvenance().queueID
        let snapQueueC = NowPlayingSnapshot(outcome: .active(np), history: [], surrounding: tracksA,
                                            appQueueProvenance: .appQueue(qID_C))
        _ = scene2.tick(snapshot: snapQueueC)
        _ = scene2.render(frame: frame, snapshot: snapQueueC)
        let qGate2 = DispatchSemaphore(value: 0)
        actions2.run("BlockQ2") { _ = qGate2.wait(timeout: .now() + 2.0) }
        XCTAssertEqual(scene2.handleMouse(MouseEvent(kind: .leftClick, col: listX + 2, row: firstRow + 2), frame: frame), .redraw)
        appQueue2.clear()
        qGate2.signal()
        let qDrain2 = DispatchSemaphore(value: 0)
        actions2.run("DrainQ2") { qDrain2.signal() }
        XCTAssertEqual(qDrain2.wait(timeout: .now() + 2.0), .success)
        XCTAssertNil(appQueue2.read())
        let spyContents = (try? String(contentsOf: spyLog, encoding: .utf8)) ?? ""
        XCTAssertFalse(spyContents.contains("play ") || spyContents.contains("playlist "),
                       "Cleared app queue must NOT fall through to native/library AppleScript playback (logged: \(spyContents))")

        // Lyrics pane wheel scrolling (inside lyrics scrolls, outside returns .none).
        _ = scene.render(frame: frame, snapshot: snapA)
        _ = scene.handle(.char("y"))
        _ = scene.tick(snapshot: snapA)
        scene.waitForLyrics()
        _ = scene.tick(snapshot: snapA)
        _ = scene.render(frame: frame, snapshot: snapA)
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .scrollDown, col: 5, row: firstRow), frame: frame), .none)
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .scrollDown, col: listX + 2, row: firstRow), frame: frame), .redraw)
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .scrollUp, col: listX + 2, row: firstRow), frame: frame), .redraw)
        _ = scene.handle(.escape) // close lyrics

        // Focused DJ box captures all input -> mouse click & wheel ignored (I7).
        _ = scene.tick(snapshot: snapA)
        _ = scene.render(frame: frame, snapshot: snapA)
        // Move cursor to last row and press Down to enter DJ box.
        _ = scene.handle(.end)
        _ = scene.handle(.down)
        XCTAssertTrue(scene.capturesAllInput)
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .leftClick, col: listX + 2, row: firstRow), frame: frame), .none)
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .scrollUp, col: listX + 2, row: firstRow), frame: frame), .none)
        _ = scene.handle(.escape)
        XCTAssertFalse(scene.capturesAllInput)

        // Continuation menu captures all input -> mouse ignored.
        _ = scene.handle(.char("n"))
        _ = scene.tick(snapshot: snapA)
        _ = scene.render(frame: frame, snapshot: snapA)
        XCTAssertTrue(scene.capturesAllInput)
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .leftClick, col: listX + 2, row: firstRow), frame: frame), .none)
        _ = scene.handle(.escape)
        _ = scene.tick(snapshot: snapA)

        // Leaving tab clears hit geometry.
        _ = scene.render(frame: frame, snapshot: snapA)
        scene.resignedActive()
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .leftClick, col: listX + 2, row: firstRow), frame: frame), .none)
    }

    func testPlaybackPollerRefreshesSameTitleAppQueueReplacementAndBlocksStaleBridgeAfterOutputSwitch() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("poller-r4-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Real PlaybackPoller mid-track same-title app-queue replacement (B6-a):
        // replacing the queue with another queue starting on the same track title must
        // refresh `surrounding` and `appQueueProvenance` on the next poll tick.
        let pollBin = dir.appendingPathComponent("poll-osascript.sh")
        let pollScript = """
        #!/bin/sh
        case "$*" in
          *"player state as text"*)
            printf 'Nude\\037Radiohead\\037In Rainbows\\037255\\03730\\037playing\\n'
            ;;
          *)
            exit 0
            ;;
        esac
        """
        try pollScript.write(to: pollBin, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pollBin.path)

        let (musicRC, _) = makeRouting(.musicApp)
        let store = NowPlayingStore()
        let appQueue = AppQueueStore()
        let tracksA = [
            TrackListEntry(index: 1, name: "Nude", artist: "Radiohead", isCurrent: true),
            TrackListEntry(index: 2, name: "Weird Fishes", artist: "Radiohead", isCurrent: false),
            TrackListEntry(index: 3, name: "All I Need", artist: "Radiohead", isCurrent: false),
        ]
        appQueue.set(AppQueue(playlistName: "Queue A", tracks: tracksA, currentIndex: 1))
        let qID_A = appQueue.snapshotProvenance().queueID

        let poller = PlaybackPoller(
            store: store,
            backend: AppleScriptBackend(executable: pollBin.path),
            appQueue: appQueue,
            queueStore: QueueStore(path: dir.appendingPathComponent("q.json").path),
            routing: musicRC
        )
        poller.tick()
        let snap1 = store.read()
        XCTAssertEqual(snap1.appQueueProvenance, .appQueue(qID_A))
        XCTAssertEqual(snap1.surrounding.map(\.name), ["Nude", "Weird Fishes", "All I Need"])
        XCTAssertEqual(snap1.routingStamp?.epoch, musicRC.stamp.epoch)
        XCTAssertEqual(snap1.routingStamp?.dataEpoch, musicRC.stamp.dataEpoch)

        // Replace with Queue B starting on the SAME track title ("Nude").
        let tracksB = [
            TrackListEntry(index: 1, name: "Nude", artist: "Radiohead", isCurrent: true),
            TrackListEntry(index: 2, name: "Reckoner", artist: "Radiohead", isCurrent: false),
            TrackListEntry(index: 3, name: "Videotape", artist: "Radiohead", isCurrent: false),
        ]
        appQueue.set(AppQueue(playlistName: "Queue B", tracks: tracksB, currentIndex: 1))
        let qID_B = appQueue.snapshotProvenance().queueID
        XCTAssertNotEqual(qID_A, qID_B)

        poller.tick()
        let snap2 = store.read()
        XCTAssertEqual(snap2.appQueueProvenance, .appQueue(qID_B),
                       "Mid-track poller tick must refresh appQueueProvenance when queue changes under same track title")
        XCTAssertEqual(snap2.surrounding.map(\.name), ["Nude", "Reckoner", "Videotape"],
                       "Mid-track poller tick must refresh surrounding tracks when queue changes under same track title")

        // 2. Output-switch-before-repaint regression (B6-b):
        // A real Bridge snapshot repainted after switching output to Music.app (before the next poll)
        // must NEVER arm its progress bar or Up Next rows, and must NEVER activate Music.app fallback.
        let spyLog = dir.appendingPathComponent("switch-spy.log")
        let spyBin = dir.appendingPathComponent("switch-spy.sh")
        try "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"\(spyLog.path)\"\n".write(to: spyBin, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: spyBin.path)

        let bridgeStatus = #"{"ok":true,"op":"slice.status","status":{"playback":"playing","title":"Nude","artist":"Radiohead","persistent_id":"AAAA1111","position_s":25,"duration_s":200,"row":0,"next_rows":[1],"queue_token":"tok-bridge","contract":3,"authorization":"authorized","capabilities":["seek","jump"]}}"#
        let (bridgeRC, _) = makeRouting(.source) { _, _ in bridgeStatus }
        bridgeRC.recordSpanDACPlay([
            MusicRow(id: "t1", title: "Nude", artist: "Radiohead", album: "In Rainbows", kind: .song),
            MusicRow(id: "t2", title: "Reckoner", artist: "Radiohead", album: "In Rainbows", kind: .song),
        ], token: "tok-bridge")

        let bridgeStore = NowPlayingStore()
        let bridgePoller = PlaybackPoller(
            store: bridgeStore,
            backend: AppleScriptBackend(executable: spyBin.path),
            appQueue: AppQueueStore(),
            queueStore: QueueStore(path: dir.appendingPathComponent("bq.json").path),
            routing: bridgeRC
        )
        bridgePoller.tick()
        let bridgeSnap = bridgeStore.read()
        XCTAssertNotNil(bridgeSnap.bridge)
        XCTAssertEqual(bridgeSnap.surrounding.count, 2)
        XCTAssertEqual(bridgeSnap.routingStamp?.epoch, bridgeRC.stamp.epoch)

        let status = StatusStore()
        let actions = ActionRunner(status: status)
        let scene = NowPlayingScene(
            backend: AppleScriptBackend(executable: spyBin.path),
            appQueue: AppQueueStore(),
            status: status,
            actions: actions,
            routing: bridgeRC,
            restArtworkAPI: nil,
            kittyEnabled: false
        )
        let frame = shellLayout(width: 110, height: 34)
        _ = scene.tick(snapshot: bridgeSnap)
        let renderedBridge = scene.render(frame: frame, snapshot: bridgeSnap)
        let barRow = try XCTUnwrap(findRow(containing: "0:25 ", in: renderedBridge))
        let row2 = try XCTUnwrap(findRow(containing: "Reckoner", in: renderedBridge))
        let listX = 3 + nowPlayingLeftWidth(frameWidth: frame.width) + 2

        // Select row 2 while still on Bridge.
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .leftClick, col: listX + 2, row: row2), frame: frame), .redraw)

        // Switch live output to Music.app BEFORE the next poll lands.
        _ = try bridgeRC.switchMode(to: .musicApp,
                                    readiness: { .ready },
                                    pauseOutgoing: { _ in true },
                                    dropQueue: { _ in })
        XCTAssertFalse(bridgeRC.effectiveOutput.usesSource)

        // Tick and repaint the STALE Bridge snapshot under the now-Music.app live route.
        _ = scene.tick(snapshot: bridgeSnap)
        _ = scene.render(frame: frame, snapshot: bridgeSnap)

        // Clicking the stale Bridge progress bar, clicking the stale Bridge Up Next row,
        // and pressing Enter on the stale Bridge Up Next row must ALL be refused with .none!
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .leftClick, col: 12, row: barRow), frame: frame), .none,
                       "Stale Bridge progress bar must never seek Music.app after output switch")
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .leftClick, col: listX + 2, row: row2), frame: frame), .none,
                       "Stale Bridge Up Next row must never activate Music.app after output switch")
        XCTAssertEqual(scene.handle(.enter), .none,
                       "Enter on stale Bridge Up Next row must never activate Music.app fallback after output switch")

        let drain = DispatchSemaphore(value: 0)
        actions.run("DrainSwitch") { drain.signal() }
        XCTAssertEqual(drain.wait(timeout: .now() + 2.0), .success)
        let switchLog = (try? String(contentsOf: spyLog, encoding: .utf8)) ?? ""
        XCTAssertFalse(switchLog.contains("play ") || switchLog.contains("player position") || switchLog.contains("playlist "),
                       "Stale Bridge snapshot after output switch must execute ZERO Music.app playback/seek scripts (logged: \(switchLog))")
    }

    func testDelayedSpanDACJumpReplyNeverPopulatesMusicAppAndBridgeGraceResetsOnOutputSwitch() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("jump-grace-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Delayed SpanDAC jump reply landing AFTER leaving Now and switching to Music.app (B6).
        let jumpEntered = DispatchSemaphore(value: 0)
        let jumpRelease = DispatchSemaphore(value: 0)
        let bridgeStatus = #"{"ok":true,"op":"slice.status","status":{"playback":"playing","title":"Nude","artist":"Radiohead","persistent_id":"AAAA1111","position_s":25,"duration_s":200,"row":0,"next_rows":[1],"queue_token":"tok-bridge","contract":3,"authorization":"authorized","capabilities":["seek","queue.jump"]}}"#
        let jumpReply = #"{"ok":true,"op":"slice.queueJump","queue_token":"tok-bridge","status":{"playback":"playing","title":"Reckoner","artist":"Radiohead","position_s":0,"duration_s":200,"row":1,"next_rows":[],"queue_token":"tok-bridge","contract":3,"authorization":"authorized","capabilities":["seek","queue.jump"]}}"#

        let (rc, _) = makeRouting(.source) { _, line in
            if line.contains("slice.queueJump") {
                jumpEntered.signal()
                _ = jumpRelease.wait(timeout: .now() + 2.0)
                return jumpReply
            }
            return bridgeStatus
        }
        rc.recordSpanDACPlay([
            MusicRow(id: "t1", title: "Nude", artist: "Radiohead", album: "In Rainbows", kind: .song),
            MusicRow(id: "t2", title: "Reckoner", artist: "Radiohead", album: "In Rainbows", kind: .song),
        ], token: "tok-bridge")

        let bridgeStore = NowPlayingStore()
        let poller = PlaybackPoller(
            store: bridgeStore,
            backend: AppleScriptBackend(executable: "/usr/bin/true"),
            appQueue: AppQueueStore(),
            queueStore: QueueStore(path: dir.appendingPathComponent("q.json").path),
            routing: rc
        )
        poller.tick()
        let bridgeSnap = bridgeStore.read()
        XCTAssertEqual(bridgeSnap.surrounding.map(\.name), ["Nude", "Reckoner"])

        let status = StatusStore()
        let actions = ActionRunner(status: status)
        let scene = NowPlayingScene(
            backend: AppleScriptBackend(executable: "/usr/bin/true"),
            appQueue: AppQueueStore(),
            status: status,
            actions: actions,
            routing: rc,
            restArtworkAPI: nil,
            kittyEnabled: false
        )
        let frame = shellLayout(width: 110, height: 34)
        _ = scene.tick(snapshot: bridgeSnap)
        let renderedBridge = scene.render(frame: frame, snapshot: bridgeSnap)
        let row2 = try XCTUnwrap(findRow(containing: "Reckoner", in: renderedBridge))
        let listX = 3 + nowPlayingLeftWidth(frameWidth: frame.width) + 2

        // Select row 2, then click again to launch the async SpanDAC queue jump.
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .leftClick, col: listX + 2, row: row2), frame: frame), .redraw)
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .leftClick, col: listX + 2, row: row2), frame: frame), .redraw)
        XCTAssertEqual(jumpEntered.wait(timeout: .now() + 2.0), .success)

        // Leave Now BEFORE the reply lands, then let the reply finish and land in jumpInbox.
        scene.resignedActive()
        jumpRelease.signal()
        let drain = DispatchSemaphore(value: 0)
        actions.run("DrainJump") { drain.signal() }
        XCTAssertEqual(drain.wait(timeout: .now() + 2.0), .success)

        // Switch output to Music.app and present a fresh Music.app snapshot on return to Now.
        _ = try rc.switchMode(to: .musicApp,
                              readiness: { .ready },
                              pauseOutgoing: { _ in true },
                              dropQueue: { _ in })
        let musicNP = NowPlayingState(track: "Music Track 1", artist: "Local", album: "Local Album",
                                      duration: 180, position: 10, state: "playing")
        let musicRows = [
            TrackListEntry(index: 1, name: "Music Track 1", artist: "Local", isCurrent: true),
            TrackListEntry(index: 2, name: "Music Track 2", artist: "Local", isCurrent: false),
        ]
        let musicSnap = NowPlayingSnapshot(outcome: .active(musicNP), history: [], surrounding: musicRows,
                                           appQueueProvenance: .native,
                                           routingStampEpoch: rc.stamp.epoch,
                                           routingStampDataEpoch: rc.stamp.dataEpoch)
        _ = scene.tick(snapshot: musicSnap)
        let renderedMusic = scene.render(frame: frame, snapshot: musicSnap)
        XCTAssertTrue(renderedMusic.contains("Music Track 2"), "Fresh Music.app rows must remain intact")
        XCTAssertFalse(renderedMusic.contains("Reckoner"),
                       "Delayed SpanDAC jump reply must NEVER overwrite Music.app Up Next rows")

        // 2. Bridge failure grace must NOT relabel previous SpanDAC output's playback after switching outputs (I12).
        let modeStore = PlaybackModeStore(path: dir.appendingPathComponent("mode2.json").path)
        modeStore.set(.source)
        let dataStore = DataProviderStore(path: dir.appendingPathComponent("data2.json").path)
        _ = dataStore.accept()
        let netRC = RoutingCoordinator(
            store: modeStore,
            surface: .tui,
            dataStore: dataStore,
            makeSourceFor: { mode in
                if mode == .source {
                    return SourceAppClient(path: "/nonexistent", transport: { _, _ in bridgeStatus })
                }
                // Network SpanDAC fails its first poll.
                return SourceAppClient(path: "/nonexistent", transport: { _, _ in throw SourceAppError.notRunning })
            },
            makeDataClient: { SourceAppClient(path: "/nonexistent", transport: { _, _ in bridgeStatus }) },
            starter: NeverStartsMacSpanDAC()
        )
        netRC.recordSpanDACPlay([
            MusicRow(id: "t1", title: "Nude", artist: "Radiohead", album: "In Rainbows", kind: .song),
            MusicRow(id: "t2", title: "Reckoner", artist: "Radiohead", album: "In Rainbows", kind: .song),
        ], token: "tok-bridge")

        let graceStore = NowPlayingStore()
        let gracePoller = PlaybackPoller(
            store: graceStore,
            backend: AppleScriptBackend(executable: "/usr/bin/true"),
            appQueue: AppQueueStore(),
            queueStore: QueueStore(path: dir.appendingPathComponent("q2.json").path),
            routing: netRC
        )
        gracePoller.tick()
        let macSnap = graceStore.read()
        XCTAssertEqual(macSnap.surrounding.map(\.name), ["Nude", "Reckoner"])
        XCTAssertEqual(macSnap.spanDACQueueToken, "tok-bridge")

        // Switch to a different SpanDAC output whose very first poll fails.
        _ = try netRC.switchMode(to: .networkSource("net-dac"),
                                 readiness: { .ready },
                                 pauseOutgoing: { _ in true },
                                 dropQueue: { _ in })
        gracePoller.tick()
        let netFailSnap = graceStore.read()
        XCTAssertEqual(netFailSnap.outcome, .stopped,
                       "Failed first poll on newly selected SpanDAC output must not replay prior output's active track")
        XCTAssertTrue(netFailSnap.surrounding.isEmpty,
                      "Failed first poll on newly selected SpanDAC output must not carry prior output's Up Next rows")
        XCTAssertNil(netFailSnap.spanDACQueueToken)

        // 3. Atomic AppQueueStore.readWithProvenance() keeps queue, queueID, and generation consistent (I11).
        let aqStore = AppQueueStore()
        let emptyProv = aqStore.readWithProvenance()
        XCTAssertNil(emptyProv.queue)
        aqStore.set(AppQueue(playlistName: "P1", tracks: musicRows, currentIndex: 1))
        let p1 = aqStore.readWithProvenance()
        XCTAssertEqual(p1.queue?.currentIndex, 1)
        XCTAssertNotEqual(p1.queueID, emptyProv.queueID)
        XCTAssertGreaterThan(p1.generation, emptyProv.generation)
        _ = aqStore.step(1)
        let p2 = aqStore.readWithProvenance()
        XCTAssertEqual(p2.queue?.currentIndex, 2)
        XCTAssertEqual(p2.queueID, p1.queueID)
        XCTAssertGreaterThan(p2.generation, p1.generation)
    }

    // MARK: - LibraryScene Header Alignment, Drilled Rail Clicks (Wide & Narrow), Pending Jump (I3, I4, I6)

    func testLibraryHeaderAlignmentDrilledRailClicksAndPendingJumpConsistency() throws {
        let (rc, _) = makeRouting(.musicApp)
        let status = StatusStore()
        let artists = [
            LibraryArtist(id: "ar-1", name: "Boards of Canada"),
            LibraryArtist(id: "ar-2", name: "Four Tet"),
        ]
        let albums = [
            LibraryAlbum(id: "al-1", name: "Geogaddi", artist: "Boards of Canada", trackCount: 10),
            LibraryAlbum(id: "al-2", name: "Rounds", artist: "Four Tet", trackCount: 10),
        ]
        let albumGate = DispatchSemaphore(value: 0)
        var gateAlbums = false
        let sources = LibraryDataSources(
            onAlbums: { page in
                if gateAlbums { _ = albumGate.wait(timeout: .now() + 2.0) }
                return page(albums)
            },
            onSongs: { _ in true },
            onArtists: { page in page(artists) },
            onAlbumTracks: { title, _ in ["\(title) Track 1", "\(title) Track 2"] },
            onArtistAlbums: { id in id == "ar-2" ? [albums[1]] : [albums[0]] },
            onAlbumCover: { _ in nil }
        )
        let lib = LibraryScene(
            backend: AppleScriptBackend(executable: "/usr/bin/true"),
            routing: rc,
            sources: sources,
            appQueue: AppQueueStore(),
            status: status,
            actions: ActionRunner(status: status),
            warmUpSleep: { _ in },
            resultCache: temporaryResultCache().cache
        )

        // 1. Pending-jump consistency (I4): repeated active sub-view click & bounded wheel return .none
        // and DO NOT cancel pendingJump while Albums are loading!
        gateAlbums = true
        lib.requestJump(.album(title: "Rounds", artist: "Four Tet"))
        let wideFrame = shellLayout(width: 150, height: 34)
        _ = lib.tick(snapshot: idle)
        let loadingRendered = lib.render(frame: wideFrame, snapshot: idle)
        let headerCells = parseRenderedRowCells(loadingRendered)[wideFrame.bodyY] ?? [:]
        // Verify rendered "Albums" position matches hit-testing (railX = 3, "Artists"=3..9, "  ·  "=10..14, "Albums"=15..20).
        XCTAssertEqual(String((15...20).compactMap { headerCells[$0] }), "Albums")
        // Clicking already-active root "Albums" is a .none no-op -> must NOT cancel pendingJump!
        XCTAssertEqual(lib.handleMouse(MouseEvent(kind: .leftClick, col: 15, row: wideFrame.bodyY), frame: wideFrame), .none)
        albumGate.signal()
        let jumpDeadline = Date().addingTimeInterval(3.0)
        while Date() < jumpDeadline {
            _ = lib.tick(snapshot: idle)
            if lib.render(frame: wideFrame, snapshot: idle).contains("Rounds Track 2") { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
        // Pending jump preserved across the no-op header click and resolved straight into Rounds' tracks!
        let tracksRender = lib.render(frame: wideFrame, snapshot: idle)
        XCTAssertTrue(tracksRender.contains("Rounds Track 2"))

        // 2. Wide tracks click + clicking another album in rail pops back and selects by ID (I3).
        let zWide = playlistZones(width: wideFrame.width)
        let firstAlbumRow = wideFrame.bodyY + 2
        let track2Row = try XCTUnwrap(findRow(containing: "Rounds Track 2", in: tracksRender))
        let rightX = try XCTUnwrap(zWide.rightX)
        // Click Track 2 -> selects Track 2 (verified by inverse highlight!).
        XCTAssertEqual(lib.handleMouse(MouseEvent(kind: .leftClick, col: rightX + 2, row: track2Row), frame: wideFrame), .redraw)
        let track2Selected = lib.render(frame: wideFrame, snapshot: idle)
        XCTAssertTrue(track2Selected.contains("\(ANSICode.inverse)02  Rounds Track 2"))

        // Click row 0 ("Geogaddi") in visible rail while drilled into tracks -> pops back and selects "Geogaddi"!
        XCTAssertEqual(lib.handleMouse(MouseEvent(kind: .leftClick, col: zWide.railX + 2, row: firstAlbumRow), frame: wideFrame), .redraw)
        let backToGeogaddi = lib.render(frame: wideFrame, snapshot: idle)
        XCTAssertTrue(backToGeogaddi.contains("\(ANSICode.inverse)Geogaddi"))

        // 3. Narrow (<138 col) terminal: right tracks pane is hidden; drilling into tracks must NOT strand
        // mouse navigation on the visible album rail, and wheel must not move hidden tracks (I2, I3).
        let narrowFrame = shellLayout(width: 100, height: 34)
        _ = lib.render(frame: narrowFrame, snapshot: idle)
        let zNarrow = playlistZones(width: narrowFrame.width)
        XCTAssertNil(zNarrow.rightX)
        // Click row 0 ("Geogaddi", already selected) -> drills into tracks.
        XCTAssertEqual(lib.handleMouse(MouseEvent(kind: .leftClick, col: zNarrow.railX + 2, row: narrowFrame.bodyY + 2), frame: narrowFrame), .redraw)
        _ = lib.render(frame: narrowFrame, snapshot: idle)
        // Wheel over rail while tracks pane is absent does not mutate hidden track cursor.
        XCTAssertEqual(lib.handleMouse(MouseEvent(kind: .scrollDown, col: zNarrow.railX + 2, row: narrowFrame.bodyY + 2), frame: narrowFrame), .none)
        // Clicking row 1 ("Rounds") on the visible rail pops back and selects "Rounds"!
        XCTAssertEqual(lib.handleMouse(MouseEvent(kind: .leftClick, col: zNarrow.railX + 2, row: narrowFrame.bodyY + 3), frame: narrowFrame), .redraw)
        let narrowBack = lib.render(frame: narrowFrame, snapshot: idle)
        XCTAssertTrue(narrowBack.contains("\(ANSICode.inverse)Rounds"))

        // 4. Narrow clipped sub-view header never overflows frame.width (I6).
        let tinyFrame = shellLayout(width: 16, height: 24)
        let tinyRender = lib.render(frame: tinyFrame, snapshot: idle)
        let tinyHeaderCols = parseRenderedRowCells(tinyRender)[tinyFrame.bodyY] ?? [:]
        XCTAssertLessThanOrEqual(tinyHeaderCols.keys.max() ?? 0, 16)

        // 5. Wide CJK/emoji breadcrumb clipping never overflows terminal display columns (I10).
        let clippedWide = clipToDisplayColumns("坂本龍一 🎹", maxColumns: 6)
        let clippedDisplayWidth = clippedWide.reduce(0) { $0 + terminalCellWidth(of: $1) }
        XCTAssertLessThanOrEqual(clippedDisplayWidth, 6)
        XCTAssertTrue(clippedWide.hasSuffix("\u{2026}"))

        // 6. Uploaded album rail click from Artists restores the clicked Uploaded album in wide & narrow frames (I3).
        let (bridgeRC, _) = makeRouting(.source) { _, line in
            if line.contains("slice.libraryArtists") {
                return #"{"ok":true,"op":"slice.libraryArtists","items":[{"id":"ar1","title":"Known Artist","artist":"","kind":"artist"}],"generation":1,"total":1,"next_cursor":null}"#
            }
            if line.contains("slice.libraryAlbums") {
                return #"{"ok":true,"op":"slice.libraryAlbums","items":[{"id":"up1","title":"Bootleg One","artist":"Mystery","track_count":0,"kind":"album"},{"id":"up2","title":"Bootleg Two","artist":"Mystery","track_count":0,"kind":"album"}],"generation":1,"total":2,"stale":false,"refreshing":false,"next_cursor":null}"#
            }
            if line.contains("slice.libraryAlbumTracks") {
                return #"{"ok":true,"op":"slice.libraryAlbumTracks","generation":1,"items":[{"id":"t1","title":"Track One","artist":"Mystery","album":"Bootleg One","kind":"song"}]}"#
            }
            return #"{"ok":true,"op":"slice.status","status":{"playback":"idle","contract":3,"authorization":"authorized","capabilities":[]}}"#
        }
        let uploadedLib = LibraryScene(
            backend: AppleScriptBackend(executable: "/usr/bin/true"),
            routing: bridgeRC,
            sources: LibraryDataSources(onAlbums: { _ in true }, onSongs: { _ in true },
                                        onArtists: { _ in true }, onAlbumTracks: { _, _ in [] },
                                        onArtistAlbums: { _ in [] }, onAlbumCover: { _ in nil }),
            appQueue: AppQueueStore(),
            status: status,
            actions: ActionRunner(status: status),
            makeProvider: { BridgeMusicProvider(control: bridgeRC.dataClient().control, skipsNotInLibrary: true) },
            warmUpSleep: { _ in },
            resultCache: temporaryResultCache().cache
        )
        // Switch Artists tier from All -> 12"/EP (`a`), which loads albums and exposes Uploaded (2).
        _ = uploadedLib.tick(snapshot: idle)
        _ = uploadedLib.handle(.char("a"))
        let upDeadline = Date().addingTimeInterval(3.0)
        while Date() < upDeadline {
            _ = uploadedLib.tick(snapshot: idle)
            if uploadedLib.render(frame: wideFrame, snapshot: idle).contains("Uploaded (2)") { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
        XCTAssertTrue(uploadedLib.render(frame: wideFrame, snapshot: idle).contains("Uploaded (2)"))
        // Cursor starts on Uploaded (2) (Known Artist has no 12"/EP albums); expand and drill into Bootleg One.
        _ = uploadedLib.handle(.enter) // expand Uploaded
        _ = uploadedLib.handle(.down)  // cursor -> Bootleg One
        _ = uploadedLib.handle(.enter) // drill into Bootleg One tracks (inUploadedDrill = true)
        for testFrame in [wideFrame, narrowFrame] {
            _ = uploadedLib.tick(snapshot: idle)
            let drilled = uploadedLib.render(frame: testFrame, snapshot: idle)
            let bootlegTwoRow = try XCTUnwrap(findRow(containing: "Bootleg Two", in: drilled))
            let zCur = playlistZones(width: testFrame.width)
            // Click Bootleg Two in visible rail -> pops back to Artists list with Bootleg Two highlighted!
            XCTAssertEqual(uploadedLib.handleMouse(MouseEvent(kind: .leftClick, col: zCur.railX + 2, row: bootlegTwoRow), frame: testFrame), .redraw)
            let returned = uploadedLib.render(frame: testFrame, snapshot: idle)
            XCTAssertTrue(returned.contains("\(ANSICode.inverse)  Bootleg Two"), "Expected Bootleg Two selected at width \(testFrame.width)")
            // Re-drill into Bootleg One for next width check.
            _ = uploadedLib.handle(.up)
            _ = uploadedLib.handle(.enter)
        }
    }

    // MARK: - PlaylistsScene Filtered Rail (Music.app & Bridge) & Track Highlight (I2, I7)

    func testPlaylistsFilteredRailTrackHighlightAndBridgeFilteredClick() throws {
        let (rc, _) = makeRouting(.musicApp)
        let status = StatusStore()
        let dir = NSTemporaryDirectory() + "pl-mouse-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let names = ["Ambient", "Jazz Late Night", "Jazz Classics"]
        let sources = PlaylistDataSources(
            onMeta: { indices in
                var out: [Int: (Int, Int, Bool, String)] = [:]
                for i in indices { out[i] = (2, 400, false, "") }
                return out
            },
            onPreview: { idx in ["\(names[idx]) Track 1", "\(names[idx]) Track 2"] },
            onTracks: { idx in
                PlaylistPreview(name: names[idx], trackCount: 2,
                                tracks: ["\(names[idx]) Track 1", "\(names[idx]) Track 2"])
            },
            onArtworkMap: nil
        )
        let scene = PlaylistsScene(
            backend: AppleScriptBackend(executable: "/usr/bin/true"),
            routing: rc,
            playlists: names,
            sources: sources,
            appQueue: AppQueueStore(),
            status: status,
            actions: ActionRunner(status: status),
            metaCache: PlaylistMetaCache(path: dir + "/meta.json"),
            artwork: ArtworkStore(cacheDir: dir + "/art"),
            screenWidth: { 150 }
        )
        let frame = shellLayout(width: 150, height: 34)
        _ = scene.tick(snapshot: idle)

        // Filter to "Jazz" -> visible playlists are ["Jazz Late Night" (1), "Jazz Classics" (2)].
        _ = scene.handle(.char("/"))
        for ch in "Jazz" { _ = scene.handle(.char(ch)) }
        _ = scene.handle(.enter)

        _ = scene.render(frame: frame, snapshot: idle)
        let z = playlistZones(width: frame.width)
        let listY = frame.bodyY + 2

        // Wheel outside rail (over hero/tabs) is ignored (I2).
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .scrollDown, col: z.heroX + 2, row: listY), frame: frame), .none)

        // Click 2nd visible row (listY + 1 -> "Jazz Classics", real index 2): selects it.
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .leftClick, col: z.railX + 2, row: listY + 1), frame: frame), .redraw)
        let afterSelect = scene.render(frame: frame, snapshot: idle)
        XCTAssertTrue(afterSelect.contains("\(ANSICode.inverse)Jazz Classics"))

        // Second click drills into tracks pane for "Jazz Classics".
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .leftClick, col: z.railX + 2, row: listY + 1), frame: frame), .redraw)
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            _ = scene.tick(snapshot: idle)
            if scene.render(frame: frame, snapshot: idle).contains("Jazz Classics Track 2") { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
        let tracksRendered = scene.render(frame: frame, snapshot: idle)
        let track2Row = try XCTUnwrap(findRow(containing: "Jazz Classics Track 2", in: tracksRendered))
        let rightX = try XCTUnwrap(z.rightX)
        // Click Track 2 and assert Track 2 is highlighted (inverse)!
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .leftClick, col: rightX + 2, row: track2Row), frame: frame), .redraw)
        let track2Selected = scene.render(frame: frame, snapshot: idle)
        XCTAssertTrue(track2Selected.contains("\(ANSICode.inverse)02  Jazz Classics Track 2"))

        // Clicking a rail row while in tracks exits back to rail on that playlist.
        XCTAssertEqual(scene.handleMouse(MouseEvent(kind: .leftClick, col: z.railX + 2, row: listY), frame: frame), .redraw)
        let backToRail = scene.render(frame: frame, snapshot: idle)
        XCTAssertTrue(backToRail.contains("\(ANSICode.inverse)Jazz Late Night"))

        // Bridge-mode filtered rail click maps through bridgeVisibleIndices() accurately (I7).
        let (bridgeRC, _) = makeRouting(.source) { _, line in
            if line.contains("slice.libraryPlaylists") {
                return #"{"ok":true,"op":"slice.libraryPlaylists","items":[{"id":"p1","title":"Ambient","artist":"","kind":"playlist"},{"id":"p2","title":"Jazz Late","artist":"","kind":"playlist"},{"id":"p3","title":"Jazz Deep","artist":"","kind":"playlist"}],"generation":1,"total":3,"next_cursor":null}"#
            }
            return #"{"ok":true,"op":"slice.status","status":{"playback":"idle","contract":3,"authorization":"authorized","capabilities":[]}}"#
        }
        let bridgeScene = PlaylistsScene(
            backend: AppleScriptBackend(executable: "/usr/bin/true"),
            routing: bridgeRC,
            playlists: [],
            sources: .empty,
            appQueue: AppQueueStore(),
            status: status,
            actions: ActionRunner(status: status),
            metaCache: PlaylistMetaCache(path: dir + "/bridge-meta.json"),
            artwork: ArtworkStore(cacheDir: dir + "/bridge-art"),
            makeProvider: { BridgeMusicProvider(control: bridgeRC.dataClient().control, skipsNotInLibrary: true) },
            warmUpSleep: { _ in },
            screenWidth: { 150 }
        )
        let bDeadline = Date().addingTimeInterval(3.0)
        while Date() < bDeadline {
            _ = bridgeScene.tick(snapshot: idle)
            if bridgeScene.render(frame: frame, snapshot: idle).contains("Jazz Deep") { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
        _ = bridgeScene.handle(.char("/"))
        for ch in "Jazz" { _ = bridgeScene.handle(.char(ch)) }
        _ = bridgeScene.handle(.enter)
        _ = bridgeScene.render(frame: frame, snapshot: idle)
        XCTAssertEqual(bridgeScene.handleMouse(MouseEvent(kind: .leftClick, col: z.railX + 2, row: listY + 1), frame: frame), .redraw)
        let bridgeSelected = bridgeScene.render(frame: frame, snapshot: idle)
        XCTAssertTrue(bridgeSelected.contains("\(ANSICode.inverse)Jazz Deep"))
    }

    // MARK: - ANSI Screen Parsers

    /// Extract the 1-based terminal row where `needle` was painted via `ESC[row;colH`.
    private func findRow(containing needle: String, in ansi: String) -> Int? {
        var currentRow: Int?
        var i = ansi.startIndex
        var lineBuf = ""
        while i < ansi.endIndex {
            if ansi[i] == "\u{1B}" {
                let next = ansi.index(after: i)
                if next < ansi.endIndex, ansi[next] == "[" {
                    var j = ansi.index(after: next)
                    while j < ansi.endIndex, !(ansi[j] >= "@" && ansi[j] <= "~") {
                        j = ansi.index(after: j)
                    }
                    if j < ansi.endIndex {
                        let seq = String(ansi[ansi.index(after: next)...j])
                        if seq.hasSuffix("H") {
                            if let r = currentRow, lineBuf.contains(needle) { return r }
                            lineBuf = ""
                            let coords = seq.dropLast().split(separator: ";")
                            if let first = coords.first, let r = Int(first) {
                                currentRow = r
                            }
                        }
                        i = ansi.index(after: j)
                        continue
                    }
                }
            }
            lineBuf.append(ansi[i])
            i = ansi.index(after: i)
        }
        if let r = currentRow, lineBuf.contains(needle) { return r }
        return nil
    }

    /// Replay `ESC[row;colH` positioning and printable characters into `[row: [col: Character]]`
    /// so geometry tests verify ACTUAL painted ANSI coordinates without reusing production helpers.
    private func parseRenderedRowCells(_ ansi: String) -> [Int: [Int: Character]] {
        var grid: [Int: [Int: Character]] = [:]
        var row = 1
        var col = 1
        var i = ansi.startIndex
        while i < ansi.endIndex {
            if ansi[i] == "\u{1B}" {
                let next = ansi.index(after: i)
                if next < ansi.endIndex, ansi[next] == "[" {
                    var j = ansi.index(after: next)
                    while j < ansi.endIndex, !(ansi[j] >= "@" && ansi[j] <= "~") {
                        j = ansi.index(after: j)
                    }
                    if j < ansi.endIndex {
                        let seq = String(ansi[ansi.index(after: next)...j])
                        if seq.hasSuffix("H") {
                            let coords = seq.dropLast().split(separator: ";")
                            if coords.count == 2, let r = Int(coords[0]), let c = Int(coords[1]) {
                                row = r; col = c
                            } else if coords.isEmpty {
                                row = 1; col = 1
                            }
                        } else if seq == "2K" {
                            grid[row] = [:]
                        }
                        i = ansi.index(after: j)
                        continue
                    }
                }
            }
            let ch = ansi[i]
            grid[row, default: [:]][col] = ch
            col += 1
            i = ansi.index(after: i)
        }
        return grid
    }
}
