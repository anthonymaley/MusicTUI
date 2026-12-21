// tools/music/Tests/MusicTests/AddConsentPromptTests.swift
//
// Option B §1.1: the consent prompt's words and keys, the partial-arrival
// choice (D-B1), and the Discover play through them: Esc adds nothing and
// plays nothing, [A] adds exactly the songs confirmed absent and plays them by
// identity, an owned album plays with no prompt and no add, nothing provable
// offers only Esc, and an earlier add's songs are reconciled read-only. Real
// scene and coordinator over temporary stores; Companion, the library check
// and the player are fakes, and the external-call tripwire is armed.
import XCTest
@testable import music

final class AddConsentPromptTests: XCTestCase {

    override func setUp() {
        super.setUp()
        ExternalCallTripwire.shared.arm()
    }

    override func tearDown() {
        let escaped = ExternalCallTripwire.shared.disarm()
        XCTAssertEqual(escaped.count, 0, "a call escaped the fakes: \(escaped)")
        super.tearDown()
    }

    private func request(add: Int, owned: Int = 0, cantCheck: Int = 0, title: String = "Kid A") -> LibraryAddConsentRequest {
        .addSongs(title: title, ids: (0..<add).map { "id\($0)" }, addCount: add, alreadyOwned: owned,
                  cantCheck: cantCheck)
    }

    // MARK: - Words

    func testThePromptSaysExactlyWhatAPressAdds() {
        XCTAssertEqual(addConsentPromptLines(AddConsentPrompt(request: request(add: 12, owned: 3),
                                                              outputName: "SSL 2+", lossless: true)), [
            "'Kid A' isn't in your library.",
            "  [A]   Add 12 songs (they stay) and play lossless on SSL 2+   \u{00B7} 3 already yours",
            "  [Esc] Cancel",
        ])
        XCTAssertEqual(addConsentPromptLines(AddConsentPrompt(request: request(add: 1, cantCheck: 2),
                                                              outputName: "Kitchen + Office", lossless: false)), [
            "'Kid A' isn't in your library.",
            "  [A]   Add 1 song (it stays) and play on Kitchen + Office   \u{00B7} 2 can't be checked",
            "  [Esc] Cancel",
        ])
    }

    func testNothingProvableOffersOnlyEscAndNamesMusicAdd() {
        let lines = addConsentPromptLines(AddConsentPrompt(request: request(add: 0, owned: 4, cantCheck: 5),
                                                           outputName: "Kitchen", lossless: false))
        XCTAssertEqual(lines, [
            "MusicTUI can't check whether 'Kid A' is in your library.   \u{00B7} 4 already yours \u{00B7} 5 can't be checked",
            "  [Esc] Cancel",
            addItYourselfHint,
        ])
        XCTAssertFalse(lines.contains { $0.contains("[A]") })
        XCTAssertTrue(addItYourselfHint.contains("music add"))
    }

    func testNoPitchAndNoLosslessClaimOffTheRoute() {
        let text = addConsentPromptLines(AddConsentPrompt(request: request(add: 3), outputName: "Kitchen",
                                                          lossless: false)).joined(separator: "\n")
        for word in ["lossless", "iPhone", "iPad", "Companion", "bit-perfect", "trial", "buy"] {
            XCTAssertFalse(text.contains(word), word)
        }
    }

    func testTheArrivalChoiceOffersPlayAvailableAndCheckAgain() {
        XCTAssertEqual(arrivalPromptLines(ArrivalPrompt(title: "GTA VI", available: 47, total: 61)), [
            "'GTA VI': 47 of 61 songs are in your library so far.",
            "  [Enter] Play available (47/61)",
            "  [C]     Check again",
            "  [Esc]   Cancel",
        ])
    }

    // MARK: - Keys

    func testAMintsAConsentForExactlyTheRequestUnderTheFenceAtThePress() throws {
        let center = AddConsentPromptCenter()
        let r = request(add: 2)
        var fenceReads = 0
        var answers: [AddConsentChoice] = []
        center.present(AddConsentPrompt(request: r, outputName: "Kitchen", lossless: false),
                       fence: { fenceReads += 1; return LibraryAddFence(label: "t", minted: [1], read: { [1] }) },
                       onChoice: { answers.append($0) })
        XCTAssertTrue(center.isShowing)
        XCTAssertEqual(fenceReads, 0, "the fence is read at the press, not before")
        center.paint()

        XCTAssertTrue(center.handle(.char("x")), "every key is taken")
        XCTAssertTrue(center.handle(.enter))
        XCTAssertEqual(answers, [], "only A or Esc answers")
        XCTAssertTrue(center.handle(.char("a")))

        XCTAssertFalse(center.isShowing)
        XCTAssertEqual(fenceReads, 1)
        guard case .add(let consent)? = answers.first else { return XCTFail("\(answers)") }
        XCTAssertEqual(consent.origin, .consentPrompt)
        XCTAssertEqual(consent.ids, r.ids)
        XCTAssertTrue(consent.permits(.addSongs(r.ids)))
        XCTAssertFalse(consent.permits(.addSongs(r.ids + ["other"])))
        XCTAssertFalse(center.handle(.char("a")), "nothing is showing")
    }

    func testEscCancelsAndANewPromptCancelsTheOldOne() {
        let center = AddConsentPromptCenter()
        var first: [AddConsentChoice] = []
        var second: [AddConsentChoice] = []
        center.present(AddConsentPrompt(request: request(add: 1), outputName: "K", lossless: false),
                       fence: { nil }, onChoice: { first.append($0) })
        center.present(AddConsentPrompt(request: request(add: 2), outputName: "K", lossless: false),
                       fence: { nil }, onChoice: { second.append($0) })
        XCTAssertEqual(first, [.cancel])
        center.paint().handle(.escape)
        XCTAssertEqual(second, [.cancel])
        XCTAssertFalse(center.isShowing)
    }

