// The execution half of Source Mode v1's routing seam.
//
// docs/plans/2026-09-13-routing-seam-design.md, after Codex's design review of
// the same day. `routeAction` is the pure policy: WHERE an action goes. This
// makes that decision at the moment the action RUNS, against the mode held in
// memory, inside one ordering boundary shared with mode switching.
//
// **Why no shared playback protocol.** The plan this replaces had Music.app and
// the source implement one `PlaybackBackend`. Music.app's play entry points are
// not catalogue-ID shaped (Library resolves positions in library playlist 1,
// Playlists play by name and position, Discover builds containers), so a shared
// protocol either changes how Music.app plays, breaking DoD 7, or carries
// methods no Music.app caller uses. Each branch here is handed the code it
// already runs; only the choice between them is shared.
//
// **Why the route is read inside the lock (Codex B1).** The shell's
// `ActionRunner` runs closures later, on its own serial queue. A route decided
// when a key is pressed can therefore run after a mode switch commits, and a
// Music.app command would reach Music.app from Source Mode. Reading the mode
// under the same lock the switch holds makes that unrepresentable, whichever
// queue the caller is on.
//
// **Two axes (score: data route and output, C-EPOCH).** Where MusicTUI's
// music DATA comes from is a selection of its own, beside the output. The
// coordinator holds both: `mode`/`epoch` for the output, exactly as before,
// and the data selection with its own `dataEpoch`, read once at init and
// changed only by `acceptSpanDACData` and `stopUsingSpanDACData`. SpanDAC's
// licence (design section 7) overrides both in memory, never in the files:
// while the Mac's SpanDAC says it is not serving, data is open and the output
// is MusicTUI, and `dataEpoch` moves once at each flip. `choose`
// routes by the data axis and hands the DATA client (always SpanDAC on this
// Mac); `perform` routes by the sound axis and hands the OUTPUT client. Open
// data never constructs a SpanDAC client, and neither does a blocked output
// (C-REPAIR), except the one pause `stopUsingSpanDACData` may need. "An
// install that never opens Output behaves exactly as it ships" holds only
// BEFORE a person accepts SpanDAC as the data source; after that, data comes
// from SpanDAC whether or not they open Output again.
import Foundation

/// Slice 3 Part 2, D3: "choice inside the lock, round trip outside, result
/// carries an epoch." What `RoutingCoordinator.choose` hands back instead of
/// running a closure, so the caller's own read happens outside the boundary.
struct ProviderChoice<Provider> {
    let provider: Provider
    /// `RoutingCoordinator.epoch` at the moment the choice was made.
    let epoch: Int
    /// `RoutingCoordinator.mode` at the moment the choice was made.
    let mode: PlaybackMode
    /// `RoutingCoordinator.dataEpoch` at the moment the choice was made.
    let dataEpoch: Int
    /// Both selections at the moment the choice was made, so a caller can
    /// tell which data source its rows came from.
    let selection: EffectiveSelection

    /// What a read-then-play hands `perform(_:expecting:...)`.
    var stamp: (epoch: Int, dataEpoch: Int) { (epoch, dataEpoch) }
}

/// The outcome of accepting SpanDAC as the data source.
enum DataSwitchResult: Equatable {
    case alreadySelected
    case switched(to: DataProviderSelection)
}

/// The outcome of "Stop using SpanDAC for music data".
enum StopUsingSpanDACResult: Equatable {
    /// Data was MusicTUI's own and no output was blocked: nothing to do.
    case alreadyOpen
    /// Data is MusicTUI's own again, and the output is MusicTUI.
    case stopped
    /// Data is MusicTUI's own again, but the SpanDAC output could not be left
    /// (C-REPAIR: an unconfirmed pause), so it stays blocked. `why` is the
    /// switch's own sentence; the person can retry.
    case outputStillBlocked(why: String)
}

/// What a two-phase play carries from phase A to every later gate.
struct RoutingReservation: Equatable {
    let epoch: Int
    let dataEpoch: Int
    let playSerial: Int
    /// The durable listening-session fence at the reservation (B6): another
    /// process's listen start or Return moves it, which this process's epochs
    /// and play serial never see. Nil: no listening record composed.
    var listenFence: Int? = nil
}
enum RoutingReservationCheck: Equatable { case holds, sourceChanged, superseded }

final class RoutingCoordinator {

    /// The outcome of a switch that went ahead or had nothing to do. A switch
    /// that did not happen throws instead, so it cannot be mistaken for one.
    enum SwitchResult: Equatable {
        case alreadyInMode
        case switched(to: PlaybackMode)
    }

    private let store: PlaybackModeStore
    /// The Mac DAC route choice, beside this coordinator's mode file (P8).
    var macRouteStore: MacRouteStore { MacRouteStore(beside: store) }
    /// The write-ahead record of library adds on their way (Option B §1.3),
    /// beside this coordinator's mode file.
    var pendingLibraryAddsStore: PendingLibraryAddsStore { PendingLibraryAddsStore(beside: store) }
    /// The listening session's record (Option B §2.2), beside this
    /// coordinator's mode file. While it holds, every Music.app play and
    /// transport routed here is refused (`listenRefusal`): the callers redirect
    /// transport to the listen engine before they get here, and anything that
    /// did not is refused rather than reaching a paused MusicTUI. Nil (every
    /// coordinator a test builds directly) gates nothing; `live` always sets it.
    var listenStore: ListenSessionStore?
    /// Builds the client for a source-backed mode: the Mac's own SpanDAC for
    /// `.source`, the paired network link for `.networkSource`.
    private let makeSource: (PlaybackMode) -> SourceAppClient

    /// Where the DATA selection lives.
    private enum DataAxis {
        /// Production (through `live`) and every coordinator given a store:
        /// data.json, read once at init.
        case stored(DataProviderStore)
        /// A coordinator composed WITHOUT a data store, by the inits that
        /// predate the data axis. It keeps the single selection it was built
        /// with: data follows the output, so there is nothing to accept,
        /// decline or stop, and no blocked state. Production never composes
        /// one (`live` always passes a store); tests that predate the axis do.
        case followsOutput
    }
    private let dataAxis: DataAxis
    /// Builds the DATA client: always SpanDAC on this Mac, never a network
    /// SpanDAC, whatever the output is.
    private let makeDataClient: () -> SourceAppClient

    /// Starts SpanDAC on this Mac. Held so the whole process shares one
    /// starter, and with it one launch attempt.
    let macStarter: MacSpanDACStarting

    /// What the Mac's SpanDAC last said about serving, learned from the
    /// replies its wrapped clients return. Nil (every coordinator built
    /// without one, and every test that predates the licence) is today's
    /// behaviour exactly: nothing below reads it.
    let licence: SpanDACServingCache?

    /// What each iPhone/iPad SpanDAC output's own replies last said about its
    /// queue (Codex review 98, finding 5). A play-out on a network output is
    /// recorded only from this, never from the Mac's queue. Nil grants no
    /// network play-out.
    private let outputQueues: SpanDACOutputQueues?

    /// The cross-process output lock (slice 3, D6), exposed read-only so the
    /// CLI can take it directly around a playback mutation. The CLI's mutation
    /// already runs inside `perform`, which holds `order` and has set the
    /// re-entry marker, so there is deliberately NO method here that enters
    /// `exclusively` on the CLI's behalf. Nil only for coordinators built
    /// directly in tests; production builds through `live`, which always
    /// passes one.
    let outputLock: OutputLock?

    /// Which surface this process IS. One per process, set at composition, so a
    /// TUI call site cannot claim to be the CLI and vice versa (ruling 12.14).
    private let surface: InvocationSurface

    /// Held for the whole of an action or a switch: the ordering boundary.
    private let order = NSLock()
    /// Guards `current` and `source` only, so reading `mode` never waits for a
    /// slow AppleScript round trip holding `order`.
    private let state = NSLock()
    private var current: PlaybackMode
    /// The client built for `current`, and the mode it was built for, so a
    /// switch between two SpanDACs never reuses the other's client.
    private var source: (mode: PlaybackMode, client: SourceAppClient)?
    /// The data client, built on first use.
    private var dataSource: SourceAppClient?
    /// The one accepted data state (`spandac_mac` AND `accepted`), in memory.
    private var accepted: Bool
    private var ceremonyState: SwitchCeremonyState
    private var reachedBoundary: (() -> Void)?

    /// The serving value this coordinator has acted on: the last one
    /// `syncLicence` took from `licence`. Nil until SpanDAC has said.
    private var actedOnServing: Bool?
    /// Design section 7, mid-song: the SpanDAC output whose queue was playing
    /// when serving ended. While set, transport keys still reach it.
    private var playOut: PlaybackMode?

    /// Slice 3 Part 2, D3. Starts at 0; incremented exactly once per
    /// COMMITTED switch (never on `alreadyInMode`, a refused switch — readiness,
    /// an unconfirmed pause, a failed queue drop, a failed save — or a
    /// foreign-process mismatch caught by `underOutputLock`). In-process only,
    /// like `mode` itself: another TUI process's switch is not seen by this
    /// one's epoch (true today).
    private var _epoch = 0

    /// C-EPOCH. Starts at 0; incremented exactly once per COMMITTED
    /// `acceptSpanDACData` or `stopUsingSpanDACData`, never by an output switch,
    /// AND exactly once per observed flip of SpanDAC's licence (ambiguity A3):
    /// serving true to false, false to true, and unknown to false. Unknown to
    /// true is not a flip, because unknown already behaves as serving. A flip
    /// changes where data comes from and where sound goes without either file
    /// changing, so a read made under the other answer is dropped like any
    /// other stale read. A repeat of the same answer moves nothing.
    private var _dataEpoch = 0

