// tools/music/Sources/TUI/Shell/Shell.swift
import ArgumentParser
import Foundation

/// The REST backend the art surfaces use for real cover artwork, or nil when
/// the user isn't signed in / no developer token is configured. Artwork is
/// decoration: every caller treats nil as "keep the gradient placeholder", so
/// a token-less user sees no error and no dead surface — never a thrown or
/// toasted failure. Local work only (config read + JWT sign, no network), so
/// it's safe on the startup path. Shared by the Now tab's embedded-artwork
/// fallback and the Playlists hero covers, which had separate copies of this
/// exact gate.
func makeArtworkAPI() -> RESTAPIBackend? {
    let auth = AuthManager()
    guard let devToken = try? auth.requireDeveloperToken(), let userToken = auth.userToken() else { return nil }
    return RESTAPIBackend(developerToken: devToken, userToken: userToken, storefront: auth.storefront())
}

/// The always-on playback keys in the footer, for the selected output.
///
/// **Bridge drops `z` and `+/−`.** Both are refused there (spec 6.1: collection
/// shuffle has no set to shuffle, and MusicKit exposes no player volume), so
/// listing them would advertise keys that only ever answer with a refusal.
func shellFooterGlobals(mode: PlaybackMode) -> String {
    mode.usesSource
        ? "Space \u{23EF}  < > Skip"
        : "Space \u{23EF}  < > Skip  z Reshuffle  +/\u{2212} Vol"
}

/// MusicTUI's own Next (`step` 1) or Previous (`-1`): the app-owned queue
/// when one is active (the poller can't rely on Music's queue post-26.x),
/// otherwise the player's own next/previous track. `step()` commits the index
/// before the play attempt, so a failed play rolls the step back; otherwise the
/// Up Next highlight desyncs from the audio and every later next/prev walks
/// from the wrong baseline. (`playQueueTrack` is false only on an osascript
/// ERROR, i.e. transient; rolling back keeps the position honest and the next
/// press retries.)
///
/// A step Music accepts but does not start keeps the step and says so
/// (`playRequestedQueueTrack`, under the stepped-to track's name); only a
/// script error rolls back.
func musicTUISkip(_ step: Int, backend: AppleScriptBackend, appQueue: AppQueueStore,
                  runner: ((Int) throws -> Bool)? = nil) throws {
    if let (pl, pos) = appQueue.step(step) {
        let title = appQueue.read().map { $0.tracks[$0.currentIndex - 1].name } ?? ""
        guard playRequestedQueueTrack(backend: backend, appQueue: appQueue, playlist: pl, position: pos,
                                      title: title, command: step > 0 ? .next : .previous) else {
            _ = appQueue.step(-step)
            throw ActionError(message: "Couldn't play that track.")
        }
        return
    }
    // No queue of its own: on the Mac DAC route the CLI's detached runner may own it,
    // and Music has no next item to step to (its "next track" restarts the song).
    let askRunner = runner ?? { step in
        guard appQueue.macRoute?.isOnRoute == true else { return false }
        // Nothing is written to the terminal here (the TUI owns it); a runner that did
        // not answer is the action's error line.
        var refused: String?
        do {
            return try skipThroughRunner(step: step, json: false, routeIsOn: { true }, show: { _ in }, fail: { _ in },
                                         refused: { refused = $0 })
        } catch is ExitCode {
            // SpanDAC's own sentence when it would not make the DAC the Mac's output.
            throw ActionError(message: refused ?? macRouteSkipNotDoneMessage)
        }
    }
    if try askRunner(step) { return }
    let verb = step > 0 ? "next track" : "previous track"
    _ = try backend.runMusicBlocking(verb)
}

/// The global Next (`step` 1) and Previous (`-1`) keys (Codex review 101,
/// blocking 1). Both branches are always handed to the coordinator, which
/// picks one when the action RUNS, from where the sound is then
/// (`effectiveOutput`'s state), never from the stored mode at the keypress.
/// Until this, a stored SpanDAC output took a SpanDAC-only path whose MusicTUI
/// body was empty, so with SpanDAC on this Mac stored but not serving (the
/// MusicTUI output), Next and Previous did nothing.
func globalSkip(_ step: Int, routing: RoutingCoordinator,
                musicTUI: @escaping () throws -> Void,
                run: (_ label: String, _ body: @escaping () throws -> Void) -> Void) {
    let transport: SpanDACTransport = step > 0 ? .next : .previous
    // The same body the Now tab's grid runs (`performSourceTransport`), with
    // MusicTUI's own skip as its MusicTUI branch.
    run(step > 0 ? "Skip" : "Back") {
        try performSourceTransport(transport, routing: routing, musicApp: musicTUI)
    }
}

/// The global `+` and `−`, one coalesced `delta`: Apple's Music app's own
/// `sound volume`, through the coordinator. Refused on a SpanDAC output
/// (MusicKit exposes no player volume, and the Mac's output level is not the
/// player's to set) and during a SpanDAC play-out, where the Music app is
/// silent and a change would only make MusicTUI's next play start louder.
func globalVolume(_ delta: Int, routing: RoutingCoordinator, backend: AppleScriptBackend) throws {
    try routing.perform(.volume,
        musicApp: { _ = try backend.runMusicBlocking("set sound volume to (sound volume + \(delta))") },
        source: { _ in },
        unaffected: {})
}

/// The footer's playback keys for where the sound is now, not the stored
/// choice (Codex review 101, blocking 1).
func shellFooterGlobals(for routing: RoutingCoordinator) -> String {
    shellFooterGlobals(mode: routing.effectiveOutput)
}

/// Which library the Library and Playlists tabs read, from the DATA
/// selection, never the output (score: data route and output, step 4).
///
/// With SpanDAC accepted as the data source, it is SpanDAC on this Mac's
/// MusicKit library, whatever the output is: a SpanDAC on an iPhone or iPad
/// is an output only, so its library is never read. Nil is MusicTUI's own
/// data, the AppleScript path as shipped, and that includes a blocked stored
/// output (C-REPAIR): `routing.data` reads `.open` there, so no SpanDAC
/// client is constructed at all. Asked fresh at each load and each play, so
/// a switch of data source is honoured mid-session. Module-internal so a
/// test can prove the composition itself.
func spanDACDataProvider(routing: RoutingCoordinator) -> MusicDataProvider? {
    routing.data == .spandacMac
        ? BridgeMusicProvider(control: routing.dataClient().control, skipsNotInLibrary: true) : nil
}

/// The first notice when SpanDAC stops serving and the person had accepted it
/// as their music source: the one line the Output tab's Mac row opens with
/// (`spanDACNotLicensedLine`), without SpanDAC's own sentence, then where to
/// read it.
let licenceFallbackNotice = spanDACNotLicensedLine("") + " The Output tab says why."