    func testTheCantCheckPromptIgnoresA() {
        let center = AddConsentPromptCenter()
        var answers: [AddConsentChoice] = []
        center.present(AddConsentPrompt(request: request(add: 0, cantCheck: 3), outputName: "K", lossless: false),
                       fence: { nil }, onChoice: { answers.append($0) })
        center.paint().handle(.char("a"))
        XCTAssertEqual(answers, [])
        XCTAssertTrue(center.isShowing)
        center.handle(.escape)
        XCTAssertEqual(answers, [.cancel])
    }

    func testTheArrivalChoiceKeys() {
        for (key, expected) in [(KeyPress.enter, ArrivalChoice.playAvailable), (.char("p"), .playAvailable),
                                (.char("c"), .checkAgain), (.escape, .cancel)] {
            let center = AddConsentPromptCenter()
            var answers: [ArrivalChoice] = []
            center.present(ArrivalPrompt(title: "T", available: 1, total: 2), onChoice: { answers.append($0) })
            center.paint().handle(.char("a"))
            XCTAssertEqual(answers, [], "\(key)")
            center.handle(key)
            XCTAssertEqual(answers, [expected], "\(key)")
        }
    }

    func testThePromptRendersAsABoxInsideTheBodyAndTakesChanges() {
        let center = AddConsentPromptCenter()
        XCTAssertFalse(center.takeChanged())
        XCTAssertEqual(center.render(frame: frame(width: 100)), .none)
        center.present(AddConsentPrompt(request: request(add: 12, owned: 3), outputName: "SSL 2+", lossless: true),
                       fence: { nil }, onChoice: { _ in })
        XCTAssertTrue(center.takeChanged())
        XCTAssertFalse(center.takeChanged())
        for width in [40, 120] {
            let out = center.render(frame: frame(width: width)).ansi
            XCTAssertTrue(out.contains("Kid A"), "\(width)")
            XCTAssertTrue(out.contains("[Esc] Cancel"), "\(width)")
            XCTAssertTrue(out.contains("\u{256D}") && out.contains("\u{256F}"), "\(width)")
        }
    }

    // MARK: - A prompt answers only once painted (review B1)

    private func consent(_ add: Int, title: String = "Kid A") -> AddConsentPrompt {
        AddConsentPrompt(request: request(add: add, title: title), outputName: "Kitchen", lossless: false)
    }

    func testAPromptThatArrivesDuringInputPollingTakesNoKeyUntilPainted() {
        let center = AddConsentPromptCenter()
        var answers: [AddConsentChoice] = []
        // The shell painted a frame with no prompt, then sat in KeyPress.read;
        // the prompt arrives from the action queue while the person types.
        _ = center.render(frame: frame(width: 100))
        center.present(consent(2), fence: { nil }, onChoice: { answers.append($0) })

        for key in [KeyPress.char("a"), .char("A"), .enter, .escape] {
            XCTAssertTrue(center.handle(key), "the key was not taken: \(key)")
        }
        XCTAssertEqual(answers, [], "a key typed before the prompt was on screen answered it")
        XCTAssertTrue(center.isShowing)
        XCTAssertFalse(center.isArmed)

        center.paint()
        XCTAssertTrue(center.isArmed)
        center.handle(.char("a"))
        guard case .add(let c)? = answers.first else { return XCTFail("\(answers)") }
        XCTAssertEqual(c.ids, ["id0", "id1"])
    }

    func testAReplacementDuringInputPollingIsNotApprovedByAKeyMeantForThePromptBefore() {
        let center = AddConsentPromptCenter()
        var first: [AddConsentChoice] = []
        var second: [AddConsentChoice] = []
        center.present(consent(1, title: "First"), fence: { nil }, onChoice: { first.append($0) })
        center.paint()
        // He reads "First" and reaches for A; "Second" replaces it before the
        // next paint, so the A lands on a prompt he has not seen.
        center.present(consent(3, title: "Second"), fence: { nil }, onChoice: { second.append($0) })
        XCTAssertEqual(first, [.cancel], "the replaced prompt is answered Cancel")
        center.handle(.char("a"))
        XCTAssertEqual(second, [], "an A meant for the first prompt approved its replacement")
        XCTAssertFalse(center.isArmed)

        center.paint()
        center.handle(.char("a"))
        guard case .add(let c)? = second.first else { return XCTFail("\(second)") }
        XCTAssertEqual(c.ids, ["id0", "id1", "id2"], "the consent is not for the prompt on screen")
    }

    func testAPaintOfTheReplacedPromptDoesNotArmItsReplacement() {
        let center = AddConsentPromptCenter()
        var answers: [AddConsentChoice] = []
        center.present(consent(1, title: "First"), fence: { nil }, onChoice: { _ in })
        // The shell renders "First", the action queue replaces it while the
        // frame is being written, then the shell reports what it painted.
        let painted = center.render(frame: frame(width: 100))
        center.present(consent(2, title: "Second"), fence: { nil }, onChoice: { answers.append($0) })
        XCTAssertTrue(center.takeChanged(), "the shell is not told to paint the replacement")
        center.markPainted(painted.generation!, choiceWhole: painted.choiceWhole)
        center.handle(.char("a"))
        XCTAssertEqual(answers, [])
        XCTAssertTrue(painted.ansi.contains("First"))
    }

    func testTheArrivalChoiceArrivingOverAConsentPromptTakesNoEnterUntilPainted() {
        let center = AddConsentPromptCenter()
        var arrival: [ArrivalChoice] = []
        center.present(consent(1), fence: { nil }, onChoice: { _ in })
        center.paint()
        center.present(ArrivalPrompt(title: "T", available: 1, total: 2), onChoice: { arrival.append($0) })
        for key in [KeyPress.enter, .char("p"), .char("c"), .escape] { center.handle(key) }
        XCTAssertEqual(arrival, [], "Play available or Check again was chosen unseen")
        center.paint().handle(.char("c"))
        XCTAssertEqual(arrival, [.checkAgain])
    }