    /// How many chosen-music plays have reached a `.musicApp` or `.source`
    /// branch in this process. Starts at 0; moved only by the two-axis
    /// `perform`, after every refusal it can make before a branch.
    private var _playSerial = 0

    /// A unique key per instance. `ObjectIdentifier.hashValue` is not
    /// guaranteed unique, so it cannot name "this coordinator" (Codex, 11:47).
    private let reentryKey = "RoutingCoordinator.\(UUID().uuidString)"
    private let reentryMessage = "Internal error: a playback action started another inside itself"

    /// Reads BOTH persisted selections ONCE: mode.json for the output and
    /// data.json for the data source. From here on the in-memory values are
    /// the truth for the life of the process; only a switch changes the
    /// output, and only accept or stop changes the data. A read never writes.
    ///
    /// `dataStore` has no default: a test names its own temp file, because
    /// `HOME=` does not isolate `~/.config/music`.
    init(store: PlaybackModeStore,
         surface: InvocationSurface,
         outputLock: OutputLock? = nil,
         dataStore: DataProviderStore,
         makeSourceFor: @escaping (PlaybackMode) -> SourceAppClient,
         makeDataClient: @escaping () -> SourceAppClient,
         starter: MacSpanDACStarting,
         licence: SpanDACServingCache? = nil,
         outputQueues: SpanDACOutputQueues? = nil) {
        self.store = store
        self.surface = surface
        self.makeSource = makeSourceFor
        self.outputLock = outputLock
        self.current = store.mode()
        self.dataAxis = .stored(dataStore)
        self.makeDataClient = makeDataClient
        self.macStarter = starter
        self.licence = licence
        self.outputQueues = outputQueues
        // The ONLY accepted state is both values together (C-AXES); anything
        // else is open data, with whatever ceremony state it names.
        let read = dataStore.read()
        self.accepted = read.data == .spandacMac && read.ceremony == .accepted
        self.ceremonyState = read.ceremony
    }

    /// The composition that predates the data axis: data follows the output
    /// (see `DataAxis.followsOutput`). The data client is the Mac's own, from
    /// the same factory.
    init(store: PlaybackModeStore,
         surface: InvocationSurface,
         makeSourceFor: @escaping (PlaybackMode) -> SourceAppClient,
         outputLock: OutputLock? = nil) {
        self.store = store
        self.surface = surface
        self.makeSource = makeSourceFor
        self.outputLock = outputLock
        self.current = store.mode()
        self.dataAxis = .followsOutput
        self.makeDataClient = { makeSourceFor(.source) }
        self.macStarter = NeverStartsMacSpanDAC()
        self.licence = nil
        self.outputQueues = nil
        self.accepted = false
        self.ceremonyState = .neverShown
    }

    /// `makeSource` builds the Mac's own SpanDAC client. A SpanDAC on the
    /// network is refused as not paired: a coordinator composed this way was
    /// never given a way to reach one, and it must not guess (fail closed).
    convenience init(store: PlaybackModeStore,
                     surface: InvocationSurface,
                     makeSource: @escaping () -> SourceAppClient,
                     outputLock: OutputLock? = nil) {
        self.init(store: store, surface: surface, makeSourceFor: { mode in
            mode.networkSourceID == nil ? makeSource() : .failing(.notPaired)
        }, outputLock: outputLock)
    }

    /// The composition both processes use: the TUI once at launch with `.tui`,
    /// each CLI command once per invocation with `.cli`, so the CLI obeys the
    /// same selections the Output tab made (Codex B2) while 12.14 still tells
    /// the two surfaces apart. It always carries the output lock and data.json
    /// beside the store's mode.json, so a temp store gets a temp lock and a
    /// temp data file; the data client is SpanDAC on this Mac, started by
    /// `starter` when it is needed.
    ///
    /// **The licence (design section 7).** One `SpanDACServingCache` per
    /// process, told every reply from the Mac's two clients (the `.source`
    /// output client and the data client); a network SpanDAC's client is not
    /// wrapped for the licence; it feeds `SpanDACOutputQueues` instead, so a
    /// play-out on it is recorded from its own queue. When the stored selection
    /// involves SpanDAC and the Mac's socket file exists, one `slice.status` is
    /// read (`primeLicenceAtComposition`) on a short deadline of its own. It
    /// never starts SpanDAC: with no socket file, nothing is sent. Tests pass
    /// `licenceSocketExists: { false }` so composition never reads the real socket.
    static func live(store: PlaybackModeStore = PlaybackModeStore(), surface: InvocationSurface,
                     starter: MacSpanDACStarting = liveMacSpanDACStarter(),
                     licenceSocketExists: @escaping () -> Bool = macSocketExists) -> RoutingCoordinator {
        let licence = SpanDACServingCache(), queues = SpanDACOutputQueues()
        let routing = RoutingCoordinator(store: store, surface: surface, outputLock: OutputLock(path: store.lockPath),
                                         dataStore: DataProviderStore(beside: store),
                                         makeSourceFor: {
                                             SourceAppClient.selected(for: $0, licence: licence, outputQueues: queues)
                                         },
                                         makeDataClient: { SourceAppClient.macData(starter: starter, licence: licence) },
                                         starter: starter,
                                         licence: licence,
                                         outputQueues: queues)
        routing.listenStore = ListenSessionStore(beside: store)
        routing.primeLicenceAtComposition(
            socketExists: licenceSocketExists,
            readStatus: { _ = try SourceAppClient.macLicencePrime(observing: licence).control.status() })
        return routing
    }

    /// Whether SpanDAC on this Mac's socket file exists. A file check only:
    /// nothing is sent.
    private static func macSocketExists() -> Bool {
        FileManager.default.fileExists(atPath: SourceAppStationSearch.socketPath)
    }

    /// How long TUI composition waits for the licence read before going on
    /// without it. A wedged SpanDAC costs launch this much and no more.
    ///
    /// **The one-action residual (Codex review 100, should-fix 4).** An answer
    /// that lands inside this wait routes the first action. A healthy answer
    /// that takes LONGER leaves serving unknown when composition returns, and
    /// unknown keeps today's SpanDAC data route, so the first action may get
    /// one `unlicensed` refusal from a SpanDAC that is not serving before the
    /// background answer (or that refusal itself) moves routing to the
    /// MusicTUI output. That is accepted over a launch that waits on SpanDAC.
    /// NOT MEASURED: neither this threshold nor how long a healthy local
    /// status takes; both are to be measured at the live gate.
    static let licencePrimeLaunchWaitMilliseconds = 250

