// Which selection MusicTUI's DATA comes from, independent of where sound goes
// (score: data route and output, C-AXES). `PlaybackMode`/`PlaybackModeStore`
// keep their names and file unchanged for the OUTPUT axis; this file is the
// DATA axis's own store, in its own file, so an older build that only knows
// how to rewrite `mode.json` cannot drop it.
//
// This step seeds the store and `effectiveSelection` with no caller yet:
// nothing behaves differently until routing (a later step) reads them.
import Foundation

/// Where MusicTUI's music DATA comes from. Independent of where sound goes.
enum DataProviderSelection: Equatable {
    case open
    case spandacMac
}

/// The one-time "Switch MusicTUI to SpanDAC?" screen's own state.
enum SwitchCeremonyState: Equatable {
    case neverShown
    case declined
    case accepted
}

/// The sound axis. `PlaybackMode` keeps its name and file so no call site
/// moves; `.musicApp` is the output a person reads as "MusicTUI" (the
/// internal name is kept; see the naming rule in the score).
typealias OutputSelection = PlaybackMode

/// What the two stored files mean together, after the fail-closed repair rule
/// (C-REPAIR): a stored SpanDAC output with no accepted data state is blocked
/// rather than silently migrated or silently served from the wrong place.
enum EffectiveSelection: Equatable {
    case consistent(data: DataProviderSelection, output: OutputSelection)
    /// A SpanDAC output is stored but data is not accepted: fail closed.
    case outputBlocked(stored: OutputSelection)
}

/// Persists the DATA axis at `data.json`, beside `mode.json`.
///
/// **No migration (Anthony's ruling of 2026-09-28 12:19).** The only accepted
/// data state is exactly `data == .spandacMac` AND `ceremony == .accepted`,
/// both readable together. Everything else — a missing file, a corrupt one, a
/// partially written one, an unknown value, or an explicit `open` or
/// `declined` — reads as `.open`, with whatever ceremony state it names, or
/// `.neverShown` if that too cannot be read. Reads never write.
final class DataProviderStore {

    private let path: String
    private let lock = NSLock()

    private struct Stored: Codable {
        let data: String
        let ceremony: String
    }

    init(path: String) {
        self.path = path
    }

    /// `data.json` lives beside `mode.json`, sharing its directory, so a store
    /// built from a `PlaybackModeStore` needs no separate path of its own.
    convenience init(beside modes: PlaybackModeStore) {
        let dir = (modes.lockPath as NSString).deletingLastPathComponent
        self.init(path: (dir as NSString).appendingPathComponent("data.json"))
    }

    func read() -> (data: DataProviderSelection, ceremony: SwitchCeremonyState) {
        lock.lock(); defer { lock.unlock() }
        guard let raw = FileManager.default.contents(atPath: path),
              let stored = try? JSONDecoder().decode(Stored.self, from: raw)
        else { return (.open, .neverShown) }

        let ceremony: SwitchCeremonyState
        switch stored.ceremony {
        case "declined": ceremony = .declined
        case "accepted": ceremony = .accepted
        default: ceremony = .neverShown
        }

        // SpanDAC data only when the person accepted the switch: a file that
        // names SpanDAC under any other ceremony state (declined, never shown,
        // unknown) is not an accepted data state and reads as open.
        let data: DataProviderSelection =
            (stored.data == "spandac_mac" && ceremony == .accepted) ? .spandacMac : .open
        return (data, ceremony)
    }