    func testKeysWaitingWhenAPromptFirstShowsAreDiscardedAndCtrlCStillQuits() {
        var waiting: [KeyPress] = [.char("k"), .char("i"), .char("d"), .char(" "), .char("a")]
        XCTAssertEqual(discardTypeAhead(read: { waiting.isEmpty ? .empty : .consumed(waiting.removeFirst()) }),
                       TypeAheadDrain(sawCtrlC: false, complete: true))
        XCTAssertEqual(waiting, [], "a key typed before the prompt showed was left to answer it")

        waiting = [.char("a"), .ctrlC, .char("b")]
        XCTAssertTrue(discardTypeAhead(read: { waiting.isEmpty ? .empty : .consumed(waiting.removeFirst()) }).sawCtrlC,
                      "a Ctrl-C among the discarded keys was lost")

        // Review round 3, B1: consumed sequences that are no key (an ignored
        // escape, a mouse release) are NOT idleness, however many in a row.
        var script: [DrainStep] = [.consumed(.char("a")), .consumed(nil), .consumed(nil), .consumed(nil),
                                   .consumed(nil), .consumed(.char("c")), .empty, .empty, .consumed(.char("z"))]
        XCTAssertEqual(discardTypeAhead(read: { script.isEmpty ? .empty : script.removeFirst() }),
                       TypeAheadDrain(sawCtrlC: false, complete: true))
        XCTAssertEqual(script, [.consumed(.char("z"))], "the drain stopped before the buffer was confirmed empty")

        var reads = 0
        XCTAssertEqual(discardTypeAhead(limit: 5, read: { reads += 1; return .consumed(.char("x")) }),
                       TypeAheadDrain(sawCtrlC: false, complete: false),
                       "a pass that stopped at its limit with keys still coming called itself complete")
        XCTAssertEqual(reads, 5, "an endless stream is not bounded")
    }

    /// Review round 3, B1, at the byte level: three escape sequences the
    /// parser ignores, then 'a', all already waiting when the prompt is first
    /// painted. Before the fix `read(timeout: 0)` answered nil for each
    /// ignored sequence, the drain took three nils for an empty buffer, armed
    /// the prompt, and the queued 'a' then approved it unseen.
    func testIgnoredEscapeSequencesFollowedByAKeyNeverArmThePromptEarly() {
        defer { KeyPress.resetInputForTesting() }
        // ESC [ 2 0 0 ~ (bracketed-paste start), ESC [ 9 9 ~ and ESC [ Z-less
        // junk: each a whole sequence the parser consumes and maps to no key.
        let ignored: [UInt8] = [0x1B, 0x5B, 0x32, 0x30, 0x30, 0x7E,
                                0x1B, 0x5B, 0x39, 0x39, 0x7E,
                                0x1B, 0x5B, 0x39, 0x38, 0x7E,
                                0x1B, 0x5B, 0x39, 0x37, 0x7E]
        var bytes: [UInt8] = ignored + [UInt8(ascii: "a")]
        KeyPress.input = KeyPress.ByteInput(
            next: { bytes.isEmpty ? nil : bytes.removeFirst() },
            nextWithin: { _ in bytes.isEmpty ? nil : bytes.removeFirst() })
        // Precondition: each ignored sequence really reads as no key.
        var probe = ignored + [UInt8(ascii: "a")]
        bytes = probe
        var keys: [KeyPress?] = []
        for _ in 0..<4 { keys.append(KeyPress.read(timeout: 0)) }
        XCTAssertEqual(keys.prefix(3).filter { $0 != nil }.count, 0, "test bytes are not ignored sequences: \(keys)")
        probe = []

        bytes = ignored + [UInt8(ascii: "a")]
        let center = AddConsentPromptCenter()
        var answers: [AddConsentChoice] = []
        center.present(consent(2), fence: { nil }, onChoice: { answers.append($0) })
        var arming = PromptArming()
        arming.painted(center.render(frame: frame(width: 100)))
        XCTAssertFalse(arming.step(center, read: { KeyPress.drainStep() }))
        XCTAssertEqual(bytes, [], "the queued 'a' was left behind the ignored sequences")
        XCTAssertTrue(center.isChoiceArmed)
        XCTAssertEqual(answers, [], "a key typed before the prompt showed approved it")
    }

    /// Review round 2, B1: a type-ahead backlog longer than one drain pass
    /// keeps the prompt unarmed until all of it is gone; it is never armed
    /// with keys still waiting.
    func testABacklogLongerThanOneDrainPassKeepsThePromptUnarmedUntilItIsGone() {
        let center = AddConsentPromptCenter()
        var answers: [AddConsentChoice] = []
        center.present(consent(2), fence: { nil }, onChoice: { answers.append($0) })
        var arming = PromptArming()
        var waiting = [KeyPress](repeating: .char("a"), count: 300)
        let read: () -> DrainStep = { waiting.isEmpty ? .empty : .consumed(waiting.removeFirst()) }

        arming.painted(center.render(frame: frame(width: 100)))
        XCTAssertFalse(arming.step(center, limit: 256, read: read))
        XCTAssertEqual(waiting.count, 44, "the first pass did not read up to its limit")
        XCTAssertFalse(center.isArmed, "armed with 44 keys still waiting")
        // The shell's own key read takes the next waiting key to the prompt.
        if case .consumed(let key?) = read() { center.handle(key) }
        XCTAssertEqual(answers, [], "a key typed before the prompt showed approved it")

        // The next loop pass finishes the backlog, then arms.
        XCTAssertFalse(arming.step(center, limit: 256, read: read))
        XCTAssertEqual(waiting, [])
        XCTAssertTrue(center.isChoiceArmed)
        XCTAssertEqual(answers, [])
        center.handle(.char("a"))
        guard case .add? = answers.first else { return XCTFail("\(answers)") }
    }

