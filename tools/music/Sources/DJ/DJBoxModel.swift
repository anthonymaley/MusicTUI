// tools/music/Sources/DJ/DJBoxModel.swift
//
// The DJ box as a pure model: one line of raw text, one request id per ask,
// and a small set of stages. No I/O, no clock, no host: a key goes in, an
// optional emission comes out, and answers come back through `receive` keyed
// by the request id they were asked under.
//
// There is no card and no second Enter: when a plan arrives for the current
// request, `receive` hands it back to play and the box shows "Playing: ..." with
// its text emptied for the next request.
//
// REQUEST IDS. Every ask takes the next id; the model applies an answer only
// if it carries the current id AND the model is still waiting for it. So a
// newer prompt wins, an older answer (an error included) is dropped, and an
// edit of the text while a request is out drops that request too.
//
// Esc and the up arrow that leave the box are the HOST's: this model ignores
// them (up and down only move the artist picker).
import Foundation

struct DJBoxModel {
    /// Shown dim inside the box while it is empty and not focused; cut with an
    /// ellipsis where the box is narrower.
    static let placeholder = "Ask Virtual DJ\u{2026} e.g. \"jazz, fusion, rock\" or \"90s chill\""
    /// Set into the box's top border.
    static let label = "Virtual DJ"
    static let caret = "\u{258F}"
    static let maxTextLength = 400

    struct Picker: Equatable {
        let artist: String
        let hits: [CatalogueHit]
        var cursor = 0
        /// Already-resolved artists in an in-progress `multiArtistMix`.
        var resolvedArtists: [CatalogueHit] = []
        /// Remaining artist names to resolve after this picker in a `multiArtistMix`.
        var remainingArtists: [String] = []
        /// Requested album titles carried through artist disambiguation for an `albumMix`.
        var pendingAlbums: [String] = []
    }

    enum Stage: Equatable {
        /// The text is being edited; nothing is out.
        case typing
        /// A request is out.
        case reading
        /// The DJ understood; the lookups behind the plan are out. Carries the artist or genre.
        case working(String)
        case pick(Picker)
        /// The plan arrived and was handed to play: what was understood, as the card used to say it.
        case playing(String)
        case message(String)
    }

    enum Emission: Equatable {
        case ask(prompt: String, requestID: Int)
        case choose(CatalogueHit, requestID: Int)
        case chooseMulti(resolved: [CatalogueHit], remaining: [String], requestID: Int)
        case chooseAlbumMix(artist: CatalogueHit, albums: [String], requestID: Int)
    }

    /// What an answer did to the box.
    enum Receipt: Equatable {
        /// Not the request the box is waiting for: dropped.
        case ignored
        /// Applied; the screen changed.
        case changed
        /// A plan for the current request: play exactly this, once.
        case play(DJPlan)
    }

    struct Outcome: Equatable {
        var changed = false
        var emission: Emission?
    }

    private(set) var text = ""
    /// Character offset (`0...text.count`) of the text insertion caret inside `text`.
    private(set) var cursor = 0
    private(set) var stage: Stage = .typing
    private(set) var requestID = 0

    // MARK: derived view

    var statusLine: String? {
        switch stage {
        case .typing: return nil
        case .reading: return "Asking the DJ\u{2026}"
        case .working(let what): return "Looking up \(what)\u{2026}"
        case .pick(let picker):
            let verb = picker.remainingArtists.isEmpty ? "play" : "continue"
            return "Which \(picker.artist)? \u{2191}\u{2193} to move, Enter to \(verb)"
        case .playing(let line): return "Playing: \(line)"
        case .message(let text): return text
        }
    }

    // MARK: keys

    private func textIndex(_ offset: Int) -> String.Index {
        text.index(text.startIndex, offsetBy: min(max(0, offset), text.count))
    }

