// Sources/TUI/Terminal.swift
import Foundation
import CTerminalSignal
#if canImport(Darwin)
import Darwin
#endif

struct ANSICode {
    static let clearScreen = "\u{1B}[2J"
    static let cursorHome = "\u{1B}[H"
    static let hideCursor = "\u{1B}[?25l"
    static let showCursor = "\u{1B}[?25h"
    static let altScreenOn = "\u{1B}[?1049h"
    static let altScreenOff = "\u{1B}[?1049l"
    /// Enable X10 button/wheel reporting (1000) with SGR 1006 extended coordinates (1006).
    /// Deliberately omits 1002/1003 motion tracking so pointer hover never generates traffic.
    static let mouseTrackingOn = "\u{1B}[?1000h\u{1B}[?1006h"
    static let mouseTrackingOff = "\u{1B}[?1006l\u{1B}[?1000l"
    static let clearLine = "\u{1B}[2K"
    static let bold = "\u{1B}[1m"
    static let dim = "\u{1B}[2m"
    static let reset = "\u{1B}[0m"
    static let inverse = "\u{1B}[7m"
    static var red: String { ActiveThemePalette.shared.current.error }
    static var green: String { ActiveThemePalette.shared.current.green }
    static var cyan: String { ActiveThemePalette.shared.current.accent }
    static let yellow = "\u{1B}[33m"
    static var brightWhite: String { ActiveThemePalette.shared.current.primary }
    static var lime: String { ActiveThemePalette.shared.current.playing }
    static var amber: String { ActiveThemePalette.shared.current.warning }
    static let white = "\u{1B}[37m"

    static func moveTo(row: Int, col: Int) -> String {
        "\u{1B}[\(row);\(col)H"
    }
}

enum KeyPress: Equatable {
    case up, down, left, right
    case pageUp, pageDown, home, end
    case shiftTab
    case f7, f9
    case enter, space, escape, delete
    /// A typed Ctrl-C. Raw mode clears `ISIG`, so the terminal delivers it as
    /// byte `0x03` rather than a signal; named here so the shell can route it
    /// to quit ahead of every scene, including the ones capturing raw text.
    /// An externally delivered SIGINT is a different path (the handler in
    /// `enterRawMode`) and is unchanged by this.
    case ctrlC
    case char(Character)
    case mouse(MouseEvent)

    /// How long to wait for a follow-up byte after a bare ESC (0x1B) before
    /// concluding it WAS a standalone Escape keypress rather than the start of
    /// a CSI/SS3 escape sequence. Terminals emit an escape sequence as a
    /// single burst — intra-sequence byte gaps are ~0 even over SSH — so 25ms
    /// is far above any real sequence gap and far below human perception, so
    /// it never misreads a genuine sequence as a bare Esc.
    private static let escDisambiguationMs: Int32 = 25

    /// Byte source seam. Production reads stdin directly (raw mode, see
    /// `.stdin` below); tests substitute a scripted queue so ESC-disambiguation
    /// timeouts can be simulated without a real clock.
    struct ByteInput {
        var next: () -> UInt8?             // blocking read (waits indefinitely)
        var nextWithin: (Int32) -> UInt8?  // poll(ms) then read; nil on timeout