    func testTheDrainKeepsCtrlCAndStartsAgainForAReplacement() {
        let center = AddConsentPromptCenter()
        var second: [AddConsentChoice] = []
        center.present(consent(1, title: "First"), fence: { nil }, onChoice: { _ in })
        var arming = PromptArming()
        // Eight keys, then Ctrl-C: the first pass of five stops short of it.
        var waiting: [KeyPress] = Array(repeating: .char("x"), count: 8) + [.ctrlC]
        let read: () -> DrainStep = { waiting.isEmpty ? .empty : .consumed(waiting.removeFirst()) }
        arming.painted(center.render(frame: frame(width: 100)))
        XCTAssertFalse(arming.step(center, limit: 5, read: read))
        XCTAssertTrue(arming.step(center, limit: 5, read: read), "a Ctrl-C in a later pass was lost")

        // Drained and armed for First; Second replaces it and is painted.
        waiting = []
        XCTAssertFalse(arming.step(center, read: read))
        XCTAssertTrue(center.isArmed)
        center.present(consent(3, title: "Second"), fence: { nil }, onChoice: { second.append($0) })
        waiting = [.char("a"), .char("a")]
        arming.painted(center.render(frame: frame(width: 100)))
        XCTAssertFalse(arming.step(center, read: read))
        XCTAssertEqual(waiting, [], "keys waiting when the replacement showed were left to answer it")
        XCTAssertEqual(second, [])
        XCTAssertTrue(center.isChoiceArmed)

        // A frame with no prompt arms nothing.
        var idle = PromptArming()
        idle.painted(.none)
        XCTAssertFalse(idle.step(center, read: { XCTFail("read with no prompt on screen"); return .empty }))
    }