    /// Atomic, like `PlaybackModeStore.set` (a bare write's crash-mid-write
    /// leaves a short file that reads as corrupt, which this repo has already
    /// measured elsewhere).
    @discardableResult
    private func write(data: String, ceremony: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        guard let encoded = try? JSONEncoder().encode(Stored(data: data, ceremony: ceremony))
        else { return false }
        do {
            try encoded.write(to: URL(fileURLWithPath: path), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Accepts SpanDAC as the data source and records the ceremony as shown
    /// and accepted, in one atomic write.
    @discardableResult
    func accept() -> Bool {
        write(data: "spandac_mac", ceremony: "accepted")
    }

    /// Records the ceremony as shown and declined; data stays `.open`.
    @discardableResult
    func decline() -> Bool {
        write(data: "open", ceremony: "declined")
    }

    /// The way back: data returns to `.open`, ceremony recorded as declined
    /// (so the switch screen does not show itself again on its own).
    @discardableResult
    func stopUsingSpanDAC() -> Bool {
        write(data: "open", ceremony: "declined")
    }
}

/// What the two stored files mean together (C-REPAIR): a stored SpanDAC
/// output is only ever live when data is exactly `.spandacMac` with an
/// `.accepted` ceremony; anything else is `.outputBlocked`, never a silent
/// migration to either side.
func effectiveSelection(data: DataProviderStore, modes: PlaybackModeStore) -> EffectiveSelection {
    let output = modes.mode()
    let (dataSelection, ceremony) = data.read()
    guard output.usesSource else {
        return .consistent(data: dataSelection, output: output)
    }
    guard dataSelection == .spandacMac, ceremony == .accepted else {
        return .outputBlocked(stored: output)
    }
    return .consistent(data: .spandacMac, output: output)
}

/// Person-facing sentence used wherever a SpanDAC row is available to choose.
let pickASpanDACOutput = "Pick a \(companionName) output to play this."

/// Said when `music play <words>` names no kind of thing (Q1: free words never
/// play with SpanDAC data on the MusicTUI output). Points at the form that does.
let playWordsNeedAKind =
    "Say what to play: music play --playlist \"<name>\" (or --album, --song, --artist); add shuffle to shuffle it."

/// The person-facing name for the non-SpanDAC output, everywhere a person
/// reads it. Never "Music.app" (that name stays internal: types, cases, and
/// code comments may keep it).
let musicTUIOutputName = "MusicTUI"

/// The person-facing name of the paid companion app (formerly "SpanDAC"; ruled
/// 2026-12-11). Only text a person reads goes through it; wire strings, config
/// paths, bundle ids and persisted names keep their machine spelling.
let companionName = "MusicTUI Companion"

/// The short form for one-line messages that would otherwise be cut off (ruled
/// 2026-12-13). Headers, Output tab labels and rows, and full sentences on roomy
/// screens keep `companionName`.
let companionShortName = "Companion"

/// Installed companion builds that predate the rename put "SpanDAC" in the
/// sentences they send (`error.detail` and the reasons built from it). Where such
/// a sentence becomes text a person reads, the old word is shown as the new name.
/// Presentation only: decoding, kinds and device NAMES are left as received.
func presentCompanionDetail(_ text: String) -> String {
    text.replacingOccurrences(of: "\\bSpanDAC\\b", with: companionName, options: .regularExpression)
}

/// The line when SpanDAC reports its DAC as the Mac's sound output, else nil.
/// Switching back to MusicTUI does not move the Mac's output off the DAC
/// SpanDAC chose (seen live 2026-11-03), so this REPLACES the usual "Output:
/// MusicTUI" / back-on-our-data line: the fact and the remedy come first and
/// fit a 50-column footer (cut at width - 4, `Shell.swift`); the device name is
/// last, where a cut costs nothing (Codex 2cb5eca0, 721aa7a5, 8e20a6ed).
/// Read-only: nothing here writes an output (Anthony 2026-11-06 11:30;
/// automatic restore is Backlog).
func macSoundStillOnTheDAC(_ output: SourceOutputInfo?) -> String? {
    guard let output, output.dac == .connected else { return nil }
    let core = "Mac sound still on DAC; check Sound settings"
    guard let name = output.name, !name.isEmpty else { return core + "." }
    return core + " (\(name))."
}

/// The status line after the Output tab switches to MusicTUI.
func musicTUIOutputLine(_ output: SourceOutputInfo?) -> String {
    macSoundStillOnTheDAC(output) ?? "Output: \(musicTUIOutputName)"
}

/// How long the line naming the Mac's sound output stays: longer than an
/// ordinary toast, since it carries an instruction (Codex 2cb5eca0).
let macSoundNoticeSeconds: TimeInterval = 10

