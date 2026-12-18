# Architecture

How MusicTUI is put together, and why several obvious alternatives were rejected.
Written for anyone reading the source for the first time, or considering a
contribution.

Measurements in this document were taken on 2026-12-18 against the tree at
`concert/companion-name` (`v3.29.0` + companion rename). They will drift.

## The shape of it

```
tools/music/Sources/            200 files, 67,703 lines
├── Music.swift                 CLI entry point, 30 subcommands, --version
├── StatusReporter.swift        --verbose diagnostics on stderr
├── Commands/     40 files     11,015 lines   CLI subcommands, bridge dispatch, bounded play, queue runner
├── TUI/         122 files     50,491 lines   tabbed terminal UI, Companion link/pairing, routing coordinator
│   └── Shell/                                scenes (Now, Discover, Library, Playlists, Radio, Output), queues
├── Backends/     14 files      2,441 lines   AppleScript, REST, AirPlay verification, EQ, tripwire
├── PlaySync/      9 files      1,752 lines   durable play-count journal + Music.app writer
├── DJ/            8 files      1,242 lines   on-device Apple Intelligence DJ (FoundationModels)
├── Auth/          3 files        347 lines   MusicKit ES256 JWT + localhost user-token flow
└── Models/        2 files        312 lines   output formatting + local result cache

tools/music/Tests/              335 files, 104,381 lines, 5,282 tests
```