    func testControlCharactersInTitlesAndSpeakerNamesNeverReachTheTerminal() {
        let hostile = "Kid A\u{1B}[2J\u{1B}]0;owned\u{07}\nline\u{0}two\u{9B}31m"
        let lines = addConsentPromptLines(AddConsentPrompt(request: request(add: 1, title: hostile),
                                                           outputName: "Kitchen\u{1B}[5;1H\r", lossless: false))
            + arrivalPromptLines(ArrivalPrompt(title: hostile, available: 1, total: 2))
            + [arrivalCancelledLine(hostile)]
        for line in lines {
            for scalar in line.unicodeScalars {
                let v = scalar.value
                XCTAssertFalse(v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v), "control \(v) in \(line.debugDescription)")
            }
        }
        XCTAssertEqual(lines[0], "'Kid A linetwo31m' isn't in your library.")
        XCTAssertTrue(lines[1].hasSuffix("play on Kitchen "), lines[1])
    }

    func testKittyCoversAreHiddenUnderThePromptWithNoResendAndComeBackOnceItGoes() {
        var gate = PromptArtGate(kittyEnabled: true)
        XCTAssertFalse(gate.beforeScene(promptShowing: false))
        XCTAssertEqual(gate.afterScene(promptShowing: false), "", "art was removed with no prompt")

        // The prompt arrives: every frame it shows removes placements and
        // never asks the scenes to place (and so re-send) their covers.
        for _ in 0..<3 {
            XCTAssertFalse(gate.beforeScene(promptShowing: true), "the scenes were told to place art under the prompt")
            let tail = gate.afterScene(promptShowing: true)
            XCTAssertEqual(tail, kittyDeletePlacementsEscape())
            XCTAssertTrue(tail.contains("d=a"), "the escape would free the image data")
        }
        // It goes: the scenes place their covers again on the next frame, once.
        XCTAssertTrue(gate.beforeScene(promptShowing: false))
        XCTAssertEqual(gate.afterScene(promptShowing: false), "")
        XCTAssertFalse(gate.beforeScene(promptShowing: false))

        var plain = PromptArtGate(kittyEnabled: false)
        XCTAssertEqual(plain.afterScene(promptShowing: true), "", "a non-Kitty terminal got a Kitty escape")
        XCTAssertFalse(plain.beforeScene(promptShowing: false))
    }

    /// Review round 3, I3: at every terminal height, a paint that arms [A]
    /// also shows at least one row of the title naming what [A] adds. Where
    /// title, [A] and [Esc] can't all fit, the box asks for a larger window
    /// and [A] stays dead.
    func testAChoiceIsNeverArmedWithoutATitleRowAtAnyHeight() {
        var sawTooSmall = false
        var sawArmed = false
        for height in 4...30 {
            let center = AddConsentPromptCenter()
            var answers: [AddConsentChoice] = []
            center.present(consent(12, title: "Kid A"), fence: { nil }, onChoice: { answers.append($0) })
            let paint = center.render(frame: shellLayout(width: 100, height: height, cellW: 8, cellH: 16))
            center.markPainted(paint.generation!, choiceWhole: paint.choiceWhole)
            center.handle(.char("a"))
            if paint.choiceWhole {
                sawArmed = true
                XCTAssertTrue(paint.ansi.contains("Kid A"), "height \(height): [A] armed with no title row")
                XCTAssertEqual(answers.count, 1, "height \(height)")
            } else {
                sawTooSmall = sawTooSmall || paint.ansi.contains(promptTooSmallLine)
                XCTAssertEqual(answers, [], "height \(height): [A] answered on a clipped prompt")
            }
        }
        XCTAssertTrue(sawArmed && sawTooSmall, "the sweep never crossed the size boundary")
    }

    private func frame(width: Int) -> ShellFrame {
        shellLayout(width: width, height: 30, cellW: 8, cellH: 16)
    }

    // MARK: - The Discover play through the prompt

    private struct Rig {
        let scene: DiscoverScene
        let routing: RoutingCoordinator
        let status: StatusStore
        let actions: ActionRunner
        let lib: FakeAppleLibrary
        let mac: FakeSpanDACMac
        let queue: DiscoverQueueRecorder
        let center: AddConsentPromptCenter
        let read: DiscoverScene.RowsRead
    }

    private let rows: [DiscoverItem] = (1...4).map {
        DiscoverItem(id: "80\($0)", name: "Song \($0)", subtitle: "Artist", url: nil, artworkURL: nil, detail: .song)
    }
    private var album: DiscoverItem {
        DiscoverItem(id: "1440000009", name: "Kid A", subtitle: "Radiohead", url: nil, artworkURL: nil,
                     detail: .album(trackCount: nil, year: nil, genre: nil))
    }

    private func rig(route: Bool = false) throws -> Rig {
        let data = SceneDataRig(output: .musicApp, accepted: true)
        let routing = data.coordinator()
        routing.macRouteStore.set(route)
        let status = StatusStore()
        let actions = ActionRunner(status: status)
        let lib = FakeAppleLibrary()
        for row in rows { lib.catalogue[row.id] = (row.name, "Artist", "Kid A") }
        let mac = FakeSpanDACMac(library: lib)
        let seamsLifecycle = DiscoverLifecycleCoordinator.Seams(
            runSweep: { _ in }, create: { _, _ in XCTFail("the web-service create ran") }, readCount: { _ in 0 },
            play: { _ in XCTFail("a container played") }, confirmRead: { _ in "" }, post: { _ in },
            scheduler: DiscoverScheduler(now: { Date() }, deadline: { _ in Date() }, delay: { _ in }))
        let lifecycle = DiscoverLifecycleCoordinator(seams: seamsLifecycle)
        lifecycle.completeLaunchSweep(.swept)
        let scene = DiscoverScene(feed: nil, status: status, actions: actions, api: nil,
                                  lifecycle: lifecycle, routing: routing, opener: SceneRecordingOpener())
        scene.cataloguePlayer = SpanDACCataloguePlayer(seams: lib.seams)
        scene.libraryOps = mac.client
        let queue = wireOptionB(scene)
        let center = AddConsentPromptCenter()
        scene.promptCenter = center
        let read = DiscoverScene.RowsRead(try routing.choose(.discoverFeed, musicApp: { 0 }, source: { _ in 1 }))
        return Rig(scene: scene, routing: routing, status: status, actions: actions, lib: lib, mac: mac,
                   queue: queue, center: center, read: read)
    }

    private func drain(_ actions: ActionRunner) {
        let done = DispatchSemaphore(value: 0)
        actions.enqueueQuiet { done.signal() }
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success, "ActionRunner never drained")
    }

    private func playAlbum(_ r: Rig, from index: Int = 0) {
        r.scene.playCatalogSlice(catalogIDs: rows[index...].map(\.id), containerTitle: "Kid A",
                                 trackName: rows[index].name, read: r.read,
                                 copy: discoverAlbumRequest(container: album, rows: rows, selected: index),
                                 albumTitle: "Kid A",
                                 nowRows: DiscoverScene.nowRows(Array(rows[index...]), album: "Kid A"))
        drain(r.actions)
    }

    func testEscOnThePromptAddsNothingAndPlaysNothing() throws {
        let r = try rig()
        r.lib.own(catalogueID: "801", name: "Song 1", artist: "Artist", album: "Kid A")
        let ownedBefore = r.lib.owned

        playAlbum(r)

        XCTAssertEqual(r.center.lines, [
            "'Kid A' isn't in your library.",
            "  [A]   Add 3 songs (they stay) and play on Kitchen + Office   \u{00B7} 1 already yours",
            "  [Esc] Cancel",
        ])
        XCTAssertEqual(r.mac.ops("slice.libraryAdd").count, 0, "added before he answered")
        r.center.paint().handle(.escape)
        drain(r.actions)

        XCTAssertEqual(r.lib.owned, ownedBefore, "library counts changed")
        XCTAssertEqual(r.mac.ops("slice.libraryAdd").count, 0)
        XCTAssertEqual(r.queue.plays.count, 0)
        XCTAssertEqual(r.status.current()?.text, addConsentCancelledLine)
    }

    func testAOnThePromptAddsOnlyTheAbsentSongsAndQueuesTheAlbumByIdentity() throws {
        let r = try rig()
        let owned = r.lib.own(catalogueID: "802", name: "Song 2", artist: "Artist", album: "Kid A")

        playAlbum(r)
        r.center.paint().handle(.char("A"))
        drain(r.actions)

        XCTAssertEqual(r.mac.ops("slice.libraryAdd").map { $0["ids"] as? [String] ?? [] }, [["801", "803", "804"]])
        let pids = rows.map { r.lib.owned[$0.id]! }
        XCTAssertEqual(pids[1], owned)
        XCTAssertEqual(r.queue.hexes, [pids], "every song, in the album's order, by identity")
        XCTAssertEqual(r.queue.plays.first?.songs.map(\.title), rows.map(\.name))
        XCTAssertEqual(r.queue.labels, ["Kid A"])
        XCTAssertEqual(r.status.current()?.text, "Playing Kid A")
        XCTAssertEqual(r.mac.ops("slice.libraryEnsurePlaylist").count, 0)
        XCTAssertEqual(r.lib.allSeeded, [], "a temporary playlist was built")
        XCTAssertEqual(try r.scene.pendingAdds?.load(), [])
    }

    func testOnTheMacRouteThePromptSaysLosslessAndTheRoutePlays() throws {
        let r = try rig(route: true)
        var routed: [[String]] = []
        var seams = r.lib.seams
        seams.route = MacRouteSongPlay(isOn: { true }, play: { _, ids in routed.append(ids); return true })
        r.scene.cataloguePlayer = SpanDACCataloguePlayer(seams: seams)

        playAlbum(r, from: 2)

        XCTAssertEqual(r.center.lines?[1],
                       "  [A]   Add 2 songs (they stay) and play lossless on SSL 2+")
        r.center.paint().handle(.char("a"))
        drain(r.actions)

        XCTAssertEqual(routed, [["803", "804"].map { r.lib.owned[$0]! }])
        XCTAssertEqual(r.queue.plays.count, 0, "the app queue was used on the route")
    }

    func testAnOwnedAlbumPlaysWithNoPromptAndNoAdd() throws {
        let r = try rig()
        for row in rows { r.lib.own(catalogueID: row.id, name: row.name, artist: "Artist", album: "Kid A") }

        playAlbum(r)

        XCTAssertFalse(r.center.isShowing, "an owned album asked")
        XCTAssertEqual(r.mac.ops("slice.libraryAdd").count, 0)
        XCTAssertEqual(r.queue.hexes, [rows.map { r.lib.owned[$0.id]! }])
        XCTAssertEqual(r.lib.batchVerifyReads, 1, "one read verified the whole album")
        XCTAssertEqual(r.status.current()?.text, "Playing Kid A")
    }

    func testNothingProvableOffersOnlyEscAndAddsNothing() throws {
        let r = try rig()
        r.mac.offersRelations = false     // an older Companion: membership can't be read

        playAlbum(r)

        XCTAssertEqual(r.center.lines?.first, "MusicTUI can't check whether 'Kid A' is in your library.   \u{00B7} 4 can't be checked")
        r.center.paint().handle(.char("a"))
        XCTAssertTrue(r.center.isShowing, "A did something on a prompt without it")
        r.center.paint().handle(.escape)
        drain(r.actions)
        XCTAssertEqual(r.mac.ops("slice.libraryAdd").count, 0)
        XCTAssertEqual(r.queue.plays.count, 0)
    }

    func testAPartialArrivalAsksAndCheckAgainPlaysOnceTheyArriveWithNoSecondAdd() throws {
        let r = try rig()
        r.lib.aliasVisible = false          // the add lands, but Companion can't see it yet

        playAlbum(r)
        r.center.paint().handle(.char("a"))
        drain(r.actions)

        XCTAssertEqual(r.center.lines?.first, "'Kid A': 0 of 4 songs are in your library so far.")
        XCTAssertEqual(r.queue.plays.count, 0, "a partial album played without asking")
        r.lib.aliasVisible = true
        r.center.paint().handle(.char("c"))
        drain(r.actions)

        XCTAssertEqual(r.mac.ops("slice.libraryAdd").count, 1, "Check again added again")
        XCTAssertEqual(r.queue.hexes, [rows.map { r.lib.owned[$0.id]! }])
        XCTAssertEqual(r.status.current()?.text, "Playing Kid A")
    }

    func testPlayAvailablePlaysWhatIsThereAndSaysSo() throws {
        let r = try rig()
        r.lib.own(catalogueID: "801", name: "Song 1", artist: "Artist", album: "Kid A")
        r.lib.aliasVisible = true
        // 802..804 are added but never appear (Apple dropped them).
        r.lib.catalogue["802"] = nil; r.lib.catalogue["803"] = nil; r.lib.catalogue["804"] = nil

        playAlbum(r)
        r.center.paint().handle(.char("a"))
        drain(r.actions)
        XCTAssertEqual(r.center.lines?[1], "  [Enter] Play available (1/4)")
        r.center.paint().handle(.enter)
        drain(r.actions)

        XCTAssertEqual(r.queue.hexes, [[r.lib.owned["801"]!]])
        XCTAssertEqual(r.status.current()?.text, "Playing Kid A (1 of 4 songs)")
    }

    func testALaterRequestReconcilesAnEarlierAddReadOnlyWithNoPrompt() throws {
        let r = try rig()
        // An earlier add of 803 and 804 may have been sent (the record says
        // so; the crash came before its reply), and nothing has landed yet.
        try r.scene.pendingAdds?.update { $0.append(PendingLibraryAdd(
            txn: "earlier", title: "Kid A", storefront: nil, account: nil, destination: "library",
            orderedIDs: ["803", "804"], preexisting: [], authorized: ["803", "804"],
            batches: [PendingLibraryAddBatch(ids: ["803", "804"], outcome: .sending)], songs: [:])) }

        playAlbum(r, from: 2)

        XCTAssertEqual(r.center.lines?.first, "'Kid A': 0 of 2 songs are in your library so far.",
                       "no consent prompt: there is nothing new to add")
        XCTAssertEqual(r.mac.ops("slice.libraryAdd").count, 0, "re-added a submitted song")
        for id in ["803", "804"] { r.lib.own(catalogueID: id, name: id, artist: "Artist", album: "Kid A") }
        r.center.paint().handle(.char("c"))
        drain(r.actions)

        XCTAssertEqual(r.mac.ops("slice.libraryAdd").count, 0, "re-added a submitted song")
        XCTAssertEqual(r.queue.hexes, [["803", "804"].map { r.lib.owned[$0]! }])
        XCTAssertEqual(try r.scene.pendingAdds?.load(), [], "the record is done")
    }
}