        static let stdin = ByteInput(
            next: {
                var byte: UInt8 = 0
                guard Darwin.read(STDIN_FILENO, &byte, 1) == 1 else { return nil }
                return byte
            },
            nextWithin: { ms in
                var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pfd, 1, ms)
                guard ready > 0, pfd.revents & Int16(POLLIN) != 0 else { return nil }
                var byte: UInt8 = 0
                guard Darwin.read(STDIN_FILENO, &byte, 1) == 1 else { return nil }
                return byte
            }
        )
    }

    /// Production default; tests overwrite this with a scripted `ByteInput`.
    static var input: ByteInput = .stdin

    /// One-byte requeue: when ESC-disambiguation reads a byte that turns out
    /// to belong to the NEXT keypress (not this escape sequence), it is
    /// stashed here and handed back on the following read. Keys are only
    /// ever read from the single UI loop thread (Shell.swift's read loop,
    /// VolumeMixer.swift, MultiSelectList.swift all read serially, one key
    /// at a time, from one thread) — so this needs no lock.
    private static var pushback: UInt8?

    /// Cross-read recovery state for malformed, oversized, or timed-out SGR 1006
    /// mouse sequences. Keeps per-read work strictly bounded (<=32 bytes) so a
    /// slow malformed stream cannot stall the UI loop, while draining oversized
    /// or delayed CSI suffixes across subsequent reads without leaking digits or
    /// terminators into keyboard or text-capture handlers.
    private enum SGRRecoveryState {
        case none
        /// Actively draining parameter/intermediate bytes (`0x20...0x3F`) from
        /// an oversized or malformed `ESC [ < ...` sequence until its CSI final
        /// byte (`0x40...0x7E`) or an interrupting control/UTF-8 byte.
        case drainingMalformed
        /// Previous `ESC [ < ...` read timed out before receiving a final byte.
        /// If the next byte is a CSI parameter (`0x20...0x3F`) or `M`/`m`, it
        /// belongs to the delayed suffix and is discarded; otherwise (e.g. a
        /// normal key like `q` or `Ctrl-C`), recovery ends and the key delivers.
        case afterTimeout
    }
    private static var sgrRecovery: SGRRecoveryState = .none
    /// Monotonic deadline (nanoseconds) after which `sgrRecovery` expires so
    /// a lone truncated/malformed prefix followed by idle inactivity can never
    /// swallow unrelated keys indefinitely.
    private static var sgrRecoveryDeadlineNs: UInt64 = 0
    static let sgrRecoveryLifetimeNs: UInt64 = 250_000_000 // 250 ms
    /// Injectable monotonic clock (nanoseconds) for deterministic expiry tests.
    static var monotonicNowNs: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }

    private static func armSGRRecovery(_ state: SGRRecoveryState) {
        sgrRecovery = state
        sgrRecoveryDeadlineNs = monotonicNowNs() &+ sgrRecoveryLifetimeNs
    }

    private static func expireSGRRecoveryIfStale() {
        guard sgrRecovery != .none else { return }
        if monotonicNowNs() >= sgrRecoveryDeadlineNs {
            sgrRecovery = .none
            sgrRecoveryDeadlineNs = 0
        }
    }

    /// Next byte, blocking indefinitely. Drains `pushback` first if set.
    private static func nextByte() -> UInt8? {
        if let b = pushback { pushback = nil; return b }
        return input.next()
    }

    /// Next byte within `ms`, nil on timeout. Drains `pushback` first if set
    /// (a pending pushback is always "immediately available").
    private static func nextByte(within ms: Int32) -> UInt8? {
        if let b = pushback { pushback = nil; return b }
        return input.nextWithin(ms)
    }

    /// Test hook: reset the byte-source seam and any pending parser state.
    /// Not `private` so `@testable import` tests can call it from
    /// setUp/tearDown; production code never calls this.
    static func resetInputForTesting() {
        input = .stdin
        pushback = nil
        sgrRecovery = .none
        sgrRecoveryDeadlineNs = 0
        monotonicNowNs = { DispatchTime.now().uptimeNanoseconds }
    }

    /// Parse a single keypress given its already-read first byte.
    private static func parseKey(firstByte byte: UInt8) -> KeyPress? {
        if byte == 0x1B {
            // ESC received — wait briefly for a follow-up byte to disambiguate
            // a bare Esc keypress from the start of a CSI/SS3 sequence. Every
            // read from here on uses the same short timeout: real terminals
            // never split one escape sequence across a 25ms gap, so a timeout
            // anywhere in this path means the sequence is over (or was never
            // more than a bare Esc).
            guard let seq1 = nextByte(within: escDisambiguationMs) else { return .escape }
            if seq1 == 0x5B {
                guard let seq2 = nextByte(within: escDisambiguationMs) else { return .escape }
                switch seq2 {
                case 0x41: return .up
                case 0x42: return .down
                case 0x43: return .right
                case 0x44: return .left
                case 0x48: return .home      // ESC [ H
                case 0x46: return .end       // ESC [ F
                case 0x5A: return .shiftTab  // ESC [ Z
                case 0x3C: return parseSGRMouse() // ESC [ < ... M/m (SGR 1006 mouse)
                case 0x31...0x39:
                    var sequence = String(UnicodeScalar(seq2))
                    var bytesRead = 0
                    while bytesRead < 8, let next = nextByte(within: escDisambiguationMs) {
                        bytesRead += 1
                        sequence.append(Character(UnicodeScalar(next)))
                        if next == 0x7E || (next >= 0x40 && next <= 0x7E) {
                            break
                        }
                    }
                    switch sequence {
                    case "3~": return .delete
                    case "5~": return .pageUp
                    case "6~": return .pageDown
                    case "1~", "7~": return .home
                    case "4~", "8~": return .end
                    case "18~": return .f7
                    case "20~": return .f9
                    default: return nil
                    }
                default: return nil
                }
            }
            if seq1 == 0x4F {
                // Application-mode Home/End (ESC O H / ESC O F).
                guard let seq2 = nextByte(within: escDisambiguationMs) else { return .escape }
                switch seq2 {
                case 0x48: return .home
                case 0x46: return .end
                default: return nil
                }
            }
            // seq1 is neither '[' nor 'O' — it belongs to the NEXT keypress,
            // not this escape sequence. Requeue it and report a bare Escape
            // for THIS call; the requeued byte is returned on the next read.
            pushback = seq1
            return .escape
        }

        switch byte {
        case 0x03: return .ctrlC
        case 0x0A, 0x0D: return .enter
        case 0x20: return .space
        case 0x80...0xFF:
            return decodeUTF8(leadByte: byte)
        default:
            return .char(Character(Unicode.Scalar(byte)))
        }
    }

    /// Parse an SGR 1006 mouse sequence after `ESC [ <` has been consumed.
    ///
    /// Strictly bounded to 32 bytes per call (preserving UI loop responsiveness).
    /// - Valid sequences (`<digits>;<digits>;<digits>M/m`) parse through
    ///   `parseSGRMousePayload`.
    /// - Control bytes (`< 0x20`, e.g. `Ctrl-C` `0x03`, fresh `ESC` `0x1B`) and
    ///   non-ASCII bytes (`>= 0x7F`) are always pushed back intact.
    /// - An immediate non-`M`/`m` printable byte interrupting an incomplete
    ///   (<2 semicolons) valid-so-far sequence (e.g. `ESC[<0;q`) is pushed back
    ///   so interrupting keys are not swallowed; a final byte after a complete
    ///   3-field payload (e.g. `ESC[<0;1;2X`) or malformed payload (`ESC[<-1;2;3M`)
    ///   is consumed as the CSI terminator.
    /// - Oversized (>32 bytes) or timed-out sequences transition `sgrRecovery` so
    ///   subsequent reads drain the remainder in bounded 32-byte slices with zero
    ///   keyboard residue.
    private static func parseSGRMouse() -> KeyPress? {
        var payload = ""
        payload.reserveCapacity(16)
        var semicolons = 0
        var malformed = false
        var bytesRead = 0
        let perReadBudget = 32

        while bytesRead < perReadBudget {
            guard let next = nextByte(within: escDisambiguationMs) else {
                armSGRRecovery(malformed ? .drainingMalformed : .afterTimeout)
                return nil
            }
            bytesRead += 1
            if next < 0x20 || next >= 0x7F {
                pushback = next
                return nil
            }
            if next >= 0x40 && next <= 0x7E {
                if !malformed {
                    if next == 0x4D || next == 0x6D {
                        payload.append(Character(UnicodeScalar(next)))
                        guard let event = parseSGRMousePayload(payload) else { return nil }
                        return .mouse(event)
                    }
                    // Incomplete prefix interrupted immediately by a printable key
                    // (e.g. `ESC[<0;q`): preserve the interrupting key.
                    if semicolons < 2 {
                        pushback = next
                    }
                    return nil
                }
                // Malformed CSI ended at its final byte.
                return nil
            }
            // Parameter / intermediate byte (0x20...0x3F).
            if !malformed, ((next >= 0x30 && next <= 0x39) || next == 0x3B) {
                if next == 0x3B { semicolons += 1 }
                payload.append(Character(UnicodeScalar(next)))
            } else {
                malformed = true
            }
        }
        // Hit the 32-byte per-read budget without seeing a terminator: continue
        // draining on subsequent reads in bounded slices.
        armSGRRecovery(.drainingMalformed)
        return nil
    }

    /// Continue bounded cross-read recovery for a malformed/oversized/timed-out
    /// SGR mouse sequence given the newly read `firstByte`.
    private static func continueSGRRecovery(firstByte: UInt8) -> KeyPress? {
        expireSGRRecoveryIfStale()
        let state = sgrRecovery
        // Control bytes (Ctrl-C, fresh ESC, Enter) or DEL/UTF-8 always exit recovery.
        if firstByte < 0x20 || firstByte >= 0x7F {
            sgrRecovery = .none
            return parseKey(firstByte: firstByte)
        }
        switch state {
        case .none:
            return parseKey(firstByte: firstByte)
        case .afterTimeout:
            if firstByte == 0x4D || firstByte == 0x6D { // delayed bare 'M' / 'm'
                sgrRecovery = .none
                return nil
            }
            guard firstByte >= 0x20 && firstByte <= 0x3F else {
                // Normal printable key typed after timeout (e.g. 'q'): deliver intact.
                sgrRecovery = .none
                return parseKey(firstByte: firstByte)
            }
            // Delayed CSI parameter suffix (e.g. `12;5M` after `ESC[<0;` timeout):
            // upgrade to malformed drain and consume up to 31 more bytes this read.
            armSGRRecovery(.drainingMalformed)
            return drainMalformedSGR(remainingBudget: 31)
        case .drainingMalformed:
            if firstByte >= 0x40 && firstByte <= 0x7E {
                sgrRecovery = .none
                return nil
            }
            armSGRRecovery(.drainingMalformed)
            return drainMalformedSGR(remainingBudget: 31)
        }
    }

    private static func drainMalformedSGR(remainingBudget: Int) -> KeyPress? {
        var remaining = remainingBudget
        var consumedAny = false
        while remaining > 0, let next = nextByte(within: escDisambiguationMs) {
            remaining -= 1
            if next < 0x20 || next >= 0x7F {
                sgrRecovery = .none
                pushback = next
                return nil
            }
            if next >= 0x40 && next <= 0x7E {
                sgrRecovery = .none
                return nil
            }
            consumedAny = true
        }
        // Refresh the idle deadline from the LAST byte consumed (including when
        // a batch exhausts its 31-byte budget) so a continuous slow malformed
        // stream never expires mid-sequence.
        if consumedAny {
            armSGRRecovery(.drainingMalformed)
        }
        return nil
    }

    /// Decode one multibyte UTF-8 character whose lead byte is already read.
    /// Continuation bytes use the same short timeout as escape sequences, so
    /// a character split across reads still joins. Malformed input (a lone
    /// continuation byte, an invalid lead, a truncated or overlong sequence)
    /// becomes ONE U+FFFD, never a dropped key; a byte that interrupts a
    /// sequence and is not a continuation is requeued so it is still
    /// delivered as its own key (a following ASCII key is never swallowed).
    private static func decodeUTF8(leadByte lead: UInt8) -> KeyPress? {
        let replacement = KeyPress.char("\u{FFFD}")
        let length: Int
        switch lead {
        case 0xC2...0xDF: length = 2
        case 0xE0...0xEF: length = 3
        case 0xF0...0xF4: length = 4
        default: return replacement
        }
        var bytes = [lead]
        while bytes.count < length {
            guard let next = nextByte(within: escDisambiguationMs) else { return replacement }
            guard next & 0xC0 == 0x80 else {
                pushback = next
                return replacement
            }
            bytes.append(next)
        }
        guard let text = String(bytes: bytes, encoding: .utf8), let first = text.first else {
            return replacement
        }
        return .char(first)
    }

    /// Blocking read — waits indefinitely for a keypress.
    static func read() -> KeyPress? {
        guard let byte = nextByte() else {
            expireSGRRecoveryIfStale()
            return nil
        }
        expireSGRRecoveryIfStale()
        if sgrRecovery != .none { return continueSGRRecovery(firstByte: byte) }
        return parseKey(firstByte: byte)
    }

    /// One non-blocking step of a type-ahead drain (review round 3, B1).
    /// `read(timeout: 0)` answers nil both when no byte was waiting and when
    /// it consumed a sequence that is no key (an unrecognised escape, a mouse
    /// release), so a drain built on it could take three ignored sequences for
    /// an empty buffer and arm the add prompt with an 'a' still queued behind
    /// them. This reports the two apart: `.empty` only when no byte was there.
    static func drainStep() -> DrainStep {
        guard let byte = nextByte(within: 0) else {
            expireSGRRecoveryIfStale()
            return .empty
        }
        expireSGRRecoveryIfStale()
        if sgrRecovery != .none { return .consumed(continueSGRRecovery(firstByte: byte)) }
        return .consumed(parseKey(firstByte: byte))
    }

    /// Read with timeout in seconds. Returns nil if no key pressed within timeout.
    static func read(timeout: Double) -> KeyPress? {
        let ms = Int32(timeout * 1000)
        guard let byte = nextByte(within: ms) else {
            expireSGRRecoveryIfStale()
            return nil
        }
        expireSGRRecoveryIfStale()
        if sgrRecovery != .none { return continueSGRRecovery(firstByte: byte) }
        return parseKey(firstByte: byte)
    }
}