    mutating func handle(_ key: KeyPress) -> Outcome {
        switch key {
        case .enter:
            return enter()
        case .up, .down:
            guard case .pick(var picker) = stage else { return Outcome() }
            let moved = min(max(0, picker.cursor + (key == .down ? 1 : -1)), picker.hits.count - 1)
            guard moved != picker.cursor else { return Outcome() }
            picker.cursor = moved
            stage = .pick(picker)
            return Outcome(changed: true)
        case .left:
            guard cursor > 0 else { return Outcome() }
            cursor -= 1
            return Outcome(changed: true)
        case .right:
            guard cursor < text.count else { return Outcome() }
            cursor += 1
            return Outcome(changed: true)
        case .home, .char("\u{01}"): // Home / Ctrl-A
            guard cursor > 0 else { return Outcome() }
            cursor = 0
            return Outcome(changed: true)
        case .end, .char("\u{05}"): // End / Ctrl-E
            guard cursor < text.count else { return Outcome() }
            cursor = text.count
            return Outcome(changed: true)
        case .char(let c) where c == "\u{7F}" || c == "\u{8}": // Backspace
            let pos = min(max(0, cursor), text.count)
            guard pos > 0 else { return Outcome() }
            text.remove(at: textIndex(pos - 1))
            cursor = min(pos - 1, text.count)
            leaveSpentStage()
            return Outcome(changed: true)
        case .delete, .char("\u{04}"): // Forward Delete / Ctrl-D
            let pos = min(max(0, cursor), text.count)
            guard pos < text.count else { return Outcome() }
            text.remove(at: textIndex(pos))
            cursor = min(pos, text.count)
            leaveSpentStage()
            return Outcome(changed: true)
        case .char("\u{15}"): // Ctrl-U: kill to start of line
            let pos = min(max(0, cursor), text.count)
            guard pos > 0 else { return Outcome() }
            text.removeSubrange(text.startIndex..<textIndex(pos))
            cursor = 0
            leaveSpentStage()
            return Outcome(changed: true)
        case .char("\u{0B}"): // Ctrl-K: kill to end of line
            let pos = min(max(0, cursor), text.count)
            guard pos < text.count else { return Outcome() }
            text.removeSubrange(textIndex(pos)..<text.endIndex)
            cursor = min(pos, text.count)
            leaveSpentStage()
            return Outcome(changed: true)
        case .char("\u{17}"): // Ctrl-W: delete previous word
            let pos = min(max(0, cursor), text.count)
            guard pos > 0 else { return Outcome() }
            let chars = Array(text)
            var start = min(pos, chars.count)
            while start > 0 && chars[start - 1].isWhitespace { start -= 1 }
            while start > 0 && !chars[start - 1].isWhitespace { start -= 1 }
            text.removeSubrange(textIndex(start)..<textIndex(pos))
            cursor = min(start, text.count)
            leaveSpentStage()
            return Outcome(changed: true)
        case .space:
            return insert(" ")
        case .char(let c):
            return insert(c)
        default:
            return Outcome()
        }
    }

    private mutating func insert(_ c: Character) -> Outcome {
        guard c.unicodeScalars.allSatisfy({ $0.value >= 0x20 && !(0x7F...0x9F).contains($0.value) }),
              text.count < Self.maxTextLength else { return Outcome() }
        let pos = min(max(0, cursor), text.count)
        let idx = textIndex(pos)
        // Build via prefix + c + suffix so combining marks / emoji ZWJ sequences
        // that merge with the preceding grapheme keep `cursor` strictly aligned
        // on a valid extended grapheme cluster boundary (`0...text.count`).
        let prefixPlusChar = String(text[..<idx]) + String(c)
        let suffix = String(text[idx...])
        text = prefixPlusChar + suffix
        cursor = min(prefixPlusChar.count, text.count)
        leaveSpentStage()
        return Outcome(changed: true)
    }

    /// Editing the prompt drops a picker, a message or a spent plan: it
    /// is a new prompt now. A request still out is dropped with the old text:
    /// the box is no longer waiting, so its answer (a failure too) finds
    /// nothing to land on, even before the next Enter numbers a new request.
    private mutating func leaveSpentStage() {
        stage = .typing
    }