// MARK: - Phase 2: [Enter], listen on this Mac without adding (§2.3)

extension AddConsentPromptTests {
    /// The rig, with Companion advertising `output.listen_mac` (or not) and a
    /// listening session over a fake Companion engine.
    private func listenRig(offered: Bool) throws -> (Rig, ListenRig, ListenSessionController) {
        let r = try rig()
        if offered { r.mac.extraCapabilities = [listenMacCapability] }
        let listenRig = ListenRig()
        let listen = listenRig.controller()
        r.scene.listenSession = listen
        return (r, listenRig, listen)
    }

    func testEnterIsOfferedOnlyWhenCompanionAdvertisesListeningOnThisMac() throws {
        let (without, _, _) = try listenRig(offered: false)
        playAlbum(without)
        XCTAssertEqual(without.center.lines, [
            "'Kid A' isn't in your library.",
            "  [A]   Add 4 songs (they stay) and play on Kitchen + Office",
            "  [Esc] Cancel",
        ], "Phase 1's dialog, unchanged")
        without.center.paint().handle(.enter)
        XCTAssertTrue(without.center.isShowing, "Enter answers nothing when it is not offered")

        // Not offered because the licence does not admit it: hidden too.
        let (unlicensed, _, _) = try listenRig(offered: false)
        unlicensed.mac.extraCapabilities = []
        playAlbum(unlicensed)
        XCTAssertFalse(unlicensed.center.lines?.joined().contains("[Enter]") ?? true)

        let (with, _, _) = try listenRig(offered: true)
        playAlbum(with)
        XCTAssertEqual(with.center.lines, [
            "'Kid A' isn't in your library.",
            "  [Enter] Listen on this Mac without adding   \u{00B7} AAC \u{00B7} pauses AirPlay / DAC rate-switch",
            "  [A]     Add 4 songs (they stay) and play on Kitchen + Office",
            "  [Esc]   Cancel",
        ])
    }