    /// The composition-time licence read (Codex review 98, finding 8). The
    /// TUI reads OFF the launch path, on a background queue, and waits for it
    /// at most `licencePrimeLaunchWaitMilliseconds`, so a wedged SpanDAC cannot
    /// stall composition. Until the read lands, serving is unknown, which
    /// routes exactly as today except that an iPhone/iPad output, which needs
    /// a positive read, is refused (fail closed); when it lands, routing
    /// follows it. A CLI command reads synchronously, because its one action
    /// needs the answer; `live` bounds that read with
    /// `licencePrimeTimeoutSeconds`. `done` runs once the read has finished or
    /// was skipped, on whichever thread did it.
    func primeLicenceAtComposition(socketExists: @escaping () -> Bool,
                                   readStatus: @escaping () throws -> Void,
                                   done: (() -> Void)? = nil) {
        guard surface == .tui else {
            primeLicence(socketExists: socketExists, readStatus: readStatus)
            done?()
            return
        }
        let landed = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            self.primeLicence(socketExists: socketExists, readStatus: readStatus)
            landed.signal()
            done?()
        }
        _ = landed.wait(timeout: .now() + .milliseconds(Self.licencePrimeLaunchWaitMilliseconds))
    }

    /// Reads SpanDAC's licence once, at composition, when it matters: the
    /// stored output is a SpanDAC or SpanDAC data is accepted, AND
    /// `socketExists`. `readStatus` must go through a client wrapped with this
    /// coordinator's `licence` and must not start anything; its error is
    /// ignored (serving stays unknown, which is today's behaviour). Returns
    /// whether it read. A coordinator without a licence never reads.
    @discardableResult
    func primeLicence(socketExists: () -> Bool, readStatus: () throws -> Void) -> Bool {
        guard licence != nil else { return false }
        state.lock()
        let involved = current.usesSource || accepted
        state.unlock()
        guard involved, socketExists() else { return false }
        try? readStatus()
        return true
    }

    /// A client for `mode`, built by this coordinator's factory. CONSTRUCTION
    /// only, outside the ordering boundary: for a caller that reads (the Now
    /// poller, a scene's provider) and has already decided from `mode` that a
    /// source is selected. Routing an ACTION still goes through `perform`.
    func client(for mode: PlaybackMode) -> SourceAppClient {
        makeSource(mode)
    }

    var mode: PlaybackMode {
        state.lock(); defer { state.unlock() }
        return current
    }

    /// The one-time line for a stored "musictui_source", which now reads as the
    /// MusicTUI output (Mac route). Nil once it has been given, and for every
    /// other stored value. The shell posts it at launch.
    func takeLegacyMacSourceNotice() -> String? {
        store.takeLegacyMacSourceNotice()
    }

    /// Where the sound is now (Codex review 101, blocking 1): the ONE value
    /// the shell asks whenever its decision is about sound rather than about
    /// the persisted choice, which stays `mode`. A play-out's output while one
    /// is recorded (that queue is still sounding); otherwise the selection's
    /// output, which is MusicTUI for a stored SpanDAC on this Mac that is not
    /// serving; or the stored output while it is blocked, so its keys still
    /// reach the coordinator and refuse in its own sentence. It agrees with
    /// `pollTarget`, which Now's poller reads.
    var effectiveOutput: PlaybackMode {
        state.lock(); defer { state.unlock() }
        let selection = composedSelection()
        if let playOut, playOut.usesSource { return playOut }
        switch selection {
        case .consistent(_, let output): return output
        case .outputBlocked(let stored): return stored
        }
    }

    /// Slice 3 Part 2, D3. The epoch a result is stamped with when its
    /// provider was chosen; a caller compares its own stamp against this at
    /// drain time and drops a result whose epoch has moved on.
    var epoch: Int {
        state.lock(); defer { state.unlock() }
        syncLicence()
        return _epoch
    }

    /// C-EPOCH. Moves only when the data source changes: an accept, a stop, or
    /// a flip of SpanDAC's licence (see `_dataEpoch`).
    var dataEpoch: Int {
        state.lock(); defer { state.unlock() }
        syncLicence()
        return _dataEpoch
    }

    /// Both epochs, read together.
    var stamp: (epoch: Int, dataEpoch: Int) {
        state.lock(); defer { state.unlock() }
        syncLicence()
        return (_epoch, _dataEpoch)
    }

    /// Atomic snapshot of `(selection, playOut, stamp)` under `state` lock so
    /// `PlaybackPoller` never pairs one output's poll target with a later
    /// output's routing stamp across an output switch.
    func pollState() -> (selection: EffectiveSelection, playOut: PlaybackMode?, stamp: (epoch: Int, dataEpoch: Int)) {
        state.lock(); defer { state.unlock() }
        let sel = composedSelection()
        return (sel, playOut, (_epoch, _dataEpoch))
    }

    /// Design section 7, mid-song: the SpanDAC output still playing the queue
    /// it had when serving ended, or nil. While set, `.playPause`, `.next`,
    /// `.previous`, `.seek`, `.stop`, `.quiet` and `.nowStatus` reach this output's
    /// client, so a poller follows it too. While set, every action that can
    /// start or replace sound is refused (`gatePlayOut`). Cleared by a
    /// status from this output showing `stopped`/`idle` or
    /// queue phase `none`, a transport reply `unlicensed` or `nothing_loaded`,
    /// a committed output switch, or serving again.
    var playOutMode: PlaybackMode? {
        state.lock(); defer { state.unlock() }
        syncLicence()
        return playOut
    }

    /// What the two selections mean together now (C-REPAIR): a SpanDAC
    /// output with no accepted data is `outputBlocked`.
    var selection: EffectiveSelection {
        state.lock(); defer { state.unlock() }
        return composedSelection()
    }

    /// Where music data comes from now. Open while blocked.
    var data: DataProviderSelection {
        switch selection {
        case .consistent(let data, _): return data
        case .outputBlocked: return .open
        }
    }

    /// The switch screen's state, as read at init and changed since by this
    /// coordinator. A coordinator without a data store has none to show.
    var ceremony: SwitchCeremonyState {
        state.lock(); defer { state.unlock() }
        return ceremonyState
    }

    /// The DATA client: SpanDAC on this Mac. CONSTRUCTION only, outside the
    /// ordering boundary, for a caller that has already decided from
    /// `selection` that data is SpanDAC's; routing a read still goes through
    /// `choose`. Built once.
    func dataClient() -> SourceAppClient {
        state.lock()
        let cached = dataSource
        state.unlock()
        if let cached { return cached }
        let made = makeDataClient()
        state.lock(); dataSource = made; state.unlock()
        return made
    }

    /// What a play that wants to prepare (ask a SpanDAC something) before it
    /// reaches `perform` can tell about its output, WITHOUT constructing a client.
    enum PlayOutputKind: Equatable {
        /// The stamp taken at the keypress no longer holds: a switch has
        /// committed, and `perform` will refuse with `sourceChangedNothingPlayed`.
        case stale
        /// The output is the Mac's own SpanDAC (the local Unix-socket carrier), the
        /// only one that advertises `play.library` and serves `slice.listRev`.
        case localMac
        /// Any other output: a SpanDAC on the network, or MusicTUI's own (the
        /// hand-off). Plays go the legacy way.
        case legacyOutput
    }

    /// Which of the three the output is NOW, for a play stamped at the keypress.
    /// Inside the ordering boundary for an instant, and no client is built.
    func playOutputKind(expecting stamp: (epoch: Int, dataEpoch: Int)) -> PlayOutputKind {
        (try? exclusively { () -> PlayOutputKind in
            guard stamp == self.stamp else { return .stale }
            return mode == .source ? .localMac : .legacyOutput
        }) ?? .stale
    }

    /// The selected SpanDAC output's client, the one `perform` hands a `.source`
    /// branch, for a caller that wants to ASK it something (its capabilities)
    /// before it plays. CONSTRUCTION only, taken inside the ordering boundary for
    /// as long as it takes to pick the cached client and not while anything is
    /// asked of it. Nil when the output is not a SpanDAC, or when `stamp` no
    /// longer holds (a switch has committed since the keypress, so the play
    /// will refuse and no output client should be built for it).
    func outputSourceClient(expecting stamp: (epoch: Int, dataEpoch: Int)) -> SourceAppClient? {
        try? exclusively { () -> SourceAppClient? in
            guard stamp == self.stamp, mode.usesSource else { return nil }
            return sourceClient()
        }
    }

    /// Runs exactly one branch for `action`, chosen now rather than when it was
    /// requested.
    ///
    /// A refusal throws `ActionError` carrying the matrix's reason: the shell's
    /// `ActionRunner` shows `message` on the footer, and a CLI command that lets
    /// it escape prints the same words, because `ActionError` is a
    /// `LocalizedError` (`RoutingCoordinatorTests` pins both). Unsupported is
    /// stated, never a silent no-op. The source client is built only when a
    /// `.source` branch runs, which is what keeps Music.app mode from ever
    /// constructing one (DoD 7).
    ///
    /// **Branches must not wait synchronously on work that calls back into this
    /// coordinator from another thread.** The same-thread reentrancy guard below
    /// cannot see that, and it would deadlock.
    ///
    /// The call sites that predate the data axis use this form. Their
    /// `musicApp` body is the SHIPPED one, so it runs only where the matrix
    /// names the shipped path: a SpanDAC row on the MusicTUI output, which
    /// needs the path its origin names, refuses here.
    ///
    /// `expecting`: the stamp taken at the keypress, for a body that waits its
    /// turn on the action queue. If either epoch moved, nothing runs and it
    /// throws `sourceChangedNothingPlayed`, as the form below does.
    func perform(_ action: MusicTUIAction,
                 expecting: (epoch: Int, dataEpoch: Int)? = nil,
                 musicApp: () throws -> Void,
                 source: (SourceAppClient) throws -> Void,
                 unaffected: () throws -> Void) throws {
        try route(action, expecting: expecting, expectingPlaySerial: nil, origin: nil,
                  shippedOnly: true, claim: nil,
                  musicApp: { _ in try musicApp() },
                  source: source, unaffected: unaffected)
    }

    /// Runs exactly one branch for `action`, routed on both axes now.
    ///
    /// - `expecting`: the stamp the caller's READ was made under. Checked
    ///   inside the boundary before any branch runs: if either epoch moved,
    ///   nothing runs and it throws `sourceChangedNothingPlayed`. Nil only for
    ///   an action with no earlier read.
    /// - `origin`: where the row being played came from. It picks the
    ///   MusicTUI-output path with SpanDAC data (library to `.handoff`,
    ///   catalogue to `.add`, a Discover container to `.addContainer`), and
    ///   refuses a row whose data source has changed since it was read.
    /// - `.musicApp` runs `musicApp` with the path to take; the caller supplies
    ///   every body. `.source` runs `source` with the OUTPUT client, except a
    ///   pure read, which gets the DATA client (SpanDAC on this Mac): a read
    ///   has no output. Nothing falls back on either axis.
    /// A play started from Discover's catalogue search routes exactly as any
    /// other Discover play (Anthony's D4, 2026-12-20, lifting his ruling of
    /// 2026-11-03 17:40 that kept search plays on the Companion output): on a
    /// MusicTUI output with Companion's data it takes the catalogue `.add` or
    /// `.addContainer` path on AirPlay, plain Mac and the Mac DAC route alike,
    /// where membership, the planner and the [A]/[Esc] prompt decide. The
    /// coordinator no longer needs to know a play came from search.
    /// - `expectingPlaySerial`: the play serial the caller's card was made
    ///   under. Checked with the two epochs, inside the same boundary and
    ///   before any branch: if another chosen-music play has been admitted
    ///   since, nothing runs and it throws `anotherPlayAdmittedNothingPlayed`.
    ///   Nil for a caller with no card to keep honest.
    ///
    /// - `claim`: the caller's last word, asked inside the same boundary right
    ///   after the stamp and serial checks and before anything is admitted.
    ///   It throws to refuse (nothing runs, the serial does not move); once it
    ///   returns, the play is the caller's to have started and the caller may
    ///   treat it as admitted. The DJ uses it to keep a play that waited on the
    ///   action queue from starting after the person left Now.
    func perform(_ action: MusicTUIAction,
                 expecting: (epoch: Int, dataEpoch: Int)?,
                 expectingPlaySerial: Int? = nil,
                 origin: PlayOrigin? = nil,
                 claim: (() throws -> Void)? = nil,
                 musicApp: (MusicTUIPlayPath) throws -> Void,
                 source: (SourceAppClient) throws -> Void,
                 unaffected: () throws -> Void) throws {
        try route(action, expecting: expecting, expectingPlaySerial: expectingPlaySerial, origin: origin,
                  shippedOnly: false, claim: claim,
                  musicApp: musicApp, source: source, unaffected: unaffected)
    }

    /// Both forms of `perform`. `shippedOnly` is the form whose `musicApp` body
    /// is the shipped one: any other path refuses before the body runs.
    ///
    /// The play serial moves only once a chosen-music play is admitted: routed,
    /// its path chosen, and its branch the next thing to run. A play refused
    /// before that made no sound and supersedes no reservation.
    private func route(_ action: MusicTUIAction,
                       expecting: (epoch: Int, dataEpoch: Int)?,
                       expectingPlaySerial: Int?,
                       origin: PlayOrigin?,
                       shippedOnly: Bool,
                       claim: (() throws -> Void)?,
                       musicApp: (MusicTUIPlayPath) throws -> Void,
                       source: (SourceAppClient) throws -> Void,
                       unaffected: () throws -> Void) throws {
        try exclusively {
            let settled = settledState()
            if let expecting, expecting != settled.stamp {
                throw ActionError(message: sourceChangedNothingPlayed)
            }
            // The serial moves only in `admitAPlay` below, inside this same
            // boundary, so the check and the admission cannot be split.
            if let expectingPlaySerial, expectingPlaySerial != playSerial {
                throw ActionError(message: anotherPlayAdmittedNothingPlayed)
            }
            try claim?()
            if action.heldByListenSession, let why = listenRefusal() { throw ActionError(message: why) }
            if let target = settled.playOut,
               try gatePlayOut(target, action: action, settled: settled, source: source) { return }
            let now = settled.selection
            let routed = routeAction(action, selection: now, from: surface)
            if case .refused(let why) = routed.sound { throw ActionError(message: licensed(why, settled)) }
            try refuseAStaleOrigin(origin, for: action, in: now)
            // No play-out is recorded here (the gate above refused every
            // sound-starting action over one), so an admitted play replaces
            // nothing: it only moves the serial.
            func admitAPlay() {
                guard action.playsChosenMusic else { return }
                state.lock(); _playSerial += 1; state.unlock()
            }
            switch routed.sound {
            case .unaffected:
                try unaffected()
            case .source:
                let reads = action.readsMusicData && routed.data == .spandacMac
                if !reads, settled.networkUnproven { throw ActionError(message: iPhoneIPadNeedsLicensedMac) }
                let client = reads ? dataClient() : sourceClient()
                admitAPlay()
                try source(client)
            case .musicApp:
                // A play from the catalogue search takes the same path as any
                // Discover play (D4, 2026-12-20, lifting the 2026-11-03
                // ruling): membership, the planner and the [A]/[Esc] prompt,
                // then a play by identity, on every MusicTUI output.
                //
                // The DJ's artist mix: SpanDAC output only, refused before its
                // path and before any body runs.
                if origin == .djArtistMix, action.playsChosenMusic { throw ActionError(message: djArtistMixSpanDACOnly) }
                let path = try musicTUIPath(for: action, origin: origin, in: now)
                if shippedOnly, path != .shipped { throw ActionError(message: pickASpanDACOutput) }
                admitAPlay()
                try musicApp(path)
            case .refused(let why):
                throw ActionError(message: licensed(why, settled))
            }
        }
    }

    /// Chooses a provider for `action`, reading mode and epoch together with
    /// the routing decision under the same ordering boundary `perform` uses —
    /// so a switch cannot land between "which provider" and "what epoch this
    /// is". A refused route throws exactly as `perform`'s does.
    ///
    /// **`musicApp` and `source` must only CONSTRUCT a provider.** They run
    /// INSIDE the boundary, so they must be cheap and synchronous, never the
    /// round trip itself: the whole point of returning a `ProviderChoice`
    /// rather than running a closure is that the caller's own read (a socket
    /// round trip, in Radio and Discover) happens on its own thread AFTER this
    /// returns, so it can never hold the switch transaction open (a slow read
    /// must not delay a switch).
    ///
    /// **Routed by the DATA axis.** Open data builds the `musicApp` provider
    /// (MusicTUI's own data); SpanDAC data hands `source` the DATA client,
    /// SpanDAC on this Mac, never a network SpanDAC. An action that reads no
    /// data keeps its sound route, as before. The choice carries both epochs.
    func choose<Provider>(_ action: MusicTUIAction,
                          musicApp: () throws -> Provider,
                          source: (SourceAppClient) throws -> Provider) throws -> ProviderChoice<Provider> {
        try exclusively {
            // One instant: the selection and both epochs a licence flip could
            // otherwise move between separate reads.
            let settled = settledState()
            // A provider built for an action that can start sound is not built
            // over a play-out either (the same gate as `route`; no caller
            // chooses one today).
            if let why = playOutRefusal(for: action, settled) { throw ActionError(message: why) }
            let now = settled.selection
            let routed = routeAction(action, selection: now, from: surface)
            func choice(_ provider: Provider) -> ProviderChoice<Provider> {
                ProviderChoice(provider: provider, epoch: settled.stamp.epoch, mode: settled.mode,
                               dataEpoch: settled.stamp.dataEpoch, selection: now)
            }
            switch routed.data {
            case .open:
                return choice(try musicApp())
            case .spandacMac:
                return choice(try source(dataClient()))
            case .refused(let why):
                throw ActionError(message: licensed(why, settled))
            case .none:
                switch routed.sound {
                case .musicApp:
                    return choice(try musicApp())
                case .source:
                    if settled.networkUnproven { throw ActionError(message: iPhoneIPadNeedsLicensedMac) }
                    return choice(try source(sourceClient()))
                case .unaffected:
                    throw ActionError(message: "Internal error: \(action) has no provider to choose")
                case .refused(let why):
                    throw ActionError(message: licensed(why, settled))
                }
            }
        }
    }

    // MARK: - A two-phase play (the reservation and its gate)

    /// How many chosen-music plays have reached a branch in this process. Read under `state`.
    var playSerial: Int {
        state.lock(); defer { state.unlock() }
        return _playSerial
    }

    /// Both epochs and the play serial, read together: what a library-add
    /// consent's fence binds to (`LibraryAddFence.routing`, review B3), so a
    /// newer play on the SAME output supersedes a yes as a switch does.
    var consentStamp: (epoch: Int, dataEpoch: Int, playSerial: Int) {
        state.lock(); defer { state.unlock() }
        return (_epoch, _dataEpoch, _playSerial)
    }

    // MARK: - The rows the current SpanDAC play sent

    /// The rows the last SpanDAC collection play sent, in the order sent, the
    /// play serial it ran under, and the `queue_token` its reply carried (nil
    /// from a SpanDAC that predates it). Guarded by `state`.
    private var _spanDACSent: (serial: Int, rows: [MusicRow], token: String?, listRev: String?, sentOrderUnreliable: Bool,
                               catalogue: Bool)?

    /// Records the rows a SpanDAC play just sent, in exactly the order their ids
    /// went on the wire: SpanDAC's status `row` / `next_rows` index this list.
    /// For a `slice.playLibrary` play they are the container's rows as the
    /// client listed them (possibly none, when the client had not read them).
    /// Called from inside the play's `.source` branch, after the play
    /// succeeded, so it is tied to the serial that play was admitted under.
    ///
    /// `token` is the play reply's `queue_token`: the rows are trusted only
    /// while `slice.status` echoes it (`spanDACQueueWindow`), so another
    /// process replacing the queue cannot make them describe the wrong songs.
    ///
    /// `listRev` is the `list_rev` of the read those rows came from, kept with
    /// them. `sentOrderUnreliable` is true when the sent order cannot stand in for the
    /// queue: a `slice.playLibrary` that SpanDAC shuffled itself (the rows are in
    /// container order, not play order), or a play from which SpanDAC left songs out
    /// that its status does not name. A status without `next_rows` then has no Up
    /// Next list to offer.
    ///
    /// Returns the play serial the record is tied to, for a caller that fills the
    /// rows in later (`fillSpanDACPlayRows`).
    ///
    /// `catalogue` is true for a play queued by catalogue id (the DJ's artist
    /// mix): SpanDAC sends no `row` for such a queue, and a catalogue queue
    /// cannot hold two songs with one title, so the playing song is placed by
    /// its exact title (`spanDACQueueWindow`).
    @discardableResult
    func recordSpanDACPlay(_ rows: [MusicRow], token: String? = nil, listRev: String? = nil,
                           sentOrderUnreliable: Bool = false, catalogue: Bool = false) -> Int {
        state.lock(); defer { state.unlock() }
        _spanDACSent = (_playSerial, rows, token, listRev, sentOrderUnreliable, catalogue)
        return _playSerial
    }

    /// The one worker that reads the rows of whole plays for Up Next, one at a time
    /// (`fillUpNextRowsInBackground`).
    let upNextFills = UpNextFillWorker()

    /// Whether the play recorded under `serial` is still the current one, still has
    /// no rows, and still carries `token`: a fill's read is worth sending only then.
    func spanDACPlayNeedsRows(serial: Int, token: String?) -> Bool {
        state.lock(); defer { state.unlock() }
        guard let sent = _spanDACSent else { return false }
        return sent.serial == serial && serial == _playSerial && sent.rows.isEmpty && sent.token == token
    }

    /// Fills in the rows of a whole play that recorded none (the client had not
    /// cached the container, so `slice.playLibrary` went by id and `list_rev`),
    /// after they were read in the background. Records them ONLY IF the play
    /// recorded under `serial` is still the current one, still has no rows, still
    /// carries `token`, and `listRev` (the revision the read came with) is the
    /// one the play was sent with: rows of another revision index another list.
    /// A later play, or a read that lost any of these, changes nothing. Returns
    /// whether the rows were kept.
    @discardableResult
    func fillSpanDACPlayRows(_ rows: [MusicRow], listRev: String?, serial: Int, token: String?) -> Bool {
        state.lock(); defer { state.unlock() }
        guard !rows.isEmpty, let listRev, let sent = _spanDACSent,
              sent.serial == serial, serial == _playSerial,
              sent.rows.isEmpty, sent.token == token, sent.listRev == listRev else { return false }
        _spanDACSent = (sent.serial, rows, sent.token, sent.listRev, sent.sentOrderUnreliable, sent.catalogue)
        return true
    }

    /// The rows the CURRENT play sent, or nil. Any later chosen-music play in
    /// this process (a station, a Discover track, a Music.app play) moves the
    /// serial, and the list stops answering, so a status `row` can never be
    /// read against an older play's list.
    func spanDACPlayedRows() -> [MusicRow]? {
        spanDACPlay()?.rows
    }

    /// The current play's rows with the token its reply carried, the
    /// `list_rev` they were read under, and whether the sent order is unreliable (`sentOrderUnreliable`).
    func spanDACPlay() -> (rows: [MusicRow], token: String?, listRev: String?, sentOrderUnreliable: Bool, catalogue: Bool)? {
        state.lock(); defer { state.unlock() }
        guard let sent = _spanDACSent, sent.serial == _playSerial else { return nil }
        return (sent.rows, sent.token, sent.listRev, sent.sentOrderUnreliable, sent.catalogue)
    }

    /// PHASE A. Valid only on a thread that is inside one of this coordinator's
    /// `perform` branches (the re-entry marker is set on it); anywhere else it
    /// throws the same internal error a re-entry throws. Requires
    /// `.consistent(data: .spandacMac, output: .musicApp)`, else throws
    /// `ActionError(sourceChangedNothingPlayed)`. Returns both epochs and the
    /// play serial this branch is running under. Takes only `state`.
    ///
    /// The three values are one consistent instant because the caller's thread
    /// holds `order`: no switch, accept, stop or other play can run until its
    /// branch returns.
    func reservationForThisBranch() throws -> RoutingReservation {
        guard Thread.current.threadDictionary[reentryKey] != nil else {
            throw ActionError(message: reentryMessage)
        }
        state.lock(); defer { state.unlock() }
        guard case .consistent(.spandacMac, .musicApp) = composedSelection() else {
            throw ActionError(message: sourceChangedNothingPlayed)
        }
        return RoutingReservation(epoch: _epoch, dataEpoch: _dataEpoch, playSerial: _playSerial,
                                  listenFence: listenStore?.read().fence)
    }

    /// Whether `reservation` still holds, read without entering the ordering
    /// boundary (only `state`): for work running OUTSIDE it (the library reads,
    /// the add and the wait, review I1) to stop early. The same answers as
    /// `whileReserved`, in the same order; only `whileReserved` may act on it.
    func reservationCheck(_ reservation: RoutingReservation) -> RoutingReservationCheck {
        state.lock(); defer { state.unlock() }
        guard case .consistent(.spandacMac, .musicApp) = composedSelection(),
              (_epoch, _dataEpoch) == (reservation.epoch, reservation.dataEpoch) else { return .sourceChanged }
        guard _playSerial == reservation.playSerial else { return .superseded }
        // A listening session started, or came and went, since: it speaks
        // for itself, and this play says nothing.
        return listenFenceHolds(reservation) ? .holds : .superseded
    }

    /// Whether no listening session holds and the durable session fence is
    /// still the reservation's (B6).
    private func listenFenceHolds(_ reservation: RoutingReservation) -> Bool {
        guard let listenStore else { return true }
        let read = listenStore.read()
        return !read.holds && read.fence == reservation.listenFence
    }

    /// PHASE B's gate. Enters the ordering boundary with the same re-entry
    /// guard as `perform`, and runs `body` ONLY IF MusicTUI still has SpanDAC
    /// data on its own output, both epochs equal the reservation's, and no
    /// other chosen-music play has reached a branch since. Checks in that
    /// order: `.sourceChanged` first, then `.superseded`. `body` ran only for
    /// `.holds`. Throws only the re-entry error, or what `body` throws.
    ///
    /// It takes the cross-process output lock only with `holdingOutputLock`
    /// (below); otherwise, as before, only a switch does.
    ///
    /// B6: the durable listening-session fence is checked too (another
    /// process's listen start or Return supersedes the reservation). With
    /// `holdingOutputLock`, the check and `body` run under the output lock, so
    /// no listen start can come between them; a body that takes the lock
    /// itself (the Mac DAC route's transition, whose M3 checks the record
    /// under it) passes false.
    func whileReserved(_ reservation: RoutingReservation, holdingOutputLock: Bool = false,
                       _ body: () throws -> Void) throws -> RoutingReservationCheck {
        try exclusively {
            state.lock()
            let now = composedSelection()
            let epochs = (_epoch, _dataEpoch)
            let serial = _playSerial
            state.unlock()
            guard case .consistent(.spandacMac, .musicApp) = now,
                  epochs == (reservation.epoch, reservation.dataEpoch) else { return .sourceChanged }
            guard serial == reservation.playSerial else { return .superseded }
            guard listenFenceHolds(reservation) else { return .superseded }
            guard holdingOutputLock, listenStore != nil, let outputLock else {
                try body()
                return .holds
            }
            do {
                return try outputLock.withLock {
                    guard listenFenceHolds(reservation) else { return .superseded }
                    try body()
                    return .holds
                }
            } catch let error as OutputLockError {
                throw ActionError(message: error.message(for: surface))
            }
        }
    }

    // MARK: - The data source (C-EPOCH, C-CEREMONY, C-REPAIR)

    /// Makes SpanDAC on this Mac MusicTUI's data source: the switch screen's
    /// Enter. Inside the ordering boundary and the output lock, like a switch.
    ///
    /// Refuses unless SpanDAC on this Mac is ready (`readiness` is read HERE,
    /// inside the boundary). A save that fails changes nothing. On commit,
    /// `dataEpoch` moves once and the output is untouched: a blocked stored
    /// SpanDAC output becomes live.
    @discardableResult
    func acceptSpanDACData(readiness: () -> SourceReadiness) throws -> DataSwitchResult {
        try exclusively { try underOutputLock {
            // Gemini O1: not while listening on this Mac.
            if listenRefusal() != nil { throw ActionError(message: listenOutputTabRefusal) }
            let store = try dataStore()
            if accepted { return .alreadySelected }
            let ready = readiness()
            // CHOSEN wording, like the switch's own.
            guard ready == .ready else {
                throw ActionError(message: macCompanionNotReadyMessage(ready, then: "MusicTUI is still using its own music data."))
            }
            guard store.accept() else {
                throw ActionError(message: "Couldn't save the switch to \(companionName); MusicTUI is still using its own music data.")
            }
            state.lock(); accepted = true; ceremonyState = .accepted; _dataEpoch += 1; state.unlock()
            return .switched(to: .spandacMac)
        } }
    }

    /// The switch screen's Esc: records that the person said not now. Data
    /// stays open; `dataEpoch` does not move, because nothing was switched.
    func declineSpanDACData() throws {
        try exclusively {
            let store = try dataStore()
            guard !accepted else { return }
            guard store.decline() else {
                throw ActionError(message: "Couldn't save your answer; MusicTUI may ask again.")
            }
            state.lock(); ceremonyState = .declined; state.unlock()
        }
    }

    /// "Stop using SpanDAC for music data" (Anthony, 12:19): only a person's
    /// answer calls this. Nothing switches by itself.
    ///
    /// If the output is a SpanDAC (live, or blocked), the normal switch to
    /// MusicTUI runs first, through the same transaction as `switchMode`, with
    /// data still as it was: the outgoing SpanDAC is paused and its queue
    /// dropped. `pauseOutgoing` follows `switchMode`'s evidence rule: a
    /// reported paused, stopped or idle status, or independently established
    /// absence (for SpanDAC on this Mac: not running per LaunchServices AND no
    /// socket). That pause is the one SpanDAC client C-REPAIR allows before
    /// data is accepted, because it can only silence.
    ///
    /// Then data returns to open (`stopUsingSpanDAC()`, ceremony declined) and
    /// `dataEpoch` moves once. If the output could not be switched, data still
    /// returns to open and the output stays blocked; the result says why and
    /// the person can retry.
    ///
    /// `asksFirst`, read only after the output could not be left: true throws
    /// that refusal before anything else changes, because the caller is going
    /// to ask the person about the output first.
    @discardableResult
    func stopUsingSpanDACData(pauseOutgoing: (PlaybackMode) throws -> Bool,
                              dropQueue: (PlaybackMode) throws -> Void,
                              asksFirst: () -> Bool = { false }) throws -> StopUsingSpanDACResult {
        try exclusively { try underOutputLock {
            if listenRefusal() != nil { throw ActionError(message: listenOutputTabRefusal) }
            let store = try dataStore()
            let outgoing = mode
            guard accepted || outgoing.usesSource else { return .alreadyOpen }

            var outputProblem: String?
            var outputMoved = false
            if outgoing.usesSource {
                do {
                    _ = try commitOutputSwitch(to: .musicApp, readiness: { .ready },
                                               pauseOutgoing: pauseOutgoing, dropQueue: dropQueue)
                    outputMoved = true
                } catch let error as ActionError {
                    if asksFirst() { throw error }
                    outputProblem = error.message
                }
            }

            guard store.stopUsingSpanDAC() else {
                // CHOSEN wording: say what did change.
                var why = "Couldn't save the change of music source"
                if outputMoved { why += "; Output is now \(name(.musicApp))" }
                why += accepted ? ", still using \(companionName) for music data." : "."
                if let outputProblem { why += " \(outputProblem)." }
                throw ActionError(message: why)
            }
            state.lock(); accepted = false; ceremonyState = .declined; _dataEpoch += 1; state.unlock()
            if let outputProblem { return .outputStillBlocked(why: outputProblem) }
            return .stopped
        } }
    }

    /// Binding rule 4 and Anthony's ruling 12.3 as one ordered transaction.
    /// **Every committed switch has paused the outgoing player AND dropped its
    /// queue**; if either cannot be done, the mode does not change.
    ///
    /// 1. The incoming mode must be selectable. `readiness` is evaluated HERE,
    ///    inside the boundary, because a switch can wait behind a slow action
    ///    and a value computed at the keypress would be stale (Codex, 11:47).
    /// 2. The OUTGOING player is paused and must confirm it is not playing.
    /// 3. The outgoing queue is dropped.
    /// 4. The selection is saved, so this session and the next launch cannot
    ///    drive different players.
    /// 5. The mode commits in memory.
    ///
    /// **Why the drop precedes the save.** No order is atomic: dropping after
    /// the commit could commit a switch whose queue survived, which 12.3 does
    /// not allow. Dropping first means a failed save leaves the person in the
    /// old mode, paused, with its queue gone. That partial outcome is stated in
    /// the error, not hidden behind "still using": 12.3 requires warning and
    /// confirmation only while playback is ACTIVE, so an idle queue can be lost
    /// with no confirmation at all (Codex, 12:40). Any confirmation is the
    /// caller's, before this is called, because the coordinator cannot ask
    /// anyone anything.
    ///
    /// **Only positive evidence confirms a pause.** A source `pauseOutgoing` must
    /// return true only on a reported paused or stopped status, or on
    /// independently established process absence. `SourceAppError.notRunning`
    /// is NOT such evidence: it also covers a failed connect or write to a live
    /// app that may still be playing, and treating it as stopped could leave
    /// both players running (rule 4, DoD 8).
    ///
    /// **The whole transaction holds the output lock (slice 3, D6)**, taken
    /// after `order` and never before it, so a CLI playback change in another
    /// process cannot land between the pause and the commit. See
    /// `underOutputLock` for the waiting, revalidation and refusal rules.
    ///
    /// **The data axis (C-REPAIR).** A SpanDAC output needs accepted data:
    /// switching to one without it refuses before anything is touched. A
    /// blocked stored output is left only by accepting or by stopping using
    /// SpanDAC, never by a plain switch.
    ///
    /// **The licence (design section 7).** With a licence cache, a SpanDAC on
    /// the network is chosen only while the Mac's SpanDAC has said it is
    /// serving; unknown counts as not proven. Nothing is touched before that
    /// refusal.
    func switchMode(to target: PlaybackMode,
                    readiness: () -> SourceReadiness,
                    pauseOutgoing: (PlaybackMode) throws -> Bool,
                    dropQueue: (PlaybackMode) throws -> Void) throws -> SwitchResult {
        try exclusively { try underOutputLock {
            // A listening session holds MusicTUI: Return first, so the sound
            // comes back to the route it saved before anything else moves.
            // BEFORE the same-mode shortcut (B5): both Mac rows are `.musicApp`,
            // and an `.alreadyInMode` answer would let the Output tab go on to
            // write the Mac route.
            if listenRefusal() != nil { throw ActionError(message: listenOutputTabRefusal) }
            let outgoing = mode
            guard target != outgoing else { return .alreadyInMode }
            // The repair block is decided first; the licence refusal applies
            // only where it does not.
            if case .stored = dataAxis, !accepted {
                if outgoing.usesSource { throw ActionError(message: finishSwitchingToSpanDAC) }
                if target.usesSource { throw ActionError(message: switchMusicTUIToSpanDACFirst) }
            }
            if licence != nil, target.networkSourceID != nil, settledState().serving != true {
                throw ActionError(message: iPhoneIPadNeedsLicensedMac)
            }
            return try commitOutputSwitch(to: target, readiness: readiness,
                                          pauseOutgoing: pauseOutgoing, dropQueue: dropQueue)
        } }
    }

    // MARK: - The listening session (Option B §2.2)

    /// The sentence a Music.app play or transport meets while the listening
    /// record holds, or nil. Read from the file each time (it is small, and
    /// another process may have written it): an unreadable record holds too
    /// (fail closed), with its own way out.
    func listenRefusal() -> String? {
        guard let listenStore else { return nil }
        switch listenStore.read() {
        case .none: return nil
        case .held(let record):
            return listenHoldsMusicTUIRefusal(savedName: record.savedRoute.displayName, surface: surface)
        case .unreadable(let why):
            return listenRecordUnreadableRefusal(why, surface: surface)
        }
    }

    /// A listening-session transition's fence: this coordinator's ordering
    /// boundary, then the output lock, with the persisted output checked
    /// against the one held in memory (another process that moved it refuses,
    /// as a switch does). No coordinator branch may call it: it is not
    /// re-entrant.
    func withListenFence<T>(timeout: TimeInterval = OutputLock.defaultTimeout,
                            _ body: () throws -> T) throws -> T {
        try exclusively {
            guard let outputLock else { return try body() }
            do {
                return try outputLock.withLock(timeout: timeout) {
                    guard store.mode() == mode else {
                        throw ActionError(message: surface == .cli ? OutputLock.cliModeChangedMessage(now: store.mode())
                                                                   : OutputLock.tuiModeChangedMessage)
                    }
                    return try body()
                }
            } catch let error as OutputLockError {
                throw ActionError(message: error.message(for: surface))
            }
        }
    }

    /// S4: an Output mutation (a speaker toggle, the Mac DAC route) runs here,
    /// with the session checked at the point it applies: in this
    /// coordinator's ordering boundary and under the output lock (order lock
    /// first, as everywhere). `body` must not take either itself: the DAC
    /// route's rate transition runs outside it.
    func whileNoListenSession<T>(timeout: TimeInterval = OutputLock.defaultTimeout,
                                 _ body: () throws -> T) throws -> T {
        try exclusively {
            guard let outputLock else {
                if listenRefusal() != nil { throw ActionError(message: listenOutputTabRefusal) }
                return try body()
            }
            do {
                return try outputLock.withLock(timeout: timeout) {
                    if listenRefusal() != nil { throw ActionError(message: listenOutputTabRefusal) }
                    return try body()
                }
            } catch let error as OutputLockError {
                throw ActionError(message: error.message(for: surface))
            }
        }
    }

    /// C-B3 / G-I4: an off-route sound mutation (a play into MusicTUI's own
    /// player, off the Mac DAC route) runs under the shared output lock with
    /// the listening session checked fresh, so a CLI listen start that began
    /// during a long verification read wins and nothing plays. Only the output
    /// lock: the caller may already hold `order` (inside a branch), which keeps
    /// the order-then-lock convention; nothing here takes `order`. A thread
    /// that already holds the output lock (a CLI body) checks and runs in it.
    func underOutputLockWithNoListenSession(timeout: TimeInterval = 5, _ body: () throws -> Void) throws {
        guard let outputLock, listenStore != nil else {
            if let why = listenRefusal() { throw ActionError(message: why) }
            try body()
            return
        }
        do {
            try outputLock.withLock(timeout: timeout) {
                if let why = listenRefusal() { throw ActionError(message: why) }
                try body()
            }
        } catch let error as ActionError where error.message == OutputLock.reentryMessage {
            if let why = listenRefusal() { throw ActionError(message: why) }
            try body()
        } catch let error as OutputLockError {
            throw ActionError(message: error.message(for: surface))
        }
    }

    // MARK: - private

    /// The switch transaction itself (rule 4, ruling 12.3), for a caller that
    /// already holds `order` and the output lock.
    private func commitOutputSwitch(to target: PlaybackMode,
                                    readiness: () -> SourceReadiness,
                                    pauseOutgoing: (PlaybackMode) throws -> Bool,
                                    dropQueue: (PlaybackMode) throws -> Void) throws -> SwitchResult {
        let outgoing = mode
        guard target != outgoing else { return .alreadyInMode }

        let ready = target.usesSource ? readiness() : .ready
        guard outputModeSelectable(target, readiness: ready) else {
            // A SpanDAC on the network's reasons are whole sentences.
            if target.networkSourceID != nil {
                let why = ready.label.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                throw ActionError(message: "\(why). Still using \(name(outgoing)).")
            }
            throw ActionError(message: macCompanionNotReadyMessage(ready, then: "still using \(name(outgoing))"))
        }

        let paused = (try? pauseOutgoing(outgoing)) ?? false
        guard paused else {
            throw ActionError(message: "Couldn't confirm \(name(outgoing)) paused; still using it")
        }

        do {
            try dropQueue(outgoing)
        } catch {
            throw ActionError(message: "Couldn't clear \(name(outgoing))'s queue; still using it")
        }

        guard store.set(target) else {
            throw ActionError(message: "Couldn't save the playback mode; \(name(outgoing))'s queue was cleared, still using \(name(outgoing))")
        }

        // D3: the epoch moves exactly here, with the mode — the only path
        // that reaches a COMMITTED switch. Every earlier `throw` above
        // returns before this line, so a refused switch never touches it.
        // A committed switch paused and dropped the outgoing queue, so no
        // play-out survives it. What either network side last said about its
        // queue is forgotten: only a reply after this can say one is loaded.
        state.lock(); current = target; _epoch += 1; playOut = nil; state.unlock()
        for side in [outgoing, target] { side.networkSourceID.map { outputQueues?.forget($0) } }
        return .switched(to: target)
    }

    /// `selection` for the in-memory values. The caller holds `state`.
    ///
    /// **The licence override (design section 7).** While the Mac's SpanDAC
    /// says it is not serving, it is treated as not installed, in memory only:
    /// data is open; a stored MusicTUI or Mac SpanDAC output is the MusicTUI
    /// output; a stored network SpanDAC is blocked (its refusals name
    /// `iPhoneIPadNeedsLicensedMac`). Neither file is written, so serving again
    /// restores the stored selection as it was. Unknown is today's behaviour.
    private func composedSelection() -> EffectiveSelection {
        syncLicence()
        switch dataAxis {
        case .followsOutput:
            return .consistent(data: current.usesSource ? .spandacMac : .open, output: current)
        case .stored:
            if actedOnServing == false {
                return current.networkSourceID != nil ? .outputBlocked(stored: current)
                                                      : .consistent(data: .open, output: .musicApp)
            }
            if accepted { return .consistent(data: .spandacMac, output: current) }
            return current.usesSource ? .outputBlocked(stored: current) : .consistent(data: .open, output: current)
        }
    }

    // MARK: - The licence (design section 7)

    /// THE play-out gate (design section 7; Anthony, 2026-10-05 15:06 for
    /// iPhone/iPad and 16:07 for SpanDAC on this Mac: "one rule for every
    /// SpanDAC device"). Every action `route` handles passes here first while
    /// a play-out is recorded, and `MusicTUIAction.playOutClass`, exhaustive
    /// with no default, decides it:
    ///
    /// - `followsThePlayOut`: runs `source` on the play-out output's own
    ///   client (pause, next, previous, seek, stop, Quiet, and `music now`), until
    ///   that queue ends or is stopped, and returns true: the action is done.
    /// - `startsOrReplacesSound`: refused, before any branch runs and before
    ///   anything is sent to any player. There is no replacement on any
    ///   device, so MusicTUI never sounds beside a SpanDAC queue and serving
    ///   returning cannot find two players (Codex review 104).
    /// - `readsTheCurrentTrack`: refused the same way, in the current-track
    ///   sentence on this Mac (Codex review of 903825f).
    /// - `notServedOnThePlayOut`: refused the same way, in the SpanDAC
    ///   column's own sentence on this Mac (volume; Codex re-review of 266bf35).
    /// - `cannotStartSound`: returns false, and ordinary routing decides.
    ///
    /// The caller holds `order`; `settled` is this action's one instant.
    private func gatePlayOut(_ target: PlaybackMode, action: MusicTUIAction, settled: Settled,
                             source: (SourceAppClient) throws -> Void) throws -> Bool {
        if action.playOutClass == .followsThePlayOut {
            try source(playOutClient(for: target))
            return true
        }
        if let why = playOutRefusal(for: action, settled) { throw ActionError(message: why) }
        return false
    }

    /// What the play-out gate says to `action` now, or nil when it lets it
    /// through (no play-out, or an action that follows it or cannot start
    /// sound). For a scene that acts before it routes: the Now tab's mode cells
    /// move optimistically and `l` runs AppleScript on its own, so they ask
    /// this first and show the refusal instead. `route` re-decides under
    /// `order`, so a play-out that begins after this answer is still refused.
    func playOutRefusal(for action: MusicTUIAction) -> String? {
        playOutRefusal(for: action, settledState())
    }

    /// The sentence `perform(action, ...)` would most likely refuse with right
    /// now, or nil: the play-out gate, then the matrix's refusal. ADVISORY, and
    /// written for `.volume`-class actions (those with no origin, no epoch
    /// stamp and a shipped path): it does not model `route`'s post-matrix
    /// `networkUnproven` refusal or its shipped-path/origin check, so complete
    /// it before another action adopts it. It runs no branch and takes no
    /// ordering boundary, so a scene may ask it on the keypress (before an
    /// optimistic change) and on every footer render without waiting on a
    /// switch. It is not free of effects: `settledState()` takes in the licence
    /// cache, which can advance `_dataEpoch` and set or clear `playOut`.
    /// `perform` re-decides when the action runs; this is never the authority.
    func refusal(for action: MusicTUIAction) -> String? {
        if action.heldByListenSession, let why = listenRefusal() { return why }
        let settled = settledState()
        if let why = playOutRefusal(for: action, settled) { return why }
        if case .refused(let why) = routeAction(action, selection: settled.selection, from: surface).sound {
            return licensed(why, settled)
        }
        return nil
    }

    private func playOutRefusal(for action: MusicTUIAction, _ settled: Settled) -> String? {
        guard let target = settled.playOut else { return nil }
        switch action.playOutClass {
        case .startsOrReplacesSound: return playOutRefusal(target, settled)
        // On this Mac the selection names MusicTUI, so the matrix would run
        // the verb on Apple's Music app's stale track: refused in the ruling's
        // own words for exactly that. An iPhone/iPad play-out keeps the blocked
        // output's sentence, which the matrix already gave these verbs.
        case .readsTheCurrentTrack:
            return target.networkSourceID == nil ? currentTrackIsStaleInBridge : playOutRefusal(target, settled)
        // On this Mac, the sentence the SpanDAC column gives the action from
        // this surface (volume: the source plays at the Mac's output level).
        // An iPhone/iPad play-out keeps the blocked output's sentence, as above.
        case .notServedOnThePlayOut:
            if target.networkSourceID == nil, case .refused(let why) = routeAction(action, in: target, from: surface) {
                return why
            }
            return playOutRefusal(target, settled)
        case .followsThePlayOut, .cannotStartSound: return nil
        }
    }

    /// The gate's sentence. SpanDAC on this Mac: `macPlayOutRefusal`. An
    /// iPhone/iPad: the blocked stored output's own sentence, as the matrix
    /// would give it, which is `iPhoneIPadNeedsLicensedMac` unless the
    /// persisted-state repair block applies, which keeps its own.
    private func playOutRefusal(_ target: PlaybackMode, _ settled: Settled) -> String {
        target.networkSourceID == nil ? macPlayOutRefusal : licensed(finishSwitchingToSpanDAC, settled)
    }

    /// Everything a routing decision reads, taken at one instant.
    private struct Settled {
        let selection: EffectiveSelection
        let stamp: (epoch: Int, dataEpoch: Int)
        let mode: PlaybackMode
        let serving: Bool?
        let playOut: PlaybackMode?
        /// A licence cache is present, the stored output is a network
        /// SpanDAC, the Mac's SpanDAC has not said it is serving, AND the
        /// persisted-state repair block does not apply (data accepted): that
        /// block is decided first, so its own sentence stands.
        let networkUnproven: Bool
    }

    private func settledState() -> Settled {
        state.lock(); defer { state.unlock() }
        let selection = composedSelection()
        return Settled(selection: selection, stamp: (_epoch, _dataEpoch), mode: current,
                       serving: actedOnServing, playOut: playOut,
                       networkUnproven: licence != nil && current.networkSourceID != nil && actedOnServing != true
                           && !repairBlocks())
    }

    /// The persisted-state repair (C-REPAIR) applies: a stored data axis with
    /// SpanDAC data not accepted. It is decided before the licence, so a
    /// stored SpanDAC output it blocks keeps the repair's sentence and a switch
    /// it refuses keeps the switch's. The caller holds `state`.
    private func repairBlocks() -> Bool {
        if case .stored = dataAxis { return !accepted }
        return false
    }

    /// A refusal's sentence, with the blocked-output one replaced while a
    /// stored network SpanDAC waits on the Mac's licence and the repair block
    /// does not apply (`networkUnproven` excludes it).
    private func licensed(_ why: String, _ settled: Settled) -> String {
        settled.networkUnproven && why == finishSwitchingToSpanDAC ? iPhoneIPadNeedsLicensedMac : why
    }

    /// Takes in whatever `licence` has observed since the last call. The
    /// caller holds `state`. Compares serving VALUES, not the cache's change
    /// count: `_dataEpoch` moves once per flip (true to false, false to true,
    /// unknown to false), never for unknown to true and never for a repeat.
    ///
    /// Play-out begins on a move INTO false (from true, or from unknown, which
    /// is how a fresh CLI process first meets a lapsed licence mid-song) while
    /// the stored output is a SpanDAC whose OWN last status showed its queue
    /// loaded (`queueLoaded`); it ends on serving again, or on a later status
    /// from that output showing the queue not loaded (stopped, idle, or no
    /// queue phase building/complete).
    private func syncLicence() {
        guard let licence else { return }
        let seen = licence.snapshot()
        if seen.serving != actedOnServing {
            let wasKnown = actedOnServing != nil
            if seen.serving == false || wasKnown { _dataEpoch += 1 }
            switch seen.serving {
            case false?:
                if queueLoaded(on: current, seen) { playOut = current }
            case true?:
                playOut = nil
            case nil:
                break
            }
            actedOnServing = seen.serving
        }
        if let target = playOut, !queueLoaded(on: target, seen) { playOut = nil }
    }

    /// Whether `output`'s own queue was loaded the last time it answered
    /// (Codex review 98, finding 5): the Mac's status for SpanDAC on this Mac,
    /// that device's own replies for an iPhone/iPad. The Mac's queue never
    /// speaks for a network output, in either direction.
    private func queueLoaded(on output: PlaybackMode,
                             _ seen: (serving: Bool?, changes: Int, bridgeLoaded: Bool)) -> Bool {
        switch output {
        case .musicApp: return false
        case .source: return seen.bridgeLoaded
        case .networkSource(let id): return outputQueues?.isLoaded(id) ?? false
        }
    }

    /// The play-out output's client, with every reply it returns checked for
    /// the end of the play-out: a status showing `stopped`, `idle` or queue
    /// phase `none`, or an `unlicensed` or `nothing_loaded` refusal. The bytes
    /// and errors are unchanged. Library reads and `slice.queue` are not
    /// play-out actions, so the library transport is the command one here.
    private func playOutClient(for target: PlaybackMode) -> SourceAppClient {
        let base = target == mode ? sourceClient() : makeSource(target)
        let tapped: (String, String) throws -> String = { [weak self] path, line in
            let reply = try base.transport(path, line)
            self?.notePlayOutReply(reply)
            return reply
        }
        return SourceAppClient(path: base.path, transport: tapped, libraryTransport: tapped)
    }

    private func notePlayOutReply(_ line: String) {
        guard let data = line.data(using: .utf8),
              let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ok = reply["ok"] as? Bool else { return }
        let ended: Bool
        if ok {
            guard let status = reply["status"] as? [String: Any] else { return }
            let playback = status["playback"] as? String
            let phase = (status["queue"] as? [String: Any])?["phase"] as? String
            ended = playback == "stopped" || playback == "idle" || phase == "none"
        } else {
            let kind = (reply["error"] as? [String: Any])?["kind"] as? String
            ended = kind == spanDACLicenceRefusalKind || kind == "nothing_loaded"
        }
        guard ended else { return }
        state.lock(); playOut = nil; state.unlock()
    }

    private func dataStore() throws -> DataProviderStore {
        guard case .stored(let store) = dataAxis else {
            throw ActionError(message: "Internal error: this coordinator has no data store")
        }
        return store
    }

    /// C-MATRIX's origin rule, for a choose-and-play: a row read under open
    /// data never plays once data is SpanDAC's, and a SpanDAC row never plays
    /// once data is open again. The row's origin decides, never its id.
    private func refuseAStaleOrigin(_ origin: PlayOrigin?, for action: MusicTUIAction,
                                    in selection: EffectiveSelection) throws {
        guard let origin, action.playsChosenMusic else { return }
        let spandacData: Bool
        if case .consistent(.spandacMac, _) = selection { spandacData = true } else { spandacData = false }
        switch origin {
        case .openData(let number) where spandacData:
            if surface == .cli, let number { throw ActionError(message: resultFromBeforeSpanDACSwitch(number)) }
            throw ActionError(message: listFromBeforeSpanDACSwitch)
        case .spandacLibrary, .spandacCatalogue, .spandacDiscoverContainer, .djArtistMix:
            if !spandacData { throw ActionError(message: sourceChangedNothingPlayed) }
        case .openData:
            break
        }
    }

    /// Which body the `.musicApp` branch runs. Everything is the shipped body
    /// except a choose-and-play on the MusicTUI output with SpanDAC data,
    /// whose path is its row's origin's, and a station there, which plays by
    /// URL. No origin, there, refuses: it would be a guess.
    private func musicTUIPath(for action: MusicTUIAction, origin: PlayOrigin?,
                              in selection: EffectiveSelection) throws -> MusicTUIPlayPath {
        guard case .consistent(.spandacMac, .musicApp) = selection, action.playsChosenMusic else { return .shipped }
        if action == .radioStationPlay { return .stationURL }
        switch origin {
        case .spandacLibrary?: return .handoff
        case .spandacCatalogue?: return .add
        case .spandacDiscoverContainer?: return .addContainer
        case .djArtistMix?: throw ActionError(message: djArtistMixSpanDACOnly)
        case .openData?, nil: throw ActionError(message: pickASpanDACOutput)
        }
    }

    /// D6, the switch's side. Holds the cross-process lock for `body` and
    /// releases it on every exit path. After acquiring, the persisted mode must
    /// still be the mode held in memory: another process that moved it has made
    /// this switch's idea of the outgoing player stale, and a mismatch refuses
    /// rather than re-routes. Waiting past the bound, or a lock file that
    /// cannot be opened, refuses in the switch's words (fail closed). A holder
    /// is never forced to release.
    private func underOutputLock<T>(_ body: () throws -> T) throws -> T {
        guard let outputLock else { return try body() }
        do {
            return try outputLock.withLock {
                guard store.mode() == mode else {
                    throw ActionError(message: OutputLock.tuiModeChangedMessage)
                }
                return try body()
            }
        } catch let error as OutputLockError {
            // A switch is always the Output tab's, whatever surface built the
            // coordinator, so it refuses in the switch's words.
            throw ActionError(message: error.message(for: .tui))
        }
    }

    /// The factory runs OUTSIDE `state`, so a factory that reads `mode` cannot
    /// deadlock. `order` is already held, so two clients are never built. The
    /// cache is per mode: after a switch from one SpanDAC to another, the old
    /// one's client is never handed out.
    private func sourceClient() -> SourceAppClient {
        let now = mode
        state.lock()
        let cached = source
        state.unlock()
        if let cached, cached.mode == now { return cached.client }
        let made = makeSource(now)
        state.lock(); source = (now, made); state.unlock()
        return made
    }

    /// TEST SEAM. Called on the entering thread just before it waits for the
    /// ordering boundary, so a test can prove a competing call has reached the
    /// lock instead of sleeping and hoping (Codex, 11:47).
    func onReachingBoundary(_ hook: (() -> Void)?) {
        state.lock(); reachedBoundary = hook; state.unlock()
    }

    /// The name a PERSON reads. Ruling 12.15 (2026-09-15): the user-facing
    /// output is **SpanDAC**; the app and the internal components keep the name
    /// MusicTUI Source. Type names are deliberately not renamed with it. The
    /// non-SpanDAC output is **MusicTUI** everywhere a person reads (Anthony,
    /// 2026-09-28 12:10); `.musicApp` keeps its internal name.
    private func name(_ mode: PlaybackMode) -> String {
        switch mode {
        case .musicApp: return musicTUIOutputName
        case .source:   return "\(companionName) on this Mac"
        case .networkSource: return companionName
        }
    }

    /// A branch that calls back into the coordinator would wait on `order`
    /// forever and wedge the shell's action queue with nothing on screen, the
    /// shape of the `syncRun` deadlock this repo has already paid for. It
    /// throws instead.
    private func exclusively<T>(_ body: () throws -> T) throws -> T {
        let marker = Thread.current.threadDictionary
        guard marker[reentryKey] == nil else {
            throw ActionError(message: reentryMessage)
        }
        state.lock()
        let hook = reachedBoundary
        state.unlock()
        hook?()
        order.lock()
        marker[reentryKey] = true
        defer {
            marker.removeObject(forKey: reentryKey)
            order.unlock()
        }
        return try body()
    }
}