/// Global flag backed by C `volatile sig_atomic_t` set by the async-signal-safe
/// SIGWINCH handler — check and reset in render loops.
var terminalResized: Bool {
    get { music_terminal_is_resized() != 0 }
    set { music_terminal_set_resized(newValue ? 1 : 0) }
}

// MARK: - Async-signal-safe terminal restoration (backed by CTerminalSignal)
//
// The fatal-signal handler (SIGINT/SIGTERM/SIGHUP), SIGWINCH handler, saved
// `termios`, and `volatile sig_atomic_t` armed flags live in plain C
// (`CTerminalSignal/TerminalSignalC.c`) so the signal path never invokes Swift
// runtime exclusivity hooks (`_swift_beginAccess` / `_swift_endAccess`) or
// allocates. These accessors expose the exact static C buffers and flags for
// inspection and testing.

/// Show the cursor, leave the alternate screen: the static C bytes a dying
/// process writes to hand the screen back.
let terminalRestoreBytes: (base: UnsafeRawPointer, count: Int) = {
    var count = 0
    let base = music_terminal_restore_bytes(&count)!
    return (base, count)
}()

/// 1 while raw-mode terminal restoration is armed for fatal signals.
var terminalRestoreArmed: sig_atomic_t {
    sig_atomic_t(music_terminal_restore_is_armed())
}