    /// A request is out and the box is waiting for it.
    var isRequestOut: Bool {
        switch stage {
        case .reading, .working: return true
        default: return false
        }
    }

    /// The artist picker is showing: up and down move it, and the host leaves
    /// the box only on Esc.
    var isPicking: Bool {
        if case .pick = stage { return true }
        return false
    }

    private mutating func enter() -> Outcome {
        switch stage {
        case .pick(let picker):
            guard picker.hits.indices.contains(picker.cursor) else { return Outcome() }
            let hit = picker.hits[picker.cursor]
            requestID += 1
            if !picker.pendingAlbums.isEmpty {
                stage = .working(Self.clean(djAlbumMixTitle(artist: hit.title, albums: picker.pendingAlbums)))
                return Outcome(changed: true, emission: .chooseAlbumMix(artist: hit,
                                                                        albums: picker.pendingAlbums,
                                                                        requestID: requestID))
            }
            if picker.resolvedArtists.isEmpty && picker.remainingArtists.isEmpty {
                stage = .working(Self.clean(hit.title))
                return Outcome(changed: true, emission: .choose(hit, requestID: requestID))
            }
            let resolved = picker.resolvedArtists + [hit]
            let label = picker.remainingArtists.first ?? djJoinArtistNames(resolved.map(\.title))
            stage = .working(Self.clean(label))
            return Outcome(changed: true, emission: .chooseMulti(resolved: resolved,
                                                                 remaining: picker.remainingArtists,
                                                                 requestID: requestID))
        case .typing, .reading, .working, .playing, .message:
            let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prompt.isEmpty else { return Outcome() }
            requestID += 1
            text = prompt
            cursor = prompt.count
            stage = .reading
            return Outcome(changed: true, emission: .ask(prompt: prompt, requestID: requestID))
        }
    }

    // MARK: answers

    @discardableResult
    mutating func receive(_ outcome: DJOutcome, requestID id: Int) -> Receipt {
        guard id == requestID else { return .ignored }
        switch stage {
        case .reading, .working: break
        default: return .ignored
        }
        switch outcome {
        case .working(let what):
            let cleaned = Self.clean(what)
            if case .working(let current) = stage, current == cleaned { return .ignored }
            stage = .working(cleaned)
        case .message(let words):
            stage = .message(Self.clean(words))
        case .pick(let artist, let hits, let resolvedArtists, let remainingArtists, let pendingAlbums):
            guard !hits.isEmpty else { return .ignored }
            stage = .pick(Picker(artist: Self.clean(artist), hits: hits,
                                 resolvedArtists: resolvedArtists, remainingArtists: remainingArtists,
                                 pendingAlbums: pendingAlbums))
        case .plan(let plan):
            // Played straight away: the box empties for the next request.
            stage = .playing(Self.clean(plan.line))
            text = ""
            cursor = 0
            return .play(plan)
        }
        return .changed
    }

    /// The plan was refused or failed after the box said it was playing: the
    /// box says why instead, if it is still showing that play. False when it moved on.
    @discardableResult
    mutating func playFailed(requestID id: Int, saying words: String) -> Bool {
        guard id == requestID, case .playing = stage else { return false }
        stage = .message(Self.clean(words))
        return true
    }

    /// Whatever is held is dropped for a reason, and the box says why.
    /// Anything still out for the old request is dropped with it.
    mutating func drop(saying words: String) {
        requestID += 1
        stage = .message(Self.clean(words))
    }

