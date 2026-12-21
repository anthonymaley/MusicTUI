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

/// Sets Music's AirPlay selection to exactly the named devices, by name.
/// A name Music no longer has is skipped (the read-back then says so); with
/// none found it changes nothing. Run inside `tell application "Music"`
/// (`AppleScriptBackend.runMusicBlocking`). Variable names avoid Music's own
/// terms (`active`, `left`, `name` and so on are taken).
func setAirPlayDevicesByNameScript(_ names: [String]) -> String {
    let list = names.map { "\"\(escapeAppleScriptString($0))\"" }.joined(separator: ", ")
    return """
    set wantedNames to {\(list)}
    set pickedDevices to {}
    repeat with oneName in wantedNames
        try
            set end of pickedDevices to (AirPlay device (contents of oneName))
        end try
    end repeat
    if (count of pickedDevices) > 0 then set current AirPlay devices to pickedDevices
    return (count of pickedDevices) as text
    """
}

/// Whether two AirPlay selections are the same devices, by name.
func sameAirPlaySelection(_ a: [String], _ b: [String]) -> Bool {
    Set(a) == Set(b) && a.count == b.count
}

/// Restores the AirPlay selection by name and verifies it, through `run`
/// (`(script) -> answer or nil`). The Mac DAC route has nothing to verify by
/// name: its choice is `mac-route.json`, which a session never writes.
func restoreAirPlaySelection(_ saved: ListenSavedRoute, run: (String) -> String?) -> ListenRouteRestore {
    if saved.macDACRoute { return .notChecked("the Mac DAC route") }
    guard !saved.airPlayNames.isEmpty else { return .notChecked("no AirPlay speakers were selected") }
    guard let now = parseSelectedAirPlayNameList(run(selectedAirPlayNamesScript())) else {
        return .notChecked("the AirPlay selection could not be read")
    }
    if sameAirPlaySelection(now, saved.airPlayNames) { return .verified }
    _ = run(setAirPlayDevicesByNameScript(saved.airPlayNames))
    guard let after = parseSelectedAirPlayNameList(run(selectedAirPlayNamesScript())) else {
        return .notChecked("the AirPlay selection could not be read")
    }
    return sameAirPlaySelection(after, saved.airPlayNames) ? .verified : .mismatch(found: after)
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
                let names = parseSelectedAirPlayNameList(run(selectedAirPlayNamesScript())) ?? []
                var dacName: String?
                if onRoute {
                    dacName = ((try? routing.dataClient().control.status())?.output?.name).flatMap { $0.isEmpty ? nil : $0 }
                }
                let display = onRoute ? (dacName ?? "your DAC")
                    : (names.isEmpty ? musicTUIOutputName : names.joined(separator: " + "))
                return ListenSavedRoute(outputMode: routing.mode.storedValue, macDACRoute: onRoute,
                                        airPlayNames: names, dacUID: nil, dacName: dacName,
                                        routingEpoch: routing.epoch, displayName: display)
            },
            restoreRoute: { restoreAirPlaySelection($0, run: run) },
            suspendRateFollow: {},
            resumeRateFollow: { _ in },
            takeRateFence: { try RateFence(lock: lock).beginHoldingLock(.pause, owner: owner).fence },
            writer: "\(surface.rawValue) \(getpid())")
        return ListenSessionController(store: store, ordering: routing, engine: { ListenWireClient.mac() },
                                       seams: seams, surface: surface)
    }
}
