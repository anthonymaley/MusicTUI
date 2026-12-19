// tools/music/Sources/Integrations/PlaybackIntegrations.swift
import Foundation

/// Background coordinator for opt-in playback integrations (Last.fm scrobbling
/// and Discord Rich Presence), fed directly from `PlaybackPoller.onPoll`.
///
/// Key guarantees:
/// - **Off by default:** when neither integration is enabled at startup, `observe`
///   is an O(1) no-op with zero queues, zero threads, zero sockets, and zero HTTP.
/// - **Live config transitions (B2):** atomic startup load+fingerprint, explicit
///   disable/re-enable/credential-rotation/account-switch transitions, and
///   monotonic generation binding so queued Last.fm and Discord observations from
///   an older config generation can never publish under revoked or new credentials.
/// - **Non-blocking admission & bounded shutdown (B1, B4):** persistence runs
///   outside the coordinator's admission lock with bounded lock timeouts; `stop()`
///   marks the Last.fm worker terminally shut down (zero subsequent HTTP calls),
///   finalizes playback accounting, cancels in-flight HTTP, and waits boundedly
///   for Discord cleanup on its independent queue.
final class PlaybackIntegrations {
    let isEnabledAtStartup: Bool

    private let configStore: ScrobbleConfigStore?
    private let lock = NSLock()
    private let now: () -> Date

    private var currentConfig: ScrobbleConfig
    private var lastConfigFingerprint: SafePrivateFile.FileFingerprint?
    private var lastfmGeneration: UInt64 = 0
    private var discordGeneration: UInt64 = 0
    private var stopped = false

    private var tracker: ScrobbleTracker
    private let lastfmQueue: DispatchQueue?
    private let discordQueue: DispatchQueue?
    private let lastfm: LastFMScrobbleWorker?
    private let discord: DiscordRPCWorker?

    init(config: ScrobbleConfig,
         configStore: ScrobbleConfigStore? = nil,
         initialFingerprint: SafePrivateFile.FileFingerprint? = nil,
         lastFMClient: LastFMClient = .live,
         queueStore: ScrobbleQueueStore = .live,
         discordTransport: DiscordIPCTransport = UnixDiscordIPCTransport(),
         now: @escaping () -> Date = { Date() }) {
        self.configStore = configStore
        self.currentConfig = config
        self.lastConfigFingerprint = initialFingerprint ?? configStore?.fingerprint()
        self.now = now
        self.tracker = ScrobbleTracker(accountID: config.isLastFMReady ? config.lastfmAccountID : "")

        let lastfmReady = config.isLastFMReady
        let discordReady = config.isDiscordReady
        self.isEnabledAtStartup = lastfmReady || discordReady

        if self.isEnabledAtStartup {
            // Create both independent lanes whenever either integration starts enabled
            // so live config edits can cleanly disable and re-enable either integration.
            self.lastfmQueue = DispatchQueue(label: "musictui.integrations.lastfm", qos: .utility)
            self.lastfm = LastFMScrobbleWorker(config: config, client: lastFMClient,
                                               queueStore: queueStore, now: now)
            self.discordQueue = DispatchQueue(label: "musictui.integrations.discord", qos: .utility)
            self.discord = DiscordRPCWorker(config: config, transport: discordTransport, now: now)
        } else {
            self.lastfmQueue = nil
            self.lastfm = nil
            self.discordQueue = nil
            self.discord = nil
        }
    }

    var isEnabled: Bool {
        lock.lock(); defer { lock.unlock() }
        return !stopped && (currentConfig.isLastFMReady || currentConfig.isDiscordReady)
    }

    static func live(configStore: ScrobbleConfigStore = .live) -> PlaybackIntegrations {
        let (result, fp) = configStore.loadWithFingerprint()
        return PlaybackIntegrations(config: result.effectiveConfig,
                                    configStore: configStore,
                                    initialFingerprint: fp)
    }

    private func isDiscordGenerationCurrent(_ gen: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !stopped && gen == discordGeneration
    }

    /// Observe one real `PlaybackPoller` poll outcome. Timestamps immediately at
    /// ingestion; disk persistence runs outside `lock` so a contended queue lock
    /// never blocks `stop()`.
    func observe(_ outcome: PollOutcome) {
        guard isEnabledAtStartup else { return }
        let stamp = now()

        var scrobbleToPersist: [PendingScrobble] = []
        var nowPlayingTracks: [ScrobbleTrack] = []
        var lastfmDispatch: (DispatchQueue, LastFMScrobbleWorker, UInt64)? = nil

        lock.lock()
        guard !stopped else {
            lock.unlock()
            return
        }

        reloadConfigLockedIfChanged()

        let cfg = currentConfig
        let gen = lastfmGeneration
        let dGen = discordGeneration

        var events: [ScrobbleEvent] = []
        if cfg.isLastFMReady {
            events = tracker.observe(outcome, now: stamp)
        }

        if cfg.isLastFMReady, let lq = lastfmQueue, let worker = lastfm {
            for event in events {
                switch event {
                case .scrobble(let pending):
                    scrobbleToPersist.append(pending)
                case .updateNowPlaying(let track):
                    nowPlayingTracks.append(track)
                }
            }
            lastfmDispatch = (lq, worker, gen)
        }

        if cfg.isDiscordReady, let dq = discordQueue, let rpc = discord {
            dq.async { [weak self] in
                guard let self, self.isDiscordGenerationCurrent(dGen) else { return }
                rpc.observe(outcome, at: stamp, isStillValid: { [weak self] in
                    self?.isDiscordGenerationCurrent(dGen) ?? false
                })
            }
        }
        lock.unlock()

        // Persist newly eligible scrobbles OUTSIDE coordinator lock with bounded lock wait (B4),
        // then enqueue Last.fm delivery so `flushOneBatch` always sees what was just persisted.
        if let (lq, worker, dispatchGen) = lastfmDispatch {
            for pending in scrobbleToPersist {
                _ = worker.persistScrobble(pending, at: stamp, lockTimeoutSeconds: 0.25)
            }
            lq.async {
                for track in nowPlayingTracks {
                    worker.sendNowPlaying(track, expectedGeneration: dispatchGen)
                }
                worker.flushOneBatch(expectedGeneration: dispatchGen)
            }
        }
    }