/// What to tell the person when SpanDAC's serving changes from `previous` to
/// `current`, or nil. Pure.
///
/// Once per flip into not serving: from serving or from unknown (a fresh
/// process meeting a lapsed licence) to false, and again only after serving
/// has been seen in between. Nothing for a repeat of false, for any change
/// to serving or unknown, or when `dataAccepted` is false: with MusicTUI's own
/// data nothing fell back, and the Output tab already says what SpanDAC said.
func licenceNotice(previous: Bool?, current: Bool?, dataAccepted: Bool) -> String? {
    guard current == false, previous != false, dataAccepted else { return nil }
    return licenceFallbackNotice
}

/// How often, at most, the shell loop re-reads SpanDAC's `slice.status` while
/// its licence is known not to be serving. Low on purpose: it is a recovery
/// poll for a person who has just entered a key in SpanDAC, not a heartbeat.
let licenceReprobeIntervalSeconds: TimeInterval = 30

/// Whether the shell loop should start a licence reprobe now. Only while the
/// cache says serving is FALSE (true and unknown, which is today's behaviour,
/// never probe), never with one already in flight, and not before `interval`
/// has passed since the last start. A clock that stepped backwards waits.
func licenceReprobeDue(serving: Bool?, lastProbe: Date?, now: Date,
                       interval: TimeInterval, inFlight: Bool) -> Bool {
    guard serving == false, !inFlight else { return false }
    guard let lastProbe else { return true }
    return now.timeIntervalSince(lastProbe) >= interval
}

/// Notices SpanDAC regaining its licence when nothing else is asking it: once
/// serving is false the Now poller reads Music.app and only the visible Output
/// tab probes, so without this a stored SpanDAC choice would not resume until
/// that tab was opened.
///
/// `tick()` is called from the shell loop and returns at once. When due it
/// hands ONE bounded `slice.status` read to `async` (a global queue in the
/// shell), through the coordinator's own `.source` client, which is wrapped to
/// feed its licence cache, so the cache flips from the reply by the same path
/// every other reply takes. It never starts SpanDAC: the read goes through
/// `primeLicence`, which sends nothing without the Mac's socket file or when
/// SpanDAC is not involved in the stored selection. The read is bounded by the
/// transport's own timeout, and a failed read changes nothing.
final class LicenceReprobe {
    private let routing: RoutingCoordinator
    private let interval: TimeInterval
    private let now: () -> Date
    private let socketExists: () -> Bool
    private let async: (@escaping () -> Void) -> Void
    private let lock = NSLock()
    private var lastProbe: Date?
    private var inFlight = false

    init(routing: RoutingCoordinator,
         interval: TimeInterval = licenceReprobeIntervalSeconds,
         now: @escaping () -> Date = Date.init,
         socketExists: @escaping () -> Bool = {
             FileManager.default.fileExists(atPath: SourceAppStationSearch.socketPath)
         },
         async: @escaping (@escaping () -> Void) -> Void = { work in DispatchQueue.global().async(execute: work) }) {
        self.routing = routing
        self.interval = interval
        self.now = now
        self.socketExists = socketExists
        self.async = async
    }

    func tick() {
        guard let licence = routing.licence else { return }
        let at = now()
        lock.lock()
        let go = licenceReprobeDue(serving: licence.snapshot().serving, lastProbe: lastProbe, now: at,
                                   interval: interval, inFlight: inFlight)
        if go { inFlight = true; lastProbe = at }
        lock.unlock()
        guard go else { return }
        async { [self] in
            _ = routing.primeLicence(socketExists: socketExists,
                                     readStatus: { _ = try routing.client(for: .source).control.status() })
            lock.lock(); inFlight = false; lock.unlock()
        }
    }
}

/// Opens the Playlists tab (C2, D7 item 5). Both data paths build the scene
/// at once with no names, and the scene loads its rail on its first `tick()`
/// from whichever library the DATA selection names: a SpanDAC walk of
/// `slice.libraryPlaylists` (D1), or a MusicTUI (AppleScript) names read on a
/// detached thread. Nothing here reads anything, so opening the tab never
/// holds the input loop: that read used to run right here, synchronously,
/// inside `ensureScene`, behind `runMusicBlocking`'s 45 s watchdog, and a
/// failed read was refused as "No playlists found.". Loading, failed and
/// genuinely empty are now the scene's own states.
///
/// Module-internal (not `private`) so a test can call it directly.
func openPlaylistsScene(build: (_ names: [String], _ subscription: Set<String>) -> PlaylistsScene)
                        -> PlaylistsScene {
    build([], [])
}