/// Disable SGR 1006 mouse tracking: the static C bytes written ahead of
/// `terminalRestoreBytes` on fatal signals when raw mode enabled mouse reporting.
let terminalMouseOffBytes: (base: UnsafeRawPointer, count: Int) = {
    var count = 0
    let base = music_terminal_mouse_off_bytes(&count)!
    return (base, count)
}()

/// 1 while mouse tracking is enabled in raw mode and must be turned off by
/// a fatal signal handler.
var terminalMouseArmed: sig_atomic_t {
    sig_atomic_t(music_terminal_mouse_is_armed())
}

class TerminalState {
    private var isRaw = false

    static let shared = TerminalState()

    @discardableResult
    func enterRawMode(mouse: Bool = false) -> Bool {
        guard !isRaw else { return true }
        guard music_terminal_enter_raw_mode(mouse ? 1 : 0) != 0 else { return false }
        isRaw = true
        return true
    }

    func exitRawMode() {
        guard isRaw else { return }
        isRaw = false
        music_terminal_exit_raw_mode()
    }
}

func isTTY() -> Bool {
    isatty(STDIN_FILENO) != 0 && isatty(STDOUT_FILENO) != 0
}

/// Returns true if the user typed ONLY "music <command>" with no additional args or flags.
/// Checks CommandLine.arguments directly so default values can't fool it.
func isBareInvocation(command: String) -> Bool {
    let args = CommandLine.arguments.dropFirst() // drop binary path
    return args.count == 1 && args.first?.lowercased() == command.lowercased()
}