Everything is one Swift package with a single external dependency,
[swift-argument-parser](https://github.com/apple/swift-argument-parser). There is no
TUI framework, no code generation, and no runtime requirement for the user beyond
macOS 14 (macOS 26+ with Apple Intelligence for the on-device DJ).

## Three transports, and how the choice gets made

Communication with Apple Music goes through one of three transports:

1. **`AppleScriptBackend`** (`Backends/AppleScriptBackend.swift`) spawns
   `/usr/bin/osascript` and pipes AppleScript source to it. This is the route to
   local `Music.app` control: playback transport, AirPlay device routing and
   per-device volume, the equalizer (via Accessibility UI scripting), and bulk
   library reads. Every script runs on a dedicated Dispatch queue (never Swift's
   cooperative pool) under `ScriptExitArbiter`, a watchdog that terminates a hung
   `osascript` rather than letting a dying AirPlay device wedge the UI.

2. **MusicTUI Companion transport** (`TUI/SpanDACLink.swift`,
   `TUI/SpanDACDiscovery.swift`, `TUI/BridgeMusicProvider.swift`,
   `TUI/MacSpanDACStarter.swift`) talks to the signed native **MusicTUI Companion**
   app on Mac, iPhone, or iPad (internal identifiers retain the legacy `SpanDAC` /
   `bridge` names for wire and config compatibility). On this Mac it speaks
   line-delimited JSON over a local socket; across the LAN to a paired iPhone or
   iPad it resolves Bonjour to a numeric address and opens a mutually authenticated
   **TLS 1.2 ECDHE-PSK (`0xCCAC`)** connection, verifying the negotiated suite
   after `.ready` and failing closed on any downgrade or refusal. Because the
   Companion app is a signed native app bundle using Apple's `MusicKit`, it serves
   catalog search, Discover, library reads, library-clean playback on Companion
   output (while MusicTUI output still uses add-then-play or Discover cleanup),
   per-song Mac USB DAC sample-rate switching, and remote iOS/iPadOS DAC playback
   (requiring MusicTUI Companion on this Mac first) without requiring the user to
   hold a $99/yr Apple Developer account.

3. **`RESTAPIBackend`** (`Backends/RESTAPIBackend.swift`) talks directly to the
   Apple Music REST API over HTTPS using a user-supplied MusicKit `.p8` key
   (ES256 JWT via `CryptoKit`) and browser-acquired user token. This optional
   self-hosted path serves catalog search, playlist listing/creation/add (delete
   and remove stay on AppleScript), and discovery without the Companion app.

Two independent selection axes govern behavior (`TUI/DataProviderSelection.swift`,
`TUI/PlaybackModeStore.swift`): **data source** (local/web vs. Companion) and
**output** (local MusicTUI/`Music.app`, Mac DAC route, or a paired iPhone/iPad
Companion). A cross-process lock (`TUI/OutputLock.swift`) prevents TUI Output
switches and CLI commands from racing.

## The TUI

`TUI/Shell/` is a tabbed shell. Each tab is a *scene* conforming to the `Scene`
protocol in `TUI/Shell/Scene.swift`:

```swift
protocol Scene: AnyObject {
    var id: SceneID { get }
    var tabTitle: String { get }
    var capturesAllInput: Bool { get }
    func tick(snapshot: NowPlayingSnapshot) -> Bool
    func render(frame: ShellFrame, snapshot: NowPlayingSnapshot) -> String
    func handle(_ key: KeyPress) -> SceneAction
    func artPlacementsInvalidated()
}
```

A scene draws only into the body region it is handed. It never touches the tab bar,
the chrome, or the now-playing footer. It returns a `SceneAction` rather than
mutating shell state directly.

`PlaybackPoller` runs on its own thread and publishes immutable snapshots. Scenes
never block the input loop on an `osascript` or network round-trip; actions go
onto a serial queue. Keys are read from a single UI thread, which keeps escape
sequence disambiguation safe without a lock.

Cover art degrades through a ladder: Kitty graphics protocol for true pixels
(Kitty, WezTerm, Ghostty, iTerm2 3.5+), then `chafa` half-blocks, then monochrome
blocks, then a generated gradient. Art is decoration, so failures never surface
errors to the user.

## On-device DJ and PlaySync

- **Apple Music DJ (`DJ/`):** `DJBoxModel` is a pure state machine keyed by
  monotonic request IDs so stale model replies never hijack a newer prompt.
  `DJAppleBackend` weak-links Apple's on-device `FoundationModels` inside
  `#if canImport(FoundationModels)` and `@available(macOS 26, *)`, keeping the
  package floor at macOS 14. The response schema is built at runtime via
  `DynamicGenerationSchema` rather than `@Generable`/`@Guide` compiler macros so
  Homebrew bottle builds succeed across Xcode toolchains.
- **PlaySync (`PlaySync/`):** Records completed library plays from Companion back
  into `Music.app` (`play count` and `last played`) through a durable on-disk
  journal (`DurableFile.swift`, `PlaySyncJournal.swift`) and a scoped
  `ScriptingBridge` writer (`ScriptingBridgeSession.swift`).

## What binds this to Apple

Beyond `Foundation`, `Darwin`, and `ArgumentParser`, **16 distinct source files**
import Apple system frameworks:

| Framework | Files | Purpose |
|---|---|---|
| `CryptoKit` | `Auth/JWTGenerator.swift`, `TUI/LibraryArtworkWire.swift`, `TUI/Shell/LibraryCoverFetcher.swift`, `TUI/SpanDACPairing.swift` | ES256 MusicKit JWT signing, artwork cache hashing, pairing crypto |
| `Network` | `Backends/SpeakerIPResolver.swift`, `TUI/SpanDACDiscovery.swift`, `TUI/SpanDACLink.swift`, `TUI/SpanDACPairingSession.swift` | AirPlay address resolution, Bonjour discovery, TLS 1.2 ECDHE-PSK transport |
| `Security` + `dnssd` | `TUI/SpanDACLink.swift` | TLS cipher-suite verification (`0xCCAC`), Bonjour address resolution |
| `CoreGraphics` + `ImageIO` | `TUI/KittyGraphics.swift`, `TUI/NowPlayingTUI.swift` | Decoding/encoding cover art to PNG for the Kitty graphics protocol |
| `SystemConfiguration` | `TUI/Shell/SpeakersScene.swift`, `TUI/SpanDACDiscovery.swift` | Local Mac display name & network context |
| `ScriptingBridge` | `PlaySync/ScriptingBridgeSession.swift`, `TUI/MusicAppPauseConfirm.swift` | Play-count writes and pause confirmation against `Music.app` |
| `AppKit` | `TUI/MacSpanDACStarter.swift` | LaunchServices discovery and launch of the Mac Companion app |
| `FoundationModels` | `DJ/DJAppleBackend.swift` | Weak-linked on-device Apple Intelligence DJ (macOS 26+) |
| `os` | `PlaySync/MusicPlayCountWriter.swift` | Structured system logging |

External binaries invoked: `osascript`, `open`, `netstat`, `chafa`, `/usr/bin/log`
(`TUI/MacRouteDecoderFeed.swift`), and `python3` for the localhost MusicKit JS
auth callback server.

## Testing

5,282 tests (104,381 lines across 335 test files) run in CI on pushes to `main`
and pull requests targeting `main` (`.github/workflows/ci.yml`). They cover
parsers, AirPlay verification, Companion protocol/TLS policy/licensing caches,
queue state transitions, layout math, key disambiguation, DJ request isolation,
and PlaySync journaling.

CI runs ordinary `swift test` without overriding `HOME`. Instead, tests isolate
state through injected temporary stores, test doubles, and `ExternalCallTripwire`
(which, when armed, traps stray AppleScript, HTTP, and application-launch calls).
TLS and pairing tests (`SpanDACLinkTests.swift`,
`SpanDACPairingSessionTests.swift`) bind local loopback `NWListener` instances
in-process, and cache-isolation tests inspect `~/.config/music` timestamps
without mutating user configuration. No test drives live audio playback, real
companion sockets, or Keychain.

**What the tests cannot cover** is the boundary to real `Music.app`, real AirPlay
receivers, and real DAC hardware. A green suite has repeatedly coexisted with a
broken live behavior because the defect lived in Apple's runtime rather than our
logic. See [`docs/platform-notes.md`](docs/platform-notes.md). Anything touching
playback gets verified against real `Music.app` and hardware before release.

## Rejected alternatives

- **Embedding `MusicKit` directly in the CLI binary:** Does not survive Homebrew
  ad-hoc rebuilds and entitlements. Solved instead by keeping the CLI lean and
  pairing it with the signed native **MusicTUI Companion** app.
- **MediaRemote and other private frameworks:** Would recover now-playing metadata
  lost to `-1728` on non-library tracks, but is private, unstable across macOS
  releases, and unshippable. Rejected.
- **Driving `music.apple.com` in a hidden browser or extracting Widevine CDMs:**
  AAC-only (no lossless/Atmos), no AirPlay control, no DAC rate switching,
  fragile against Apple web/DRM changes, and ToS-hostile. Rejected.
- **Scraping `music.apple.com` JS bundles for Apple's web developer token:**
  Fragile and violates Apple's terms. Rejected.
- **Rewriting in Rust or Go:** Rejected on measurement and platform synergy.
  Binary startup is ~0 ms while the first Apple Event to `Music.app` costs ~90 ms
  (+ ~50 ms `osascript`), so every language waits the same ~150 ms. Meanwhile
  Swift gives direct, zero-FFI access to `FoundationModels`, `Network.framework`,
  `CryptoKit`, `CoreGraphics`, and shares one language with the macOS/iOS
  Companion apps.
- **Keychain for CLI REST credentials:** Rejected in favor of `0600` files under
  `~/.config/music/` (`aws`/`gh` convention). Ad-hoc signed Homebrew rebuilds
  break Keychain ACLs and SSH sessions often have a locked login keychain.

## Known rough edges

Stated plainly, because they are the first things a contributor will notice:

- **Large scene files need splitting:** `TUI/Shell/LibraryScene.swift` (4,226
  lines), `SpeakersScene.swift` (2,621 lines), `PlaylistsScene.swift` (2,540
  lines), `StationSearchSource.swift` (2,309 lines), `DiscoverScene.swift`
  (1,798 lines), and `NowPlayingScene.swift` (1,610 lines) have grown well past
  ideal single-file size.
- **The AppleScript boundary is still stringly typed:** 146 `runMusic` /
  `runMusicBlocking` call sites build AppleScript as string literals and hand-parse
  delimited text. Batching Apple Events remains a manual optimization per call
  site (~90 ms first event vs. ~7 ms per extra property).
- **Untyped dictionaries across wire boundaries:** Roughly 337 `[String: Any]`
  occurrences remain across REST and Companion JSON handling; migrating toward
  typed `Codable` DTOs is incremental ongoing work.
- **Bounded CLI playback relies on detached helpers:** CLI album/song plays use
  temporary playlists cleaned up by a detached `WatchContainer` helper, and the
  Mac DAC route uses a detached `__run-queue` process (`RunQueue`) to track
  per-song sample-rate transitions when the CLI exits.

## Contributing

See [`CONTRIBUTING.md`](CONTRIBUTING.md).