func runShell(noMouse: Bool = false) {
    // Resolve mouse opt-out and enter raw mode FIRST — before RoutingCoordinator.live
    // (which dispatches licence priming onto a global queue) or any other worker
    // thread starts — so the C sigprocmask/sigaction/tcsetattr transition runs
    // strictly single-threaded with immediate scoped teardown on every exit path.
    let terminal = TerminalState.shared
    let tuiConfig = TUIConfigStore.live.load()
    let mouseEnabled = resolveMouseEnabled(cliNoMouse: noMouse,
                                           env: ProcessInfo.processInfo.environment,
                                           config: tuiConfig)
    guard terminal.enterRawMode(mouse: mouseEnabled) else {
        fputs("music: couldn't initialize interactive terminal mode.\n", stderr)
        return
    }
    defer { terminal.exitRawMode() }
    print(ANSICode.cursorHome + ANSICode.clearScreen, terminator: "")

    let backend = AppleScriptBackend()
    let store = NowPlayingStore()
    let appQueue = AppQueueStore()
    let queueStore = QueueStore()
    // Source Mode's routing seam, composed once for this process. `.tui` is the
    // surface: ruling 12.14 refuses playback-changing CLI verbs while Bridge is
    // selected, and that distinction is only meaningful if each process says
    // which one it is.
    let routing = RoutingCoordinator.live(surface: .tui)
    // A committed output or data-source switch clears a won't-play message.
    let status = StatusStore(switchStamp: {
        let stamp = routing.stamp
        return StatusSwitchStamp(epoch: stamp.epoch, dataEpoch: stamp.dataEpoch)
    })
    // Honest "Playing" (2026-11-01): a person-started queue play is confirmed
    // against Music's state and current identity after its script returns,
    // off the action queue; one Music accepted but did not start says so.
    // Fenced by both routing epochs and the routing play serial; the action
    // queue supersedes it on every pause, skip, play or switch.
    let playConfirmer = PlayConfirmer(
        read: { readPlayerIdentity(backend: backend, requested: $0) },
        post: { text -> Int? in status.post(text, error: true, untilStateChange: true) },
        withdraw: { status.withdraw($0, replacingWith: $1) },
        fence: {
            let stamp = routing.stamp
            return PlayConfirmFence(epoch: stamp.epoch, dataEpoch: stamp.dataEpoch, playSerial: routing.playSerial)
        })
    appQueue.confirmer = playConfirmer
    // The Mac DAC route (mac-route-plan.md, step P4): every queue-entry play on
    // the route is one rate-aware transition. The Output tab's Mac row turns the
    // route on and off through `macRouteState`; plays off the route are untouched.
    let macRouteState = MacDACRouteState(initial: routing.macRouteStore.isOn)
    let macRoute = MacRoutePlayer.live(backend: backend, routing: routing, route: macRouteState,
                                       post: { status.post($0, ttl: 6) })
    appQueue.macRoute = macRoute
    // Stations opened from Discover and Radio move the fence on the route (P7).
    let stationOpener = MacRouteOpener(route: { macRoute })
    let actions = ActionRunner(status: status, onSuperseding: { playConfirmer.invalidate() },
                               routeRefusal: macRoute.routeRefusal)
    let volumeDelta = DeltaAccumulator()

    let poller = PlaybackPoller(store: store, backend: backend, appQueue: appQueue, queueStore: queueStore,
                                routing: routing)
    // Listening on this Mac without adding (Option B §2.2): one controller for
    // this process. While its record holds, Now reads Companion's engine, the
    // transport keys go to it, and `o` on Now and Output goes back. Quitting
    // the TUI stops nothing: the next TUI and the CLI attach to the record.
    let listen = ListenSessionController.live(routing: routing, surface: .tui, backend: backend)
    let listenRecovery = ListenRecoveryScheduler()
    appQueue.offRouteSoundGate = { play in try routing.underOutputLockWithNoListenSession(play) }
    poller.listen = listen
    poller.onListenNeedsRecovery = {
        listenRecovery.schedule(enqueue: { actions.enqueueQuiet($0) }, recover: {
            // A short wait for the lock: a transition another process is
            // running is left to finish, not judged abandoned (B3).
            let outcome = try? listen.recover(lockTimeout: listenPollRecoveryLockWait)
            if let line = listenRecoveryLine(outcome) { status.post(line, untilStateChange: true) }
            // Gemini O5: an ended session announces the Mac route again, as `o` does.
            if case .ended? = outcome, macRouteState.chosen { macRoute.routeChanged(on: true) }
        })
    }
    // One owner for Discover containers: admission after the launch sweep,
    // protection at exit, confirmation of ownership in between
    // (docs/plans/2026-09-03-discover-lifecycle-design.md).
    // Play from here on Apple's own copy of a playlist: the journal lives in
    // ~/.config/music/discover-copies, and a copy he has stopped listening to
    // is ended on the action queue, so it never interleaves with a play.
    // A Discover album plays from here through a temporary playlist of the
    // slice on the same runtime (album-cleanup): the songs it can prove it
    // added leave when he stops, one action-queue item per song.
    let discoverPlay = makeDiscoverPlayRuntime(backend: backend, routing: routing, paths: .live,
                                               status: status, enqueue: { actions.enqueueQuiet($0) })
    // The consent prompt and the partial-arrival choice (Option B §1.1, D-B1):
    // a Discover play has already moved to Now when it asks, so the shell
    // draws the prompt over whichever tab shows and gives it every key.
    let addConsentPrompt = AddConsentPromptCenter()
    let discoverLifecycle = makeDiscoverLifecycleCoordinator(backend: backend, status: status,
                                                             copy: discoverPlay.copy,
                                                             album: discoverPlay.album)
    // Computed once (env-based, no stdin response parsing — design doc sharp
    // edge #5) and threaded into every art-rendering scene.
    let kittyEnabled = kittyGraphicsSupported(env: ProcessInfo.processInfo.environment)
    let trueColorEnabled = supportsTrueColor(env: ProcessInfo.processInfo.environment)
    let themeStore = ThemeStore.live
    var themeConfig = themeStore.loadResult().config
    let artworkAccentCache = ArtworkAccentCache()
    ActiveThemePalette.shared.set(resolveThemePalette(config: themeConfig, artworkAccent: nil,
                                                      trueColor: trueColorEnabled))

    // `MUSICTUI_SOURCE_APP` IS GONE FROM THE CODE (step 3, 2026-09-18). It was a
    // session-scoped dogfood option routing two things through the source app:
    // Radio's `/` search and a Discover track-level Enter. Both now follow the
    // OUTPUT TAB instead, decided per action by the routing coordinator, so the
    // variable decided nothing and reading it here would have been a comment
    // that lied.
    //
    // The `music-source` shell alias and the dogfood section of the private
    // record are what remain of step 6; the alias is now a no-op.


    // Now's REST artwork fallback, for tracks whose embedded artwork is absent
    // (the Library tab runs the same ladder per focused album). Built
    // once at startup on the same both-tokens gate Playlists' hero covers use;
    // nil (no token) simply leaves Now on embedded-or-gradient — its exact
    // pre-REST behavior, no error, no dead tab.
    let router = Router(root: .nowPlaying)
    var lastActiveScene = router.active
    // SpanDAC's covers for the top-level Albums and Playlists heroes: ONE
    // fetcher, shared by both scenes, cancelled from the loop below the moment
    // the tab or the data source moves.
    let libraryCovers = LibraryCoverFetcher(provider: { spanDACDataProvider(routing: routing) },
                                            dataEpoch: { routing.dataEpoch })
    // The rows marked with `m` to play together (combined play): ONE store,
    // shared by the Library and Playlists scenes, so albums and playlists mix
    // in one set and the marks survive a tab switch.
    let marks = MarkedSetStore()
    // The DJ box lives on Now: Apple's on-device model, the real library read and
    // the shell's queue and hand-off. It asks nothing until the person does.
    var scenes: [SceneID: Scene] = [.nowPlaying: NowPlayingScene(backend: backend, appQueue: appQueue, status: status, actions: actions, routing: routing, restArtworkAPI: makeArtworkAPI(), kittyEnabled: kittyEnabled,
                                                                  setArtSize: { cols, rows in poller.setDesiredArtSize(cols: cols, rows: rows) },
                                                                  dj: DJSeams.live(backend: backend, appQueue: appQueue,
                                                                                   handoff: liveMusicTUIHandoff(backend: backend, appQueue: appQueue,
                                                                                                                routing: routing)),
                                                                  watchedDiscoverHexes: { discoverPlay.watcher.watchedHexes() })]
    // A scene hears it was left in the same call that changes the active scene
    // (digit, Tab, push, pop), never on the next loop pass: work it handed to the
    // action queue (the DJ's play) must not start in the gap on another tab.
    // A refused switch never reaches the router, and landing on the scene already
    // active is not a departure.
    (scenes[.nowPlaying] as? NowPlayingScene)?.listenSession = listen
    connectDepartures(of: router) { scenes[$0] }
    // Declaration order IS the tab strip order and the 1-6 digit shortcuts.
    // Ordered by how often the user reaches for them: Now, then the browse
    // surfaces, then Speakers last (set once, rarely touched mid-session).
    let tabs: [(id: SceneID, title: String)] = [(.nowPlaying, "Now"), (.discover, "Discover"), (.library, "Library"), (.playlists, "Playlists"), (.radio, "Radio"), (.speakers, "Output")]

    // Scene switches must delete every kitty placement (data stays
    // transmitted, d=a) and let each built scene reset its own placement-
    // dedup state, or the outgoing scene's cover keeps floating over the
    // incoming scene's content (design doc sharp edge #4: "images outlive
    // text"). Called after every router mutation below.
    func invalidateArtOnSwitch() {
        guard kittyEnabled else { return }
        print(kittyDeletePlacementsEscape(), terminator: "")
        fflush(stdout)
        for scene in scenes.values { scene.artPlacementsInvalidated() }
    }

    // Lazily build a scene the first time it's shown. Returns nil if it can't be
    // built (e.g. no playlists), so the caller can refuse the switch.
    func ensureScene(_ id: SceneID) -> Scene? {
        if let s = scenes[id] { return s }
        switch id {
        case .playlists:
            // D7/C2: which library the tab opens from follows the DATA
            // selection (`spanDACDataProvider`), decided by the scene on its
            // first tick, off this thread — see `openPlaylistsScene`.
            let scene = openPlaylistsScene(
                build: { names, subscription in
                    PlaylistsScene(backend: backend, routing: routing,
                                   playlists: names, subscriptionNames: subscription,
                                   sources: names.isEmpty
                                       ? .empty
                                       : makePlaylistDataSources(backend: backend, names: names, artworkAPI: makeArtworkAPI()),
                                   appQueue: appQueue, status: status, actions: actions,
                                   kittyEnabled: kittyEnabled,
                                   libraryCovers: libraryCovers,
                                   makeProvider: { spanDACDataProvider(routing: routing) },
                                   loadMusicAppPlaylists: { fetchUserPlaylistNames(backend: backend) },
                                   makeSources: { makePlaylistDataSources(backend: backend, names: $0, artworkAPI: makeArtworkAPI()) },
                                   // A SpanDAC playlist on the MusicTUI output plays
                                   // its owned songs by exact persistent ID.
                                   handoff: liveMusicTUIHandoff(backend: backend, appQueue: appQueue, routing: routing),
                                   marks: marks)
                }
            )
            scenes[id] = scene
            return scene
        case .speakers:
            // SpanDACs on the network: reached through the coordinator's own
            // factory, so the Output tab and every other surface build the
            // same client for the same SpanDAC.
            let spandac = SpanDACOutputs(makeClient: { routing.client(for: .networkSource($0)) },
                                         post: { text, error, ttl in status.post(text, error: error, ttl: ttl) })
            let scene = SpeakersScene(backend: backend, status: status, actions: actions, routing: routing,
                                      confirmMusicAppPaused: liveMusicAppPauseConfirmation,
                                      makeNetworkClient: { routing.client(for: .networkSource($0)) },
                                      spandac: spandac)
            scene.listenSession = listen
            scene.onMacRateFollowWanted = {
                // B5: never during a listening session (the scene refuses first).
                guard !listen.refresh().holds else { return }
                macRouteState.set(true)
                macRoute.routeChanged(on: true)
            }
            scene.onMacRouteOff = {
                guard !listen.refresh().holds else { return }
                macRouteState.set(false)
                macRoute.routeChanged(on: false)
            }
            scene.onMacDACAbsent = { macRouteState.setDACAbsent($0) }
            scene.macRouteEvidenceLine = { macRoute.evidenceLine }
            scenes[id] = scene
            return scene
        case .library:
            // Keyless: the lists come from one AppleScript bulk read of playlist
            // "Library" (0.85s for 14k tracks, measured 2026-08-28). makeArtworkAPI()
            // is nil without both tokens and only feeds the cover ladder's REST
            // fallback; nil leaves covers on embedded-or-gradient, never a dead tab.
            // The lists follow the DATA selection, not the output: with
            // SpanDAC accepted as the data source they are SpanDAC on this
            // Mac's own MusicKit library, read by its ids ("two modes, two
            // libraries", 2026-09-23), whichever output plays them. The
            // factory is asked fresh at each load and each play, so a
            // mid-session switch is honoured; nil is MusicTUI's own data and
            // the AppleScript path. Plays go to the OUTPUT through
            // `routing.perform`; on the MusicTUI output a SpanDAC row goes to
            // `handoff`.
            let scene = LibraryScene(backend: backend, routing: routing,
                                     sources: makeLibraryDataSources(backend: backend, artworkAPI: makeArtworkAPI()),
                                     appQueue: appQueue, status: status, actions: actions, kittyEnabled: kittyEnabled,
                                     libraryCovers: libraryCovers,
                                     makeProvider: { spanDACDataProvider(routing: routing) },
                                     // Owned songs by exact persistent ID.
                                     handoff: liveMusicTUIHandoff(backend: backend, appQueue: appQueue, routing: routing),
                                     marks: marks)
            scenes[id] = scene
            return scene
        case .discover:
            // The door follows the DATA selection: SpanDAC data needs no
            // user token, MusicTUI's own data does.
            guard discoverTabAdmitted(selection: routing.selection,
                                      hasUserToken: AuthManager().userToken() != nil) else {
                status.post(DiscoverScene.signInToBrowse, error: true)
                return nil
            }
            // Play (Enter/p) needs the same both-tokens REST backend the artwork
            // fallback uses — makeArtworkAPI() nil means no dev token, same gate
            // makeDiscoverFeed() applies to `feed`.
            // Enter on a track and `p` (Play all) go through the same
            // `DiscoverScene.route`. On a MusicTUI output that is membership,
            // the consent prompt for songs not in his library, then a play by
            // identity on the app queue or the Mac DAC route (Option B Phase
            // 1): neither builds a container in Music.app any more. A Companion
            // iPhone/iPad output queues on its own player.
            let scene = DiscoverScene(feed: makeDiscoverFeed(), status: status, actions: actions,
                                      api: makeArtworkAPI(), lifecycle: discoverLifecycle,
                                      // Always available; whether it is USED follows
                                      // the Output tab's selection, not an env var.
                                      routing: routing, opener: stationOpener,
                                      kittyEnabled: kittyEnabled)
            // On the Mac DAC route a search or Discover song or album plays one
            // song at a time through the rate-aware transition, by its library
            // identity (P9); off the route the seams are exactly the shipped ones.
            scene.cataloguePlayer = SpanDACCataloguePlayer(seams: .live(
                backend: backend, showsProgress: false, route: .tui(backend: backend, appQueue: appQueue)))
            // Off the route, songs play by identity on the app queue (B4):
            // no temporary playlist, so Up Next jumps work at once.
            scene.queuePlayer = liveDiscoverQueuePlayer(backend: backend, appQueue: appQueue)
            scene.promptCenter = addConsentPrompt
            scene.listenSession = listen
            scenes[id] = scene
            return scene
        case .radio:
            // makeCatalog() already returns nil with no developer token.
            //
            // Only `/` moves. Live, Personal and station resolution keep using
            // `catalog`, so with no key those stay empty exactly as they do
            // today and Favorites keep working with no network at all.
            // Favourites the catalogue can't resolve (BBC Radio 1) get
            // their art from the station's public page, once, saved.
            let scene = RadioScene(routing: routing, store: StationStore(), catalog: makeCatalog(),
                                   opener: stationOpener, kittyEnabled: kittyEnabled, stationPages: makeStationPageFetch())
            scenes[id] = scene
            return scene
        default:
            return nil
        }
    }

    // Refusing a tab switch must say why — a dead keypress reads as a broken key.
    func switchOrExplain(_ id: SceneID) {
        // Each ensureScene refusal owns its toast (Discover: "Sign in…"), so
        // there is no generic cross-tab fallback here. Playlists never refuses:
        // it opens loading and says on its own rail if the read fails.
        guard ensureScene(id) != nil else { return }
        // A tab the person chose is a state change: a won't-play message goes.
        if id != router.active { status.stateChanged() }
        router.switchTo(id); invalidateArtOnSwitch()
    }

    // Wire Now Playing's `a` (Artist) and `b` (Album) quick-jumps to LibraryScene,
    // sharing one JumpToastTracker across Now, Shell, and Library so prior jump toasts
    // withdraw cleanly on the next jump attempt without clearing unrelated playback feedback.
    let jumpToasts = JumpToastTracker()
    if let nowScene = scenes[.nowPlaying] as? NowPlayingScene {
        nowScene.jumpToasts = jumpToasts
        nowScene.onLibraryJump = { target in
            jumpToasts.withdraw(from: status)
            guard let library = ensureScene(.library) as? LibraryScene else { return false }
            library.jumpToasts = jumpToasts
            switch library.precheckJump(target) {
            case .notInLoadedLibrary(let message), .ambiguousInLoadedLibrary(let message):
                jumpToasts.post(message, to: status)
                return false
            case .readyToSwitch:
                status.stateChanged()
                library.requestJump(target)
                return true
            }
        }
    }

    // A route restored from the last session is on at SpanDAC before the first
    // play too (S11), off the launch path: a SpanDAC that is not running yet is
    // asked again by the first play's own transition.
    if macRouteState.chosen, !listen.current.holds { macRoute.routeChanged(on: true) }
    // Attach to a listening record another process left (the CLI, or the TUI
    // before this one): resumed, ended with a line, or kept as unreachable.
    if listen.current.holds {
        actions.enqueueQuiet {
            let outcome = try? listen.recover()
            if let line = listenRecoveryLine(outcome) { status.post(line, untilStateChange: true) }
            // Gemini O2: launch recovery announces the Mac route again too.
            if case .ended? = outcome, macRouteState.chosen { macRoute.routeChanged(on: true) }
        }
    }
    // Queue resume: adopt the last session's app-owned queue if it still
    // matches what's actually playing.
    // Must run before poller.start() — after this line only the poller
    // touches queueStore, so there's no concurrent access and no lock needed.
    restoreQueueOnLaunch(queueStore: queueStore, appQueue: appQueue, backend: backend)
    // Opt-in Last.fm scrobbling & Discord Rich Presence (off by default:
    // zero threads, sockets, or HTTP unless configured in scrobble.json).
    let integrations = PlaybackIntegrations.live()
    // The end watcher, the album proof collector and the album cleaner ride
    // the poller's tick; none runs a script while it has nothing to do.
    poller.onTick = {
        discoverPlay.watcher.tick()
        discoverPlay.collector.tick()
        discoverPlay.cleaner.tick()
    }
    poller.onPoll = { outcome in
        integrations.observe(outcome)
    }
    poller.start()
    // Records Bridge's finished library plays in Music.app, on a thread of its
    // own (not the poller's, not this input loop), and only while Bridge is the
    // selected output. It never launches Music.app: with Music.app not running,
    // plays wait for the next pass.
    //
    // The Mac's own SpanDAC only (`.source`), deliberately not a SpanDAC on the
    // network: `feed` reads THIS Mac's play record, and plays made on another
    // device are not in it. Recording those is its own decision.
    let playSync = PlaySyncWorker(
        isBridgeSelected: { routing.mode == .source },
        runner: PlaySyncEngine(paths: .live,
                               feed: SourceAppControl(),
                               writer: MusicPlayCountWriter(),
                               inspector: ProcMusicInstanceInspector()),
        post: { text, error, ttl in status.post(text, error: error, ttl: ttl) })
    playSync.start()
    // Sweep temp queue playlists left by a prior session (sparing the one still
    // playing). Off-main so a slow Music doesn't delay first paint.
    DispatchQueue.global().async { sweepQueuePlaylists(backend: backend) }
    // Same sweep for Discover's temp playlists, containers only, owned by the
    // lifecycle coordinator: it marks the sweep running BEFORE returning, so a
    // Discover play requested from here on waits for it to finish rather than
    // racing it (Rule 1). The body still runs off-main for the same reason.
    discoverLifecycle.startLaunchSweep()
    defer {
        // Rule 2, phase 1, FIRST: close admission before the poller's bounded
        // wait, so nothing queued behind `q` can mint a name and start a
        // create after the user asked to leave. Synchronous, no waiting.
        discoverLifecycle.closeAdmission()
        // Bounded (2s); a pass still writing is left to finish, and whatever it
        // had begun is settled by the next pass.
        playSync.stop()
        poller.stop()
        integrations.stop()
        // D2: closing leaves the current song to finish and advances nothing (the
        // poller has stopped). The route's player waits out a transition already
        // running, so a correction is not cut off with its pause held, and
        // releases a follower pause it still holds.
        macRoute.shutdown()
        // Rule 2, phase 2: sweep Discover temp playlists now that the poller
        // is confirmed stopped, i.e. this is a genuine exit — never on a
        // mid-session stop event: the poller tolerates four consecutive
        // stopped polls because inter-track gaps look like stops, and
        // sweeping on a false stop would churn a live queue. The names of
        // every transaction this session could not confirm as its own travel
        // into the script as protected.
        discoverLifecycle.finishExit()
        // Delete this session's per-album art temp files (/tmp/music-now-art-*.dat)
        // now that the poller thread is confirmed stopped — a graceful exit
        // shouldn't leak one file per distinct album played.
        poller.cleanupArtFiles()
        // Same sweep for the Library tab's cover ladder temp files
        // (/tmp/music-lib-art-*.dat): the bytes already live in the art
        // cache by now, so nothing is lost.
        sweepLibraryArtFiles()
        // Free every transmitted image, alongside the terminal restore below,
        // so no image ghosts survive into scrollback (design doc sharp edge #4).
        if kittyEnabled {
            print(kittyDeleteAllEscape(), terminator: "")
            fflush(stdout)
        }
        // Break closure cycle from NowPlayingScene.onLibraryJump -> ensureScene -> scenes.
        (scenes[.nowPlaying] as? NowPlayingScene)?.onLibraryJump = nil
        ActiveThemePalette.shared.reset()
    }

    func dims() -> ScreenFrame {
        ScreenFrame.current()
    }

    // Render only when something can have changed: a new poller snapshot (the
    // store generation moved), scene-local state (tick reports it), a handled
    // key, or a resize. The loop still spins at the input-poll cadence (~10/s),
    // but idle iterations skip the full-screen truecolor repaint.
    var renderGate = ShellRenderGate()
    var needsRender = true
    var helpOverlay = HelpOverlayState()
    var helpMaxScroll = 0
    // The error card on screen as of the last frame drawn (nil when the
    // footer shows a one-line toast or the hints), the post id it is (Esc and
    // a click dismiss that post, never a newer one), the rows it covers and
    // its own cells for mouse hits.
    var cardShowing: StatusToast? = nil
    var cardShowingID: Int? = nil
    var cardRows: ClosedRange<Int>? = nil
    var cardRect: ScreenRect? = nil
    // The rows the consent prompt covered last frame (cleared before the
    // scene paints, so a dismissed or replaced prompt leaves nothing behind),
    // and when the prompt on screen may take its keys: after the keys already
    // waiting when it first showed are all dropped (AddConsentPrompt.swift).
    var promptRows: ClosedRange<Int>? = nil
    var promptArming = PromptArming()
    // Kitty covers are images over the text: hidden while the prompt shows,
    // placed again once it goes (AddConsentPrompt.swift).
    var promptArt = PromptArtGate(kittyEnabled: kittyEnabled)
    // What SpanDAC last said about serving, as this loop saw it, so a flip
    // into not serving is told once (`licenceNotice`).
    var lastServing: Bool? = nil
    // While serving is false, a low-rate asynchronous status read notices the
    // licence coming back (review finding 7); it never blocks this loop.
    let licenceReprobe = LicenceReprobe(routing: routing)

    // A stored "musictui_source" now reads as the MusicTUI output: say so once.
    if let notice = routing.takeLegacyMacSourceNotice() { status.post(notice, ttl: 12) }

    while true {
        licenceReprobe.tick()
        if let licence = routing.licence {
            let serving = licence.snapshot().serving
            if let notice = licenceNotice(previous: lastServing, current: serving,
                                          dataAccepted: routing.ceremony == .accepted) {
                status.post(notice, ttl: 8)
            }
            lastServing = serving
        }
        if terminalResized {
            terminalResized = false
            print(ANSICode.cursorHome + ANSICode.clearScreen, terminator: "")
            fflush(stdout)
            needsRender = true
        }

        let (snap, generation) = store.readWithGeneration()
        if renderGate.snapshotNeedsRender(snapshot: snap, generation: generation, active: router.active) {
            needsRender = true
        }
        // The next track playback reports clears a won't-play message.
        status.observe(track: statusTrackKey(snap))
        let screen = dims()
        let frame = shellLayout(width: screen.width, height: screen.height, cellW: screen.cellW, cellH: screen.cellH)
        // Toast appearing, changing, or expiring all repaint the footer. An
        // error shown as a card does not expire on its timer: it stays until
        // Esc or the next message (ErrorCard.swift).
        let toastEntry = status.currentEntry(holding: { toastShowsAsCard($0, frame: frame) })
        let toast = toastEntry?.toast
        if renderGate.toastNeedsRender(toastEntry) {
            needsRender = true
        }
        guard let scene = ensureScene(router.active) ?? scenes[.nowPlaying] else { continue }
        // Before any scene code runs this iteration: a tab or data-source move
        // cancels a cover transfer synchronously.
        libraryCovers.observeShell(active: router.active, dataEpoch: routing.dataEpoch)
        // One place catches every arrival, however the tab changed — a digit, Tab,
        // a `.push` from a scene, a `.pop` back. Before `tick`, so a scene can set
        // its cursor and have that same tick publish it.
        if router.active != lastActiveScene {
            lastActiveScene = router.active
            scene.becameActive()
        }
        // tick runs every iteration (it drains inboxes and kicks off background
        // fetches) even when the frame isn't repainted.
        if scene.tick(snapshot: snap) { needsRender = true }
        if addConsentPrompt.takeChanged() { needsRender = true }

        if needsRender {
            needsRender = false
            if themeConfig.preset == .auto && trueColorEnabled && themeConfig.overrides.accent == nil {
                let artPath = (scenes[.nowPlaying] as? NowPlayingScene)?.activeArtworkPath(for: snap)
                let artAccent = artworkAccentCache.accent(forPath: artPath)
                ActiveThemePalette.shared.set(resolveThemePalette(config: themeConfig,
                                                                  artworkAccent: artAccent,
                                                                  trueColor: trueColorEnabled))
            }
            var out = renderShellChrome(frame: frame)
            out += renderTabStrip(active: router.active, tabs: tabs, frame: frame)
            let footerW = max(1, frame.width - 4)
            // The rows an error card covered last frame are blanked before the
            // scene paints, so a scene that leaves a row empty does not keep
            // the card's remains once it is dismissed.
            if let rows = cardRows {
                for row in rows where row >= 1 && row <= frame.height {
                    out += ANSICode.moveTo(row: row, col: 1) + ANSICode.clearLine
                }
            }
            // The same for the consent prompt's rows: a prompt answered or
            // replaced by a smaller one leaves no border behind.
            if let rows = promptRows {
                for row in rows where row >= 1 && row <= frame.height {
                    out += ANSICode.moveTo(row: row, col: 1) + ANSICode.clearLine
                }
            }
            cardShowing = nil
            cardShowingID = nil
            cardRows = nil
            cardRect = nil
            // The prompt is read once per frame, before the scene paints, so
            // a prompt that has gone lets the covers back on this same frame.
            let promptPaint = addConsentPrompt.render(frame: frame)
            if promptArt.beforeScene(promptShowing: promptPaint.generation != nil) {
                for scene in scenes.values { scene.artPlacementsInvalidated() }
            }
            if helpOverlay.isOpen {
                let rendered = renderHelpOverlay(frame: frame, scene: router.active,
                                                 mode: routing.effectiveOutput,
                                                 scrollOffset: helpOverlay.scrollOffset)
                helpMaxScroll = rendered.maxScroll
                if helpOverlay.scrollOffset > helpMaxScroll { helpOverlay.scrollOffset = helpMaxScroll }
                out += rendered.ansi
                out += ANSICode.moveTo(row: frame.footerY, col: 3) + ANSICode.clearLine
                out += renderHelpFooterANSI(toast: toast, canScroll: helpMaxScroll > 0, maxWidth: footerW)
            } else {
                out += scene.render(frame: frame, snapshot: snap)
                // No persistent now-playing bar — playback (incl. live progress) lives on
                // the Now tab. Just the footer hint line at the bottom.
                // Footer = tab nav + the active scene's own keys + the always-on playback
                // globals (so shuffle/skip/volume are discoverable from any tab).
                out += ANSICode.moveTo(row: frame.footerY, col: 3) + ANSICode.clearLine
                if let t = toast {
                    // The toast borrows the footer line until it expires; an
                    // error too long for that line is a card above it instead,
                    // drawn after the scene so it sits on top (ErrorCard.swift).
                    let rendered = renderShellToast(t, frame: frame)
                    out += rendered.ansi
                    cardShowing = rendered.card
                    cardShowingID = rendered.card != nil ? toastEntry?.id : nil
                    cardRows = rendered.rows
                    cardRect = rendered.rect
                } else {
                    let globals = shellFooterGlobals(for: routing)
                    let footer = buildShellFooter(tabCount: tabs.count, sceneHint: scene.footerHint,
                                                  globals: globals, sceneCapturing: scene.capturesAllInput,
                                                  maxWidth: footerW)
                    out += "\(ANSICode.dim)\(footer)\(ANSICode.reset)"
                }
            }
            // The consent prompt draws over everything, help included, with
            // any Kitty cover taken off the screen under it (I2).
            out += promptArt.afterScene(promptShowing: promptPaint.generation != nil)
            out += promptPaint.ansi
            promptRows = promptPaint.rows
            // Synchronized output (terminals that don't support it ignore the
            // escapes): the clear-then-paint inside one frame can't tear.
            print("\u{1B}[?2026h" + out + "\u{1B}[?2026l", terminator: "")
            fflush(stdout)
            // What the frame now on screen shows of the prompt.
            promptArming.painted(promptPaint)
        }

        // Only with the frame on screen, and once every key typed before a
        // newly shown prompt has been dropped, may its keys answer it (B1).
        // A backlog longer than one pass keeps it unarmed into the next pass;
        // keys read meanwhile reach the unarmed prompt and do nothing.
        if promptArming.step(addConsentPrompt, read: { KeyPress.drainStep() }) { return }

        // 100ms input poll; on timeout, loop to pick up poller/inbox changes.
        guard let key = KeyPress.read(timeout: 0.1) else { continue }
        // Ignore stray SGR mouse traffic when mouse support is disabled.
        if case .mouse = key, !mouseEnabled { continue }

        // The consent prompt takes every key while it shows (Ctrl-C still
        // quits, below): only its own keys do anything, and only once it has
        // been painted (AddConsentPromptCenter.handle).
        if addConsentPrompt.isShowing, key != .ctrlC {
            if case .mouse = key { continue }
            addConsentPrompt.handle(key)
            needsRender = true
            continue
        }
        // Route `?` open, modal scroll/dismiss, and Ctrl-C through one pure step.
        switch stepHelpOverlay(&helpOverlay, key: key, sceneCapturing: scene.capturesAllInput,
                               maxScroll: helpMaxScroll, pageStep: max(1, frame.bodyHeight - 3)) {
        case .quit:
            return
        case .opened, .dismissed:
            invalidateArtOnSwitch()
            needsRender = true
            continue
        case .handled(let redraw):
            if redraw { needsRender = true }
            continue
        case .passthrough:
            if case .mouse = key {
                break
            }
            needsRender = true
        }

        // Optional SGR mouse events (clicks & scroll wheel): never switch tabs
        // or leak into text-input/modal scenes, drop events when a resize is
        // pending so stale pre-resize frames never hit-test, and skip redraws
        // on ignored hits.
        if case .mouse(let event) = key {
            // An error card on screen owns its cells: a click there dismisses
            // it, the wheel there does nothing, and neither reaches the rows
            // the card hides (ErrorCard.swift).
            // A resize pending means the card's cells are from a stale frame:
            // the shell's own step below defers the event then.
            switch errorCardMouse(event, cardRect: cardShowingID != nil && !terminalResized ? cardRect : nil) {
            case .dismiss:
                if let id = cardShowingID { status.dismiss(id: id) }
                cardShowing = nil
                cardShowingID = nil
                needsRender = true
                continue
            case .swallow:
                continue
            case .notOnCard:
                break
            }
            switch decideShellMouseAction(event: event, mouseEnabled: mouseEnabled,
                                          terminalResized: terminalResized,
                                          sceneCapturing: scene.capturesAllInput,
                                          activeScene: router.active, tabs: tabs, frame: frame) {
            case .ignore:
                break
            case .deferForResize:
                needsRender = true
            case .switchTab(let tabID):
                switchOrExplain(tabID)
                needsRender = true
            case .forwardToScene(let forwarded):
                switch scene.handleMouse(forwarded, frame: frame) {
                case .none:
                    break
                case .redraw:
                    needsRender = true
                case .push(let id):
                    if router.active == .library && id == .nowPlaying {
                        router.pushUnwindingIfUnderneath(id)
                    } else {
                        router.push(id)
                    }
                    invalidateArtOnSwitch()
                    needsRender = true
                case .pop:
                    status.stateChanged(); router.pop(); invalidateArtOnSwitch()
                    needsRender = true
                case .quit:
                    return
                }
            }
            continue
        }

        // Esc goes to an error card on screen before any scene sees it: it
        // dismisses the card and does nothing else. With no card, Esc means
        // what it always did (ErrorCard.swift).
        if shellEscDismissesCard(key: key, cardShowing: cardShowing), let id = cardShowingID {
            status.dismiss(id: id)
            cardShowing = nil
            cardShowingID = nil
            needsRender = true
            continue
        }

        // First decision, before anything else sees the key: typed Ctrl-C
        // quits from every scene through the same `return` as `q`, so the
        // exit `defer` runs once; raw-input scenes (filter/search) otherwise
        // get every key, unmediated.
        switch shellRoute(for: key, sceneCapturing: scene.capturesAllInput) {
        case .quit:
            return
        case .scene:
            switch scene.handle(key) {
            case .none, .redraw: break
            case .push(let id):
                if router.active == .library && id == .nowPlaying {
                    router.pushUnwindingIfUnderneath(id)
                } else {
                    router.push(id)
                }
                invalidateArtOnSwitch()
            case .pop: status.stateChanged(); router.pop(); invalidateArtOnSwitch()
            case .quit: return
            }
            continue
        case .globals:
            break
        }

        // 1) Globals (work in every non-capturing scene). Each runs on the serial
        //    action queue so the input loop never blocks on osascript; failures
        //    surface as a footer toast instead of vanishing into `try?`.
        if let action = resolveGlobalKey(key) {
            // Listening on this Mac: Space, < and > go to Companion's engine.
            if let op = listenGlobalOp(action), listen.refresh().holds {
                actions.run(listenGlobalLabel(op)) { try performListenGlobal(op, listen: listen) }
                continue
            }
            switch action {
            case .playPause:
                actions.run("Play/pause") {
                    // On the Mac DAC route a pause is a command too (M1).
                    appQueue.macRoute?.noteCommand(.pause)
                    // The SpanDAC branch is shared with the Now tab's control row.
                    try performSourceTransport(.playPause, routing: routing,
                        musicApp: { _ = try backend.runMusicBlocking("playpause") })
                }
            case .volumeUp, .volumeDown:
                // Coalesced: holding the key accumulates one delta, applied once.
                volumeDelta.add(action == .volumeUp ? 5 : -5)
                actions.run("Volume") {
                    let d = volumeDelta.take()
                    guard d != 0 else { return }
                    try globalVolume(d, routing: routing, backend: backend)
                }
            // next/prev drive the app-owned queue when one is active (the poller
            // can't rely on Music's queue post-26.x); otherwise Music's own controls.
            // step() commits the index before the play attempt, so a failed play
            // rolls the step back — otherwise the Up Next highlight desyncs from
            // the audio and every later next/prev walks from the wrong baseline.
            // (playQueueTrack is false only on an osascript ERROR, i.e. transient;
            // rolling back keeps the position honest and the next press retries.)
            case .next, .prev:
                let step = action == .next ? 1 : -1
                globalSkip(step, routing: routing,
                           musicTUI: { try musicTUISkip(step, backend: backend, appQueue: appQueue) },
                           run: { actions.run($0, $1) })
            case .shuffle:
                actions.run("Shuffle") {
                    // The global `z` shuffles the CURRENT collection, which in
                    // Bridge mode nothing here can name: `shufflePlayCurrent`
                    // reads `appQueue`, and no Bridge branch writes it. See the
                    // long note at NowPlayingScene's `.shuffle` case — same
                    // reason, same decision, deliberately still refused.
                    try routing.perform(.collectionShuffle,
                        musicApp: { try require(shufflePlayCurrent(backend: backend, appQueue: appQueue), "Shuffle failed.") },
                        source: { _ in throw bridgeNotWiredYet("Collection shuffle") },
                        unaffected: {})
                }
            case .switchScene(let n):
                if n >= 1 && n <= tabs.count { switchOrExplain(tabs[n - 1].id) }
            case .cycleTheme:
                let cycled = cycleThemeConfig(current: themeConfig,
                                              diskLoad: { themeStore.loadResult() },
                                              trueColor: trueColorEnabled,
                                              save: { themeStore.save($0) })
                themeConfig = cycled.next
                let artPath = (themeConfig.preset == .auto && trueColorEnabled && themeConfig.overrides.accent == nil)
                    ? (scenes[.nowPlaying] as? NowPlayingScene)?.activeArtworkPath(for: snap) : nil
                let artAccent = artworkAccentCache.accent(forPath: artPath)
                ActiveThemePalette.shared.set(resolveThemePalette(config: themeConfig,
                                                                  artworkAccent: artAccent,
                                                                  trueColor: trueColorEnabled))
                status.post(cycled.toast, error: cycled.isError, ttl: 4)
            case .help:
                break // handled ahead of globals by stepHelpOverlay
            case .quit:       return
            }
            continue
        }

        // 2) Tab cycles scenes; Shift-Tab cycles backwards.
        if case .char("\t") = key {
            if let idx = tabs.firstIndex(where: { $0.id == router.active }) {
                switchOrExplain(tabs[(idx + 1) % tabs.count].id)
            }
            continue
        }
        if case .shiftTab = key {
            if let idx = tabs.firstIndex(where: { $0.id == router.active }) {
                switchOrExplain(tabs[(idx + tabs.count - 1) % tabs.count].id)
            }
            continue
        }

        // The Return key (Option B §2.2): `o` on Now and Output goes back to
        // the saved output; MusicTUI stays paused (D-B4).
        if listenReturnKeyApplies(key, scene: router.active, capturing: scene.capturesAllInput) {
            actions.run("Output") {
                let outcome = try listen.returnToSavedOutput()
                status.post(outcome.line, ttl: 6)
                // Rate follow back on the Mac DAC route: Companion is told the
                // route is on again (the choice itself was never changed).
                if case .returned = outcome, macRouteState.chosen { macRoute.routeChanged(on: true) }
            }
            continue
        }

        // 3) Everything else (including Esc) goes to the scene; it decides whether
        //    Esc means an internal back (.redraw) or leaving the scene (.pop).
        switch scene.handle(key) {
        case .none, .redraw: break
        // `.push` is a scene's own play jumping to Now: that play already
        // cleared any won't-play message at its keypress, and what it posts
        // now is its own news, so the push does not clear it. `.pop` is the
        // person leaving, and does.
        case .push(let id):
            if router.active == .library && id == .nowPlaying {
                router.pushUnwindingIfUnderneath(id)
            } else {
                router.push(id)
            }
            invalidateArtOnSwitch()
        case .pop: status.stateChanged(); router.pop(); invalidateArtOnSwitch()
        case .quit: return
        }
    }
}