    func testEnterListensWithoutAddingAndPlaysNothingOnMusicTUI() throws {
        let (r, l, listen) = try listenRig(offered: true)
        let ownedBefore = r.lib.owned
        playAlbum(r)
        r.center.paint().handle(.enter)
        drain(r.actions)

        XCTAssertFalse(r.center.isShowing)
        XCTAssertEqual(r.mac.ops("slice.libraryAdd").count, 0, "nothing was added")
        XCTAssertEqual(r.lib.owned, ownedBefore, "library unchanged")
        XCTAssertEqual(r.queue.plays.count, 0, "MusicTUI played nothing")
        XCTAssertEqual(l.companion.requests.last?["ids"] as? [String], rows.map(\.id))
        XCTAssertEqual(l.record?.phase, .active)
        XCTAssertEqual(l.record?.title, "Kid A")
        XCTAssertEqual(r.status.current()?.text,
                       "Listening on this Mac without adding · AAC 44.1 observed · Library unchanged · [o] Back to Kitchen + Office")

        // S1: while it holds, a Discover play refuses: no prompt, no add, no
        // MusicTUI play, nothing sent to Companion.
        let sent = l.companion.requests.count
        playAlbum(r, from: 2)
        XCTAssertFalse(r.center.isShowing)
        XCTAssertEqual(l.companion.requests.count, sent)
        XCTAssertEqual(r.mac.ops("slice.libraryAdd").count, 0)
        XCTAssertEqual(r.queue.plays.count, 0)
        XCTAssertEqual(r.status.current()?.text, listenOutputTabRefusal)
        _ = listen
    }

    /// C-B3 / G-B3: the session fence is captured at the KEYPRESS and carried
    /// through the delayed work: a session that came and went before the
    /// work ran refuses it.
    func testADelayedDiscoverPlayWhoseSessionFenceMovedPlaysNothing() throws {
        let (r, l, _) = try listenRig(offered: true)
        let gate = DispatchSemaphore(value: 0)
        r.actions.enqueueQuiet { gate.wait() }      // the action queue is busy
        r.scene.playCatalogSlice(catalogIDs: rows.map(\.id), containerTitle: "Kid A", trackName: rows[0].name,
                                 read: r.read, copy: discoverAlbumRequest(container: album, rows: rows, selected: 0),
                                 albumTitle: "Kid A", nowRows: DiscoverScene.nowRows(rows, album: "Kid A"))
        let cli = l.controller("cli 9")
        try cli.start(ids: ["999"], title: "Elsewhere")
        try cli.returnToSavedOutput()
        gate.signal()
        drain(r.actions)
        XCTAssertFalse(r.center.isShowing, "no prompt for a stale keypress")
        XCTAssertEqual(r.queue.plays.count, 0)
        XCTAssertEqual(r.status.current()?.text, listenChangedSinceLine)
    }

    /// S1 / C-B3: [A] pressed after a CLI session started is refused with the
    /// line, never turned into a Companion queue replacement.
    func testAOnThePromptAfterACLISessionStartedIsRefused() throws {
        let (r, l, _) = try listenRig(offered: true)
        playAlbum(r)
        let cli = l.controller("cli 9")
        try cli.start(ids: ["999"], title: "Elsewhere")
        let sent = l.companion.requests.count
        r.center.paint().handle(.char("a"))
        drain(r.actions)
        XCTAssertEqual(r.mac.ops("slice.libraryAdd").count, 0)
        XCTAssertEqual(l.companion.requests.count, sent)
        XCTAssertTrue(["Listening on this Mac without adding. Press o on Now or Output to go back to Kitchen + Office first.",
                       listenOutputTabRefusal].contains(r.status.current()?.text ?? ""),
                      r.status.current()?.text ?? "")
    }

    /// B1: [Enter] plays the ITEM, in its order, through the real prompt
    /// callback: owned songs, repeats and pending additions included, never
    /// the consent's narrower set of songs to add.
    func testEnterPlaysTheWholeItemInOrderWhateverItsMembership() throws {
        // Mixed ownership: 802 is his.
        do {
            let (r, l, _) = try listenRig(offered: true)
            r.lib.own(catalogueID: "802", name: "Song 2", artist: "Artist", album: "Kid A")
            playAlbum(r)
            XCTAssertTrue(r.center.lines?.contains { $0.contains("Add 3 songs") } ?? false)
            r.center.paint().handle(.enter)
            drain(r.actions)
            XCTAssertEqual(l.companion.requests.last?["ids"] as? [String], ["801", "802", "803", "804"])
            XCTAssertEqual(r.mac.ops("slice.libraryAdd").count, 0)
        }
        // Repeats: a playlist with a song twice.
        do {
            let (r, l, _) = try listenRig(offered: true)
            let ids = ["801", "802", "801"]
            r.scene.playCatalogSlice(catalogIDs: ids, containerTitle: "Mix", trackName: "Song 1", read: r.read,
                                     copy: nil, albumTitle: nil, nowRows: nil)
            drain(r.actions)
            r.center.paint().handle(.enter)
            drain(r.actions)
            XCTAssertEqual(l.companion.requests.last?["ids"] as? [String], ids)
        }
        // Pending additions (an earlier add sent 803): no consent prompt
        // asks for them, and [Enter] still plays them.
        do {
            let (r, l, _) = try listenRig(offered: true)
            try r.scene.pendingAdds?.update { $0.append(PendingLibraryAdd(
                txn: "earlier", title: "Kid A", storefront: nil, account: nil, destination: "library",
                orderedIDs: ["803"], preexisting: [], authorized: ["803"],
                batches: [PendingLibraryAddBatch(ids: ["803"], outcome: .sending)], songs: [:])) }
            playAlbum(r)
            r.center.paint().handle(.enter)
            drain(r.actions)
            XCTAssertEqual(l.companion.requests.last?["ids"] as? [String], ["801", "802", "803", "804"])
        }
        // Membership can't be checked at all: the consent request has NO ids,
        // and [Enter] still plays the item.
        do {
            let (r, l, _) = try listenRig(offered: true)
            r.mac.offersRelations = false
            playAlbum(r)
            XCTAssertTrue(r.center.lines?.contains { $0.contains("[Enter]") } ?? false)
            r.center.paint().handle(.enter)
            drain(r.actions)
            XCTAssertEqual(l.companion.requests.last?["ids"] as? [String], ["801", "802", "803", "804"])
            XCTAssertEqual(l.record?.phase, .active)
        }
    }

