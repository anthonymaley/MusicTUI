// tools/music/Sources/TUI/AddConsentPrompt.swift
//
// The consent prompt (Option B plan §1.1, Phase 1: [A] and [Esc] only), and
// the partial-arrival choice that follows an add (D-B1).
//
// When a Discover or search play on a MusicTUI output (AirPlay, this Mac, or
// the Mac DAC route) would add songs that are not in the library, nothing is
// added until the person says so here:
//
//   'Kid A' isn't in your library.
//     [A]   Add 12 songs (they stay) and play lossless on SSL 2+   · 3 already yours
//     [Esc] Cancel
//
// The counts are `LibraryMembership`'s, never a title or artist match: only
// songs confirmed absent count toward "Add N"; owned-but-unresolved, ambiguous
// and unreadable songs show as "N can't be checked" and are never added. When
// nothing can be proven absent the prompt offers only [Esc] and names
// `music add`. No product pitch: the iPhone/iPad line belongs to the Output
// tab and onboarding.
//
// This file is the ONLY place a consent is minted for the prompt's [A]
// (`LibraryAddConsent.fromConsentPrompt`; `LibraryAddConsentScanTests` pins
// it). The consent is bound to exactly the request's ids and to the routing
// fence at the moment A was pressed.
//
// The prompt is the shell's, not a scene's: a Discover play has already moved
// to Now Playing when the membership read answers, so the prompt draws over
// whichever tab is showing and takes every key until it is answered.
import Foundation

// MARK: - What the prompt says

/// What the consent prompt is about.
struct AddConsentPrompt: Equatable {
    let request: LibraryAddConsentRequest
    /// What the Output tab calls the output: "Kitchen + Office", "SSL 2+".
    let outputName: String
    /// The Mac DAC route: the Output tab already says "lossless to your DAC"
    /// for it. AirPlay and this Mac's own output say only "play on".
    let lossless: Bool

    /// Nothing is provably absent: only [Esc], and a hint naming `music add`.
    var canAdd: Bool { request.addCount > 0 }
}

/// The hint when nothing can be checked.
let addItYourselfHint = "To add songs yourself: music search, then music add N."

/// The prompt's lines, top to bottom.
func addConsentPromptLines(_ prompt: AddConsentPrompt) -> [String] {
    let r = prompt.request
    var extras: [String] = []
    if r.alreadyOwned > 0 { extras.append("\(r.alreadyOwned) already yours") }
    if r.cantCheck > 0 { extras.append("\(r.cantCheck) can't be checked") }
    let tail = extras.isEmpty ? "" : "   \u{00B7} " + extras.joined(separator: " \u{00B7} ")
    guard prompt.canAdd else {
        return ["MusicTUI can't check whether '\(r.title)' is in your library." + tail,
                "  [Esc] Cancel",
                addItYourselfHint]
    }
    let songs = r.addCount == 1 ? "Add 1 song (it stays)" : "Add \(r.addCount) songs (they stay)"
    let play = prompt.lossless ? "play lossless on \(prompt.outputName)" : "play on \(prompt.outputName)"
    return ["'\(r.title)' isn't in your library.",
            "  [A]   \(songs) and \(play)" + tail,
            "  [Esc] Cancel"]
}

/// The partial-arrival choice (D-B1): some songs are in the library, the rest
/// have not appeared by the deadline.
struct ArrivalPrompt: Equatable {
    let title: String
    let available: Int
    let total: Int
}

func arrivalPromptLines(_ prompt: ArrivalPrompt) -> [String] {
    ["'\(prompt.title)': \(prompt.available) of \(prompt.total) songs are in your library so far.",
     "  [Enter] Play available (\(prompt.available)/\(prompt.total))",
     "  [C]     Check again",
     "  [Esc]   Cancel"]
}

/// The person's answer to the consent prompt.
enum AddConsentChoice: Equatable {
    /// [A]: the consent, minted here for exactly the request.
    case add(LibraryAddConsent)
    case cancel
}

/// The person's answer to the partial-arrival choice.
enum ArrivalChoice: Equatable {
    case playAvailable, checkAgain, cancel
}

/// Said when the person cancels: nothing was added and nothing played.
let addConsentCancelledLine = "Cancelled. Nothing was added and nothing played."
/// Said when the person cancels the partial-arrival choice.
func arrivalCancelledLine(_ title: String) -> String {
    "Nothing played. The songs of '\(title)' that were added stay in your library."
}

// MARK: - The shell's prompt

/// The one prompt on screen, owned by the shell. A play on the action queue
/// presents; the shell draws it over the active tab and hands it every key
/// until it is answered. The answer's handler runs on the shell's thread, so
/// it must hand any work back to the action queue.
final class AddConsentPromptCenter {
    private enum Shown {
        case consent(AddConsentPrompt, fence: () -> LibraryAddFence?, (AddConsentChoice) -> Void)
        case arrival(ArrivalPrompt, (ArrivalChoice) -> Void)
    }