    /// Compute a horizontal viewport around `cursor` that fits strictly inside
    /// `maxCells` terminal display columns (including the 1-cell `caret`).
    /// Balances context on BOTH sides of the caret (so characters immediately
    /// after the caret remain visible for mid-text editing / forward-delete),
    /// preserves wide/CJK/emoji display widths, and adds leading/trailing `…`
    /// indicators only when they fit inside `maxCells`.
    static func visibleWindow(text: String, cursor: Int, maxCells: Int) -> (before: String, after: String, visibleWidth: Int) {
        guard maxCells >= 1 else { return ("", "", 0) }
        let caretW = graphemeDisplayWidth(caret.first ?? "|")
        let room = max(0, maxCells - caretW)
        let chars = Array(text)
        let pos = min(max(0, cursor), chars.count)
        let widths = chars.map { graphemeDisplayWidth($0) }
        let totalW = widths.reduce(0, +)
        if totalW <= room {
            return (String(chars[0..<pos]), String(chars[pos..<chars.count]), totalW + caretW)
        }
        guard room > 0 else { return ("", "", min(caretW, maxCells)) }

        var start = pos
        var end = pos
        var used = 0

        func reserveLeft(_ s: Int) -> Int { s > 0 ? 1 : 0 }
        func reserveRight(_ e: Int) -> Int { e < chars.count ? 1 : 0 }

        func tryExpandRight() -> Bool {
            guard end < chars.count else { return false }
            let nextEnd = end + 1
            let w = widths[end]
            let needed = used + w + reserveLeft(start) + reserveRight(nextEnd)
            guard needed <= room else { return false }
            end = nextEnd
            used += w
            return true
        }

        func tryExpandLeft() -> Bool {
            guard start > 0 else { return false }
            let nextStart = start - 1
            let w = widths[nextStart]
            let needed = used + w + reserveLeft(nextStart) + reserveRight(end)
            guard needed <= room else { return false }
            start = nextStart
            used += w
            return true
        }

        // First reserve up to ~1/3 of the viewport (at least 1 char) on the right
        // so the character immediately after the caret is visible when editing
        // mid-prompt, then expand left and right alternately to balance context.
        let rightSeedTarget = max(1, room / 3)
        var rightSeedUsed = 0
        while end < chars.count && rightSeedUsed < rightSeedTarget {
            let w = widths[end]
            if !tryExpandRight() { break }
            rightSeedUsed += w
        }
        var progressed = true
        while progressed {
            progressed = false
            if tryExpandLeft() { progressed = true }
            if tryExpandRight() { progressed = true }
        }

        // Only emit ellipsis markers when they actually fit inside `room` (protects
        // ultra-narrow viewports like `maxCells == 2`).
        var leftEllipsis = ""
        var leftEllipsisW = 0
        var rightEllipsis = ""
        var rightEllipsisW = 0
        if start > 0 && used + 1 <= room {
            leftEllipsis = "\u{2026}"
            leftEllipsisW = 1
        }
        if end < chars.count && used + leftEllipsisW + 1 <= room {
            rightEllipsis = "\u{2026}"
            rightEllipsisW = 1
        }

        let before = leftEllipsis + String(chars[start..<pos])
        let after = String(chars[pos..<end]) + rightEllipsis
        let visibleW = used + leftEllipsisW + rightEllipsisW + caretW
        return (before, after, visibleW)
    }

    /// Text from Apple, SpanDAC or a model never carries a control scalar to the screen.
    static func clean(_ words: String) -> String {
        String(String.UnicodeScalarView(words.unicodeScalars.filter {
            !($0.value < 0x20 || (0x7F...0x9F).contains($0.value))
        }))
    }
}

/// Render label for a picker candidate row. When `hits` contains duplicate titles
/// (e.g. two artists named `"Nirvana"` or `"Fouk"`), disambiguate with `subtitle`
/// when available and distinct, falling back to `[hit.id]` so the listener can
/// tell identical-name choices apart.
func djPickerRowLabel(_ hit: CatalogueHit, in hits: [CatalogueHit]) -> String {
    let sameTitle = hits.filter { $0.title == hit.title }
    guard sameTitle.count > 1 else { return hit.title }
    if let sub = hit.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines), !sub.isEmpty {
        let sameSub = sameTitle.filter {
            $0.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines) == sub
        }
        if sameSub.count == 1 {
            return "\(hit.title) \u{2014} \(sub)"
        }
        return "\(hit.title) \u{2014} \(sub) [\(hit.id)]"
    }
    return "\(hit.title) [\(hit.id)]"
}