    /// B6: the prompt's [Enter] is bound to the session fence when it was
    /// raised. A session that started (or came and went) since refuses it.
    func testEnterIsRefusedWhenTheSessionMovedSinceThePrompt() throws {
        let (r, l, _) = try listenRig(offered: true)
        playAlbum(r)
        // Another process starts and ends a session while the prompt waits.
        let cli = l.controller("cli 9")
        try cli.start(ids: ["999"], title: "Elsewhere")
        try cli.returnToSavedOutput()
        let before = l.companion.requests.count
        r.center.paint().handle(.enter)
        drain(r.actions)
        XCTAssertEqual(l.companion.requests.count, before, "nothing was sent")
        XCTAssertEqual(r.status.current()?.text, listenChangedSinceLine)
        XCTAssertNil(l.record)
    }

    /// Gemini O2: an older Companion (no consent validation) with nothing else
    /// to offer is refused before the prompt, not after [A].
    func testAnOlderCompanionWithNothingToOfferIsRefusedBeforeThePrompt() throws {
        let r = try rig()
        r.mac.validatesConsent = false
        playAlbum(r)
        XCTAssertFalse(r.center.isShowing)
        XCTAssertEqual(r.status.current()?.text, updateCompanionToAddFromHere)
        XCTAssertEqual(r.mac.ops("slice.libraryAdd").count, 0)
    }

    func testThePromptWithEnterRendersWholeAtNarrowAndWideWidths() {
        let request = LibraryAddConsentRequest.addSongs(title: "Kid A", ids: ["1", "2", "3"], addCount: 2, alreadyOwned: 1)
        for listen in [false, true] {
            for width in [60, 80, 100, 160] {
                let center = AddConsentPromptCenter()
                center.present(AddConsentPrompt(request: request, outputName: "Kitchen + Office", lossless: false,
                                                listenOnMac: listen), fence: { nil }, onChoice: { _ in })
                let paint = center.render(frame: frame(width: width))
                XCTAssertTrue(paint.choiceWhole, "listen=\(listen) width \(width)")
                let text = paint.ansi.replacingOccurrences(of: "\u{1B}\\[[0-9;]*[A-Za-z]", with: "\n",
                                                           options: .regularExpression)
                XCTAssertEqual(text.contains("[Enter]"), listen, "width \(width)")
                XCTAssertTrue(text.contains("[A]") && text.contains("[Esc]"), "width \(width)")
                if listen {
                    // The words that say what it costs are never cut away.
                    XCTAssertTrue(text.contains("AirPlay") && text.contains("rate-switch"), "width \(width): \(text)")
                }
            }
        }
    }

    func testEnterAnswersOnlyAPaintedWholeChoiceAndEscStillCancels() {
        let request = LibraryAddConsentRequest.addSongs(title: "Kid A", ids: ["1"], addCount: 1)
        var answers: [AddConsentChoice] = []
        let center = AddConsentPromptCenter()
        center.present(AddConsentPrompt(request: request, outputName: "Kitchen", lossless: false, listenOnMac: true),
                       fence: { nil }, onChoice: { answers.append($0) })
        center.handle(.enter)
        XCTAssertEqual(answers, [], "unpainted: no answer")
        let small = center.render(frame: shellLayout(width: 100, height: 7, cellW: 8, cellH: 16))
        center.markPainted(small.generation!, choiceWhole: small.choiceWhole)
        XCTAssertFalse(small.choiceWhole)
        center.handle(.enter)
        XCTAssertEqual(answers, [], "a cut choice: Enter does nothing")
        center.paint()
        center.handle(.enter)
        XCTAssertEqual(answers, [.listen])

        // With nothing provably absent, [Enter] is still offered (listening adds nothing).
        let cantCheck = LibraryAddConsentRequest.addSongs(title: "X", ids: ["1"], addCount: 0, cantCheck: 1)
        XCTAssertEqual(addConsentPromptLines(AddConsentPrompt(request: cantCheck, outputName: "K", lossless: false,
                                                              listenOnMac: true)), [
            "MusicTUI can't check whether 'X' is in your library.   \u{00B7} 1 can't be checked",
            "  [Enter] Listen on this Mac without adding   \u{00B7} AAC \u{00B7} pauses AirPlay / DAC rate-switch",
            "  [Esc]   Cancel",
            addItYourselfHint,
        ])
    }
}

extension AddConsentPromptCenter {
    /// The shell's paint: render, then report the generation on screen, as
    /// the shell does after it flushes the frame. Tests answer a prompt only
    /// after this, as the person can only answer one he has seen.
    @discardableResult
    func paint(width: Int = 100) -> AddConsentPromptCenter {
        let paint = render(frame: shellLayout(width: width, height: 30, cellW: 8, cellH: 16))
        if let g = paint.generation {
            markPainted(g, choiceWhole: paint.choiceWhole)
        }
        return self
    }
}