/// The Mac companion's not-ready reason as a clause that says which app it is
/// about. A reason that already names the app ("MusicTUI Companion is not
/// running") is used as it stands; a bare fragment from the wire ("plug in your
/// DAC", "Apple Music access is restricted on this Mac") is framed as
/// "MusicTUI Companion on this Mac: <fragment>"; the bare states (checking,
/// ready) get "… on this Mac is …".
func macCompanionNotReadyClause(_ readiness: SourceReadiness) -> String {
    switch readiness {
    case .unavailable(let raw):
        let reason = raw.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        // An old build's own sentence ("SpanDAC is busy") already names the app, as received.
        return (reason.hasPrefix(companionName) || reason.hasPrefix("SpanDAC")) ? reason : "\(companionName) on this Mac: \(reason)"
    default: return "\(companionName) on this Mac is \(readiness.label)"
    }
}

/// The whole refusal sentence: the clause, then what is still in use. A clause
/// that is already more than one phrase (it holds a ";" or a second sentence)
/// ends as its own sentence, and the rest follows as a sentence of its own.
/// `rest` carries its own full stop when it should end with one.
func macCompanionNotReadyMessage(_ readiness: SourceReadiness, then rest: String) -> String {
    let clause = macCompanionNotReadyClause(readiness)
    guard clause.contains(";") || clause.contains(". ") else { return "\(clause); \(rest)" }
    let sentence = rest.prefix(1).uppercased() + rest.dropFirst()
    return "\(clause). \(sentence)" + (sentence.hasSuffix(".") ? "" : ".")
}

extension RoutingCoordinator: ListenOrdering {}