    /// Finalize playback accounting, permanently disable further Last.fm HTTP delivery,
    /// cancel in-flight HTTP, persist any newly eligible play with a bounded lock wait,
    /// and clear Discord presence within `timeout`.
    func stop(timeout: TimeInterval = 1.5) {
        guard isEnabledAtStartup else { return }
        let deadline = ProcessInfo.processInfo.systemUptime + max(0.1, timeout)
        let stamp = now()

        lock.lock()
        guard !stopped else {
            lock.unlock()
            return
        }
        stopped = true
        lastfmGeneration &+= 1
        discordGeneration &+= 1
        reloadConfigLockedIfChanged(isShuttingDown: true)
        let shouldPersistLastFM = currentConfig.isLastFMReady
        let finalScrobble: PendingScrobble? = shouldPersistLastFM ? tracker.finalize(at: stamp) : nil
        let worker = lastfm
        let dq = discordQueue
        let rpc = discord
        lock.unlock()

        // 1. Terminally shut down Last.fm HTTP FIRST so no queued closure can start a fresh request (B1).
        worker?.shutdownWorker()

        // 2. Persist finalized/buffered eligible scrobbles ONLY when Last.fm is still ready after the
        // final config reload, with a tightly bounded lock wait (<= 0.25s) (B4).
        if shouldPersistLastFM, let worker {
            let persistBudget = min(0.25, max(0.05, (deadline - ProcessInfo.processInfo.systemUptime) / 3.0))
            if let finalScrobble {
                _ = worker.persistScrobble(finalScrobble, at: stamp, lockTimeoutSeconds: persistBudget)
            } else {
                _ = worker.drainUnpersistedBuffer(at: stamp, lockTimeoutSeconds: persistBudget)
            }
        }

        // 3. Clear Discord presence & disconnect within the remaining bounded deadline.
        if let dq, let rpc {
            let remaining = max(0.05, deadline - ProcessInfo.processInfo.systemUptime)
            let done = DispatchSemaphore(value: 0)
            dq.async {
                rpc.stop()
                done.signal()
            }
            _ = done.wait(timeout: .now() + remaining)
        }
    }

    /// Synchronously wait for both independent worker queues to drain (tests only).
    func waitUntilIdle() {
        lastfmQueue?.sync {}
        discordQueue?.sync {}
    }

    /// Re-read `scrobble.json` if its lstat fingerprint changed (called under `lock`).
    private func reloadConfigLockedIfChanged(isShuttingDown: Bool = false) {
        guard let store = configStore else { return }
        let fp = store.fingerprint()
        guard fp != lastConfigFingerprint else { return }

        let (loaded, exactFP) = store.loadWithFingerprint()
        lastConfigFingerprint = exactFP
        let next = loaded.effectiveConfig
        let prev = currentConfig
        guard next != prev else { return }
        currentConfig = next

        // Explicit Last.fm transitions: advance `lastfmGeneration` ONLY when Last.fm
        // enablement, credentials, or account identity actually changed (I1), so Discord-only
        // toggles never discard in-flight Last.fm responses or queued Now Playing updates.
        let lastfmChanged = next.lastfmEnabled != prev.lastfmEnabled
            || next.lastfmAPIKey != prev.lastfmAPIKey
            || next.lastfmAPISecret != prev.lastfmAPISecret
            || next.lastfmSessionKey != prev.lastfmSessionKey
            || next.lastfmUsername != prev.lastfmUsername
        if lastfmChanged {
            lastfmGeneration &+= 1
            let lastfmIdentityChanged = next.isLastFMReady != prev.isLastFMReady
                || next.lastfmAccountID != prev.lastfmAccountID
            if lastfmIdentityChanged {
                tracker = ScrobbleTracker(accountID: next.isLastFMReady ? next.lastfmAccountID : "")
            }
            lastfm?.updateConfig(next, generation: lastfmGeneration)
        }

        // Explicit Discord transitions: invalidate queued/in-flight observations synchronously via
        // `discordGeneration` and update worker on disable, re-enable, or client ID change.
        let discordChanged = next.isDiscordReady != prev.isDiscordReady
            || next.discordClientID != prev.discordClientID
        if discordChanged {
            discordGeneration &+= 1
            if !isShutDownOrShuttingDown(isShuttingDown), let dq = discordQueue, let rpc = discord {
                dq.async {
                    rpc.updateConfig(next)
                }
            }
        }
    }

    private func isShutDownOrShuttingDown(_ isShuttingDown: Bool) -> Bool {
        stopped || isShuttingDown
    }
}
