// tools/music/Sources/Listen/ListenSessionLive.swift
//
// The production composition of `ListenSessionController`: the routing
// coordinator's ordering boundary and output lock, MusicTUI Companion on
// this Mac's socket, the pid-bound pause confirmation the Output tab already
// uses, and the AirPlay read-back by name. Tests never build this: they pass
// their own seams and a fake Companion's transport.
import Foundation

/// The AirPlay device names a `selectedAirPlayNamesScript()` answer lists, in
/// Music's order; nil for no answer (the read failed).
func parseSelectedAirPlayNameList(_ raw: String?) -> [String]? {
    guard let raw else { return nil }
    return raw.split(separator: asFieldSep).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
}

/// One AirPlay device selected or not, by name, as its OWN osascript call
/// (the repo's per-device form, never a batched list: the -50 rule in
/// SpeakersScene and RouteHealer). The device is resolved with `exists`
/// inside `try`, so a speaker Music no longer has answers "missing" instead of
/// failing the restore. Run inside `tell application "Music"`
/// (`AppleScriptBackend.runMusicBlocking`). Answers "ok", "missing" or
/// "failed". Variable names avoid Music's own terms.
func setAirPlayDeviceSelectedScript(_ name: String, selected: Bool) -> String {
    let esc = escapeAppleScriptString(name)
    return """
    try
        if exists AirPlay device "\(esc)" then
            set selected of AirPlay device "\(esc)" to \(selected)
            return "ok"
        end if
        return "missing"
    on error errorText
        return "failed"
    end try
    """
}

/// Whether two AirPlay selections are the same devices, by name.
func sameAirPlaySelection(_ a: [String], _ b: [String]) -> Bool {
    Set(a) == Set(b) && a.count == b.count
}

/// Restores the AirPlay selection by name and verifies it, through `run`
/// (`(script) -> answer or nil`): each saved speaker is selected first, one
/// call each, then each speaker not saved is deselected (so the selection is
/// never emptied on the way), then it is read back. A selection that could
/// not be read (at Start or now) is never mistaken for an empty one: it is an
/// incomplete restore. The Mac DAC route has nothing to verify by name: its
/// choice is `mac-route.json`, which a session never writes.
func restoreAirPlaySelection(_ saved: ListenSavedRoute, run: (String) -> String?) -> ListenRouteRestore {
    if saved.macDACRoute {
        // C-I5: a DAC is checked only by its identity. Without a UID (the
        // Companion's status names the DAC, not its UID), the route is said
        // to be unverified rather than assumed.
        return saved.dacUID == nil
            ? .notChecked("the DAC's identity isn't known", incomplete: true)
            : .notChecked("the Mac DAC route", incomplete: false)
    }
    guard let names = saved.airPlayNames else {
        return .notChecked("the selection couldn't be read when listening started", incomplete: true)
    }
    guard !names.isEmpty else { return .notChecked("no AirPlay speakers were selected", incomplete: false) }
    guard let now = parseSelectedAirPlayNamesStrict(run(selectedAirPlayNamesStrictScript())) else {
        return .notChecked("the selection couldn't be read", incomplete: true)
    }
    if sameAirPlaySelection(now, names) { return .verified }
    var missing: [String] = []
    var failed: [String] = []
    for name in names where !now.contains(name) {
        switch run(setAirPlayDeviceSelectedScript(name, selected: true))?
            .trimmingCharacters(in: .whitespacesAndNewlines) {
        case "ok"?: break
        case "missing"?: missing.append(name)
        // Gemini O4: there but refused (a sleeping speaker), or no answer.
        default: failed.append(name)
        }
    }
    if let middle = parseSelectedAirPlayNamesStrict(run(selectedAirPlayNamesStrictScript())),
       middle.contains(where: names.contains) {
        for extra in middle where !names.contains(extra) {
            _ = run(setAirPlayDeviceSelectedScript(extra, selected: false))
        }
    }
    guard let after = parseSelectedAirPlayNamesStrict(run(selectedAirPlayNamesStrictScript())) else {
        return .notChecked("the selection couldn't be read back", incomplete: true)
    }
    return sameAirPlaySelection(after, names) ? .verified : .mismatch(found: after, missing: missing, failed: failed)
}

extension ListenSessionController {
    /// One per process. `surface` names the writer; `afterReturn` (the TUI)
    /// runs outside the fence once a Return has finished, to tell Companion
    /// the Mac DAC route is on again.
    static func live(routing: RoutingCoordinator, surface: InvocationSurface,
                     backend: AppleScriptBackend = AppleScriptBackend()) -> ListenSessionController {
        let store = ListenSessionStore(path: routing.listenStore?.path
                                       ?? ListenSessionStore(beside: PlaybackModeStore()).path)
        let lock = routing.outputLock ?? OutputLock(path: PlaybackModeStore().lockPath)
        let owner = "listen-\(RateFence.newOwnerID())"
        let run: (String) -> String? = { try? backend.runMusicBlocking($0, timeout: 8) }
        let seams = ListenSessionSeams(
            outputIsMusicTUI: { routing.effectiveOutput == .musicApp && routing.playOutMode == nil },
            confirmMusicTUIPaused: liveMusicAppPauseConfirmation,
            readRoute: {
                let onRoute = routing.macRouteStore.isOn
                // Nil when the read failed: never confused with no speakers.
                let names = parseSelectedAirPlayNamesStrict(run(selectedAirPlayNamesStrictScript()))
                var dacName: String?
                if onRoute {
                    dacName = ((try? routing.dataClient().control.status())?.output?.name).flatMap { $0.isEmpty ? nil : $0 }
                }
                let display = onRoute ? (dacName ?? "your DAC")
                    : ((names ?? []).isEmpty ? musicTUIOutputName : (names ?? []).joined(separator: " + "))
                return ListenSavedRoute(outputMode: routing.mode.storedValue, macDACRoute: onRoute,
                                        airPlayNames: names, dacUID: nil, dacName: dacName,
                                        routingEpoch: routing.epoch, displayName: display)
            },
            restoreRoute: { restoreAirPlaySelection($0, run: run) },
            suspendRateFollow: {},
            resumeRateFollow: { _ in },
            takeRateFence: { try RateFence(lock: lock).beginHoldingLock(.pause, owner: owner).fence },
            // S2 (c): no Companion PROCESS (LaunchServices). The socket file
            // is not evidence: a crash leaves it behind (G-B1).
            companionAbsent: { !routing.macStarter.isRunning },
            writer: "\(surface.rawValue) \(getpid())")
        return ListenSessionController(store: store, ordering: routing, engine: { ListenWireClient.mac() },
                                       seams: seams, surface: surface)
    }
}