    private let lock = NSLock()
    private var shown: Shown?
    private var changed = false

    init() {}

    var isShowing: Bool { lock.lock(); defer { lock.unlock() }; return shown != nil }

    /// The lines on screen now (for tests and the renderer).
    var lines: [String]? {
        lock.lock(); defer { lock.unlock() }
        switch shown {
        case .consent(let p, _, _)?: return addConsentPromptLines(p)
        case .arrival(let p, _)?: return arrivalPromptLines(p)
        case nil: return nil
        }
    }

    /// Whether the prompt appeared, changed or went since the last call: the
    /// shell repaints then.
    func takeChanged() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let was = changed
        changed = false
        return was
    }

    /// Shows the consent prompt. `fence` is read when A is pressed: the
    /// consent is bound to the routing fence at that moment. A prompt already
    /// showing is answered Cancel first.
    func present(_ prompt: AddConsentPrompt, fence: @escaping () -> LibraryAddFence?,
                 onChoice: @escaping (AddConsentChoice) -> Void) {
        replace(with: .consent(prompt, fence: fence, onChoice))
    }

    /// Shows the partial-arrival choice.
    func present(_ prompt: ArrivalPrompt, onChoice: @escaping (ArrivalChoice) -> Void) {
        replace(with: .arrival(prompt, onChoice))
    }

    private func replace(with next: Shown) {
        lock.lock()
        let previous = shown
        shown = next
        changed = true
        lock.unlock()
        cancel(previous)
    }

    private func cancel(_ shown: Shown?) {
        switch shown {
        case .consent(_, _, let handler)?: handler(.cancel)
        case .arrival(_, let handler)?: handler(.cancel)
        case nil: break
        }
    }

    /// A key while the prompt shows. Every key is taken; only the prompt's own
    /// keys do anything. Returns false only when nothing is showing.
    @discardableResult
    func handle(_ key: KeyPress) -> Bool {
        lock.lock()
        guard let current = shown else { lock.unlock(); return false }
        var answer: (() -> Void)?
        switch current {
        case .consent(let prompt, let fence, let handler):
            switch key {
            case .char("a"), .char("A"):
                guard prompt.canAdd else { break }
                // The person's yes, for exactly this request, under the
                // routing fence as it stands now.
                let consent = LibraryAddConsent.fromConsentPrompt(prompt.request, fence: fence())
                answer = { handler(.add(consent)) }
            case .escape:
                answer = { handler(.cancel) }
            default:
                break
            }
        case .arrival(_, let handler):
            switch key {
            case .enter, .char("p"), .char("P"):
                answer = { handler(.playAvailable) }
            case .char("c"), .char("C"):
                answer = { handler(.checkAgain) }
            case .escape:
                answer = { handler(.cancel) }
            default:
                break
            }
        }
        if answer != nil {
            shown = nil
            changed = true
        }
        lock.unlock()
        answer?()
        return true
    }

    /// The prompt as a box over the body, or "" when none shows.
    func render(frame: ShellFrame) -> String {
        guard let lines else { return "" }
        return renderPromptBox(lines, frame: frame)
    }
}

/// A bordered box, centred in the body, holding `lines`.
func renderPromptBox(_ lines: [String], frame: ShellFrame) -> String {
    let maxInner = max(10, frame.width - 8)
    let inner = min(maxInner, (lines.map(\.count).max() ?? 0) + 2)
    let height = lines.count + 2
    let top = frame.bodyY + max(0, (frame.bodyHeight - height) / 2)
    let left = max(1, (frame.width - inner - 2) / 2 + 1)
    var out = ""
    out += ANSICode.moveTo(row: top, col: left)
        + "\(ANSICode.cyan)\u{256D}\(String(repeating: "\u{2500}", count: inner))\u{256E}\(ANSICode.reset)"
    for (i, line) in lines.enumerated() {
        let text = truncText(line, to: inner - 2)
        let pad = String(repeating: " ", count: max(0, inner - 2 - text.count))
        let styled = i == 0 ? "\(ANSICode.bold)\(text)\(ANSICode.reset)" : text
        out += ANSICode.moveTo(row: top + 1 + i, col: left)
            + "\(ANSICode.cyan)\u{2502}\(ANSICode.reset) \(styled)\(pad) \(ANSICode.cyan)\u{2502}\(ANSICode.reset)"
    }
    out += ANSICode.moveTo(row: top + height - 1, col: left)
        + "\(ANSICode.cyan)\u{2570}\(String(repeating: "\u{2500}", count: inner))\u{256F}\(ANSICode.reset)"
    return out
}
