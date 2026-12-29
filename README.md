# Apple Music TUI and CLI for macOS

```
     ___              __        __  ___         _
    / _ | ___  ___   / /__     /  |/  /_ _____ (_)___
   / __ |/ _ \/ _ \ / / -_)   / /|_/ / // (_-</ / __/
  /_/ |_/ .__/ .__/_/\__/   /_/  /_/\_,_/___/_/\__/
       /_/  /_/

          Terminal UI and CLI for Apple Music on macOS
```

**Site: [musictui.com](https://musictui.com/).** Demo video, feature tour, install guide.

[![CI](https://github.com/anthonymaley/musictui/actions/workflows/ci.yml/badge.svg)](https://github.com/anthonymaley/musictui/actions/workflows/ci.yml)
![Building since March 2026](https://img.shields.io/badge/building_since-March_2026-blue)
![Commits](https://img.shields.io/github/commit-activity/t/anthonymaley/musictui)
![Release](https://img.shields.io/github/v/release/anthonymaley/musictui)
![Platform](https://img.shields.io/badge/platform-macOS-lightgrey)

![Apple Music TUI demo](media/demo.gif)

Your Apple Music audio system in the terminal — native playback with Apple Music lossless support, verified multi-room AirPlay routing, AirPods switching, library browsing (with `All → 12″/EP → Albums` artist filtering), playlists, radio stations, a venue equalizer, and an on-device Apple Intelligence DJ. Cover art renders as true pixels on Kitty, WezTerm, Ghostty, and iTerm2.

Zero browser engine, zero DRM hacks, zero background daemon, and scriptable `--json` output across the CLI.

```bash
music                              # the tabbed TUI
music play --album "Kid A"         # play an album (bounded; needs Autoplay off)
music speaker kitchen 60           # route to a speaker, set its volume, verify the session
music search "deep house 2026"     # search the full catalog (MusicTUI Companion or REST API)
music eq Nightclub                 # venue EQ preset
```

An optional [Claude Code plugin](#claude-code-plugin-optional) adds natural-language control and a zero-token status line on top of the same `music` CLI.

## Three Ways to Run It

| Tier | What it gives you | Setup |
|------|-------------------|-------|
| **1. Free CLI + TUI** (`music`) | Native `Music.app` playback (with Apple Music lossless support), full Library browsing (`All / 12″·EP / Albums`), playlists, verified multi-room AirPlay, AirPods, venue EQ, radio favorites, scriptable `--json` CLI, optional Claude Code plugin | Apple Silicon with macOS 15+: `brew install anthonymaley/musictui/musictui`. Intel Macs or macOS 14: the [install script](#intel-macs-and-macos-14) (no Apple Developer account; Automation permission required, Accessibility for EQ/Genius) |
| **2. MusicTUI Companion** *(optional, coming soon)* | Full Apple Music catalog search, Discover / For You, library-clean catalog playback when using Companion output, per-song USB DAC sample-rate switching on Mac, encrypted iPhone/iPad DAC endpoints, and catalog artist mixes in the on-device DJ | Signed native Mac / iPhone / iPad companion app *(coming soon)* — **$12 one-time** via Polar (3 Macs + paired iPhone/iPad, all v1.x updates) with an auto-starting **14-day free trial** (no email or card, **no $99/yr Apple Developer account**) |
| **3. Self-Hosted REST API** *(advanced)* | Direct catalog search, playlist listing/creation/add, and discovery over Apple's REST API without the Companion app | Bring your own Apple Developer account ($99/yr) + MusicKit `.p8` key ([setup below](#self-hosted-rest-api-advanced)) |

## Install

### Homebrew (Apple Silicon, macOS 15 or later)

On an Intel Mac or macOS 14, use the [install script](#intel-macs-and-macos-14) instead.

```bash
brew install anthonymaley/musictui/musictui
```

That installs the `music` binary and `chafa` (cover-art fallback for terminals without Kitty graphics). Homebrew installs a prebuilt `music`, so MusicTUI itself isn't compiled on your Mac.

Everything in Tier 1 works with no Apple Developer account once Automation permission is granted for your terminal (and Accessibility permission if you use `music eq` or Genius Shuffle).

### Intel Macs and macOS 14

Use the install script here instead of Homebrew. It builds MusicTUI from source, so install the latest Xcode or Command Line Tools your Mac supports first (`xcode-select --install`). The oldest version we've built this release with is Xcode 16.4.

```bash
git clone https://github.com/anthonymaley/MusicTUI.git
cd MusicTUI
scripts/install.sh
```

It installs `music` in `~/.local/bin` and tells you if that folder isn't on your `PATH`. To update, run `git pull` and then `scripts/install.sh` again from the `MusicTUI` folder.

Homebrew has no prebuilt `chafa` for these Macs, so `brew install` may first compile `chafa` and many of its dependencies, and Homebrew no longer supports Intel Macs. Without `chafa`, terminals that can't show pixel artwork use simpler blocks. We haven't built or run the current release on an Intel Mac or on macOS 14.

### MusicTUI Companion (optional, coming soon — no $99 Apple Developer account)

Apple restricts native MusicKit tokens to signed app bundles distributed under a paid Apple Developer membership. **MusicTUI Companion** *(coming soon)* is the signed native companion app for Mac, iPhone, and iPad — **$12 one-time** via Polar (covers **3 Macs + paired iPhone/iPad** and all v1.x updates) — so you do not need your own $99/year Apple Developer account.

- **14-day free trial:** starts automatically on first launch of Companion on your Mac with no account, email, or credit card. When a trial ends without a licence, the free **MusicTUI** CLI and TUI keep working forever and fall back cleanly to the local MusicTUI output.
- **Offline-friendly:** activation verifies once online (with self-serve deactivation across up to 3 Macs); an activated Mac is never hard-locked for being offline.

Companion on Mac will provide catalog access without your own developer key and automatic USB DAC sample-rate switching. A paired iPhone or iPad will let you play music through that device and its connected DAC.

With **MusicTUI Companion** (coming soon) paired from the TUI's **Output** tab, you get:

- **Catalog search & Discover without a developer key** — search the Apple Music catalog, browse For You rails and charts, and play catalog/Discover content without adding tracks to your library when playing on a paired **MusicTUI Companion** iPhone/iPad output.
- **Per-song USB DAC sample-rate switching on Mac** — choose **MusicTUI Companion on this Mac** with a USB DAC connected, and MusicTUI plays through Apple's Music app while Companion switches your DAC's hardware sample rate to match each song as it starts (`96 kHz · own rate`, or `converted to 192 kHz: DAC limit`), restoring your DAC rate when you leave.
- **iPhone & iPad DAC endpoints** — control native Apple Music playback on a paired iPhone or iPad connected to a DAC over mutually authenticated local TLS (`TLS 1.2 ECDHE-PSK`) — requires MusicTUI Companion on this Mac first. Plays on the iPhone or iPad are not added to the play counts in Apple's Music player.
- **Catalog artist mixes in the Apple Music DJ** — ask the Now-tab DJ for an artist mix across up to 25 albums on macOS 26+ (on-device `FoundationModels`, no cloud API key; requires Companion data and Companion output, not MusicTUI or the Mac DAC route).

See [docs/guide.md](docs/guide.md#musictui-companion) for data source vs. output routing, CLI flag boundaries, [Mac USB DAC route details](docs/guide.md#mac-usb-dac-route), [iPhone and iPad endpoints](docs/guide.md#iphone-and-ipad-endpoints), and known limits.

### Claude Code plugin (optional)

Adds natural-language control (`/music`) and a zero-token status line on top of the same `music` CLI. Everything else works without it.

```bash
# Add the marketplace
/plugin marketplace add anthonymaley/musictui

# Install the plugin
/plugin install music@musictui
```

**Claude Desktop App (Cowork):** Click **+** next to the prompt box → **Plugins** → **Add plugin** → select **Apple Music**.

If you installed via the plugin rather than Homebrew, build the CLI once (needs a recent Xcode or Command Line Tools):

```bash
# The trailing version segment changes on each plugin update
cd ~/.claude/plugins/cache/musictui/music/*/
scripts/install.sh
```

**Update plugin:** `claude plugin update music@musictui` (or Desktop → Manage plugins → Update), then re-run `scripts/install.sh` if not using Homebrew.

**Uninstall:**

```bash
brew uninstall musictui                   # if installed via Homebrew
claude plugin uninstall music@musictui    # if using the Claude Code plugin
rm -f ~/.local/bin/music ~/.local/bin/music-statusline
rm -rf ~/.config/music
```

Venue EQ presets created in Music (Nightclub, Dungeon, …) live in Music's own Equalizer; remove them with `music eq remove-pack` before uninstalling or delete them in Music.

---

## Apple Music TUI

Run bare `music` in a real terminal (requires a TTY). Cover art renders as true pixels on Kitty, WezTerm, Ghostty, and iTerm2 3.5+, falling back to `chafa` half-blocks elsewhere, or simpler blocks if `chafa` isn't installed.

**Unified shell** (`music`): six tabs — **Now**, **Discover**, **Library**, **Playlists**, **Radio**, and **Output**.

> **Important: Turn off Music's Autoplay (∞).** Bounded album/single playback and playlist track-selection rely on tracks stopping at their end; with Autoplay enabled, Music bleeds into the rest of your library. Disable ∞ once in Music's Up Next panel. See [docs/guide.md](docs/guide.md) for full details on bounded playback and temporary containers.

### Global Keys

| Key | Action |
|-----|--------|
| `1`–`6` | Jump to Now / Discover / Library / Playlists / Radio / Output tab |
| `Tab` / `Shift-Tab` | Cycle tabs forward / backward |
| `j`/`k`/`h`/`l` | Vim aliases for ↓ ↑ ← → (`l`/`g`/`G` stay love/Genius on Now) |
| `g`/`G`, `ctrl-d`/`ctrl-u` | Top / bottom, half-page jumps in list tabs |
| `Space` | Play / pause |
| `<` / `>` | Previous / next track |
| `z` | Shuffle-play the current context |
| `+` / `-` | Master volume ±5 |
| `?` | Toggle keybinding cheatsheet overlay (`Esc` / `?` / `q` to close) |
| `T` | Cycle color theme (`default`, `auto` dynamic cover-art accent, `catppuccin`, `gruvbox`, `nord`, `tokyo-night`; config in `~/.config/music/theme.json`) |
| `q` | Quit (when not typing in a text field) |
| `Ctrl-C` | Quit cleanly from anywhere, including inside search, filter, and DJ inputs |

Mouse support (SGR 1006: click tabs, select/activate list rows, wheel scroll, click the Now progress bar to seek) is enabled in interactive TUI sessions and can be disabled with `music --no-mouse`, `MUSIC_NO_MOUSE=1`, or `{"mouse": false}` in `~/.config/music/tui.json`.

### Now Tab

Three-column layout: album art, playback metadata + live **control grid** (Shuffle / Order / Repeat / Genius), and a right pane toggling between **Up Next** (or a pinned playlist) and **synchronized lyrics** via LRCLIB (`y`, zero auth, cached locally with static fallback). Below sits the **Apple Music DJ** box (on-device `FoundationModels` on macOS 26+ with Apple Intelligence enabled): press `↓` past the bottom row to focus it and enter a request with full cursor editing (`←`/`→`, `Home`/`End`, `Ctrl-A`/`E`/`U`/`K`/`W`). The DJ supports **single & multi-genre mixes** (1–5 genres, e.g. *"jazz, fusion, rock"*), **specific album mixes** (e.g. *"mix radiohead in rainbows and king of limbs"*), **era/decade mixes** (*"90s trip hop"*), **mood mixes** (*"chill late night jazz"*), **unheard genre mixes**, and **single & multi-artist catalog mixes** (catalog artist mixes require Companion data and Companion output).

With Shuffle off, you can jump forward or backward in Up Next when Apple’s Music app is already playing a supported playlist with songs outside your library.

| Key | Action |
|-----|--------|
| `↑` / `↓`, `PgUp`/`PgDn`/`Home`/`End` | Navigate the track pane, control rows, or move into the DJ box |
| `Enter` | Play selected track, cycle focused control, resume lyrics follow, or submit DJ request |
| `←` / `→` | Focus the control grid / return to Up Next |
| `[` / `]` | Seek ±30s |
| `y` | Toggle synchronized lyrics pane (LRCLIB, zero auth) |
| `a` / `b` | Quick-jump to the current track's **Artist** or **Album** in Library |
| `s` / `m` | Shuffle on/off / cycle order (Songs → Albums → Groupings) |
| `r` / `g` | Cycle repeat (Off → All → One) / Genius Shuffle |
| `l` | Favorite the current track |
| `n` | Next-up options (shuffle / playlist / quiet) |
| `Esc` | Back / close lyrics / dismiss menu / leave DJ box |

![Now Playing](media/nowplaying.png)

### Library Tab (zero auth)

Reads Music's library in one bulk AppleScript pass (~1 s for 14,000 tracks) and caches it for instant startup. Three sub-views — **Artists · Albums · Songs** — switched with `[`/`]`, with live `/` filtering and true-pixel cover art.

On Artists, press `a` to cycle the track-count tier filter (**All → 12″/EP → Albums**), cutting loose single-track playlist clutter and separating 12″s/EPs from full LPs. `p` plays and `s` shuffles any focused artist or album as a bounded queue.

![Library](media/library.png)

### Playlists Tab

Left rail lists playlists with live `/` filtering (instant highlight, no per-row fetch; Apple-curated playlists show an `APPLE` badge). `Enter` loads tracks and pins the playlist on Now; `p` plays, `s` shuffles, `b`/`Esc` goes back.

![Playlist Browser](media/playlist.jpg)

### Output Tab (AirPlay, AirPods, EQ & Companion)

Select **MusicTUI** (local `Music.app` + AirPlay speakers), the **Mac USB DAC route** (`MusicTUI Companion on this Mac`, playing through `Music.app` with per-song DAC sample-rate switching), or a paired **MusicTUI Companion** iPhone/iPad endpoint. `↑`/`↓` select, `Enter` toggles AirPlay speakers on/off (with automatic route verification while playing), and `←`/`→` adjust per-speaker volume. Below the speakers sits the inline **EQ block** (`e` toggles EQ power; `Enter` opens the venue + built-in preset picker).

![Speaker Picker](media/speakers.png)

### Discover Tab & Catalog Search

With web data today, Discover lets you browse and play stations. It refuses to play songs, albums and playlists, even if every song is in your library. Browse For You, Recently Added, Recent Stations and Top charts. Use `→` to drill in, `←` or `Esc` to go back, `Enter` to open a list or play a station and `r` to refresh. Discover no longer creates temporary playlists.

**Coming with MusicTUI Companion.** With Companion as the data source, `/` will search artists, albums and songs. On MusicTUI output, Discover and search will play library songs without asking and prompt before adding missing songs from a song, album or playlist. See [Playing without adding](docs/guide.md#playing-without-adding).

### Radio Tab

Three sub-views — **Favorites · Live · Personal** — switched with `[`/`]`. **Favorites** needs zero auth and plays straight from `~/.config/music/stations.json` via `music://` URL rewrite (preserving your AirPlay route). Press `a` to paste any `music.apple.com` station share URL, `/` to search catalog stations, and `f` to favorite/unfavorite.

![Radio](media/radio.png)

---

## CLI Reference

MusicTUI won't add catalog songs to your library for playback without your permission.

With a developer token and an Apple Music user token, `music play` can play catalog songs today. If a song is missing from your library, it exits with code 7 and prints the command to approve adding that song with `--add-to-library`. If it can't check membership, it exits with code 7 even with the flag and prints `music add --id ID` instead.

> **Transport tip:** play/pause, next, and previous live on your Mac's media keys (⏯ ⏭ ⏮). The CLI is for everything media keys can't express: *what* to play, *where*, *how loud*, and scripting/automation.

### Playback, Speakers & Volume (zero auth for local playback)

| Command | What it does |
|---------|-------------|
| `music play` | Resume playback |
| `music play Working Vibes` | Play a playlist |
| `music play kid a in the kitchen and living room at 60` | Multi-room: routes to **exactly** the named speakers (deselecting the rest) at the given volume, filler words welcome |
| `music play Working Vibes kitchen 60 shuffle` | Speaker + volume + shuffle in one command |
| `music play 3` | Play result #3 from last search/playlist |
| `music play "Gypsy Woman" "Tom Misch"` | Play a song by title + artist (bounded; falls back to catalog if configured) |
| `music play --album "Kid A" --artist "Radiohead"` | Bounded album playback |
| `music pause` / `music skip` / `music back` / `music stop` | Transport control |
| `music now` | Currently playing track, album, and active speakers |
| `music shuffle` / `music repeat off\|one\|all` | Shuffle and repeat modes |
| `music seek +30` / `music seek 1:30` | Relative or absolute seek |
| `music love` / `music unlove` | Favorite / unfavorite current track |
| `music scrobble auth\|status\|off\|discord` | Opt-in Last.fm scrobbling & Discord Rich Presence (off by default) |
| `music sync-plays` | Record plays from an older Companion on this Mac in Music.app play counts; iPhone and iPad plays are not included |

**Speakers & Volume:**

| Command | What it does |
|---------|-------------|
| `music speaker` | Interactive speaker picker with ←→ volume control |
| `music speaker kitchen [40]` | Add kitchen to active speakers (optionally at volume 40) |
| `music speaker kitchen stop` | Remove kitchen from group |
| `music speaker airpods only` | Switch exclusively to AirPods |
| `music speaker verify [kitchen]` | Network-truth session verdict (checks established TCP sessions while playing; supports `--json`) |
| `music speaker wake [kitchen]` | Select and verify active speakers, reporting any unverified route with a manual check (no automatic rerouting) |
| `music speaker 1 2 5` | Add speakers by number from last `music speaker list` |
| `music volume [60\|up\|down]` | Interactive mixer or set master volume |
| `music volume kitchen 80` | Set volume for a single speaker |

> **AirPlay verification note:** Verification checks established TCP sessions to the speaker while audio is playing (not AppleScript's `selected` claim, which can lie). It can be unavailable on some macOS builds (seen on macOS 27.0.1, where routes report `route not checked` or `routed but unverified`) and does not prove audible sound; nothing is rerouted automatically.

### Equalizer & Radio (zero auth for local / favorites)

| Command | What it does |
|---------|-------------|
| `music eq` / `music eq list` | Show active preset + status, or list venue pack + built-ins |
| `music eq nightclub` / `music eq "Bass Booster"` | Select a venue or built-in preset (auto-enables EQ) |
| `music eq on` / `music eq off` / `music eq remove-pack` | Toggle EQ or remove the 8-preset venue pack |
| `music radio list` / `music radio add <url>` | List or favorite stations locally (`~/.config/music/stations.json`) |
| `music radio play <name\|url>` | Play a favorite by name or any Apple Music station URL directly |
| `music radio search <term>` | Search catalog stations (Companion or developer token) |

> **Equalizer note:** Because Music's AppleScript EQ interface is broken in current macOS builds, `music eq` drives the real Equalizer window via Accessibility (`System Settings → Privacy & Security → Accessibility`). Preset creation and deletion need no extra permission.

### Search, Playlists, Library & Discovery

Library search (`--library`) and local playlist operations work with zero auth. Catalog and discovery commands depend on whether you use **MusicTUI Companion** or the **Self-Hosted REST API**:

| Command | What it does | Provider |
|---------|-------------|----------|
| `music search "gypsy woman"` | Catalog search: songs by default (numbered so `music play 3` works) | Companion (songs/albums) or REST API |
| `music search "kid a" --types songs,albums,artists,playlists` | Multi-type catalog search (`--artist`, `--album`, `--limit`, `--json`) | REST API *(Companion supports songs & albums only)* |
| `music search "radiohead" --library` | Search your local library | Free (zero auth) or Companion |
| `music playlist create "Friday Mix" [1 3 5]` / `add "House" 1 3 5` | Create or populate a playlist (library rows work without auth; catalog rows need REST) | Free (library) / REST API (catalog) |
| `music playlist delete "Old"` / `remove "House" "Song"` | Delete a playlist or remove a track (via AppleScript) | Free (zero auth) |
| `music playlist share "Mix" --imessage "+1234567890"` / `--email "a@b.com"` | Share a playlist | Free / REST API |
| `music playlist create-from "Song" "Artist" ... --name "Mix"` | Build a playlist from title/artist pairs | Free (library) / REST API (catalog) |
| `music playlist temp "Song" "Artist" ...` | Temporary playlist (hidden from Playlists rail; AppleScript) | Free *(refused when Companion data is active)* |
| `music playlist cleanup` | Deletes `__temp__` and `__album__ ` playlists by prefix without asking, even yours (space required after `__album__`). Spares playing or paused playlists. `music play` can also delete unused `__album__ ` ones without asking. Lists eligible `__discover__ ` leftovers. Only an interactive terminal offers to delete them after confirmation. | Free (zero auth) |
| `music add [3] --to "House"` / `music remove ["House"\|all]` | Add/remove current track or search result #N | Free (library) / REST API (catalog) |
| `music discover [--all]` | For You rails, Recently Played, Recently Added, Recent Stations, charts | Companion or REST API |
| `music discover --recent` | Recently Played rail only | REST API *(refused on Companion CLI)* |
| `music similar <title>` / `music recent` / `music rotation` | Similar tracks by title, recently played, heavy rotation | Companion or REST API *(bare `music similar` requires REST API)* |
| `music suggest 10 --from "Working Vibes"` / `new-releases --like-current` / `mix --artists "A,B" --name "Mix"` | Discovery & mix commands | REST API |

### JSON Output & Diagnostics

Most commands support `--json` for structured output (excluding interactive setup commands like `music auth setup`), and `music play` and `music speaker` support `--verbose` (`-v`) for stderr diagnostics. Check the exit status before parsing output in scripts:

```bash
music now --json
music speaker verify --json
music search "Fouk" --limit 20 --json
music play --playlist "Working Vibes" -v
```

---

## Natural Language (Claude Code Skill) & Status Line

With the optional Claude Code plugin installed, `/music` turns plain English into composed `music` CLI calls (and bare transport stays on your Mac's media keys):

```
> Play Kid A by Radiohead in the kitchen and living room at 60%.
> Switch to my AirPods and turn it down to 30.
> Find the latest deep house tracks, put them in a playlist, shuffle it on the kitchen at 60%, and share it with Julie on iMessage.
```

Enable the zero-token **status line** in `~/.claude/settings.json` (after `scripts/install.sh` installs `~/.local/bin/music-statusline`):

```json
{
  "statusLine": {
    "type": "command",
    "command": "~/.local/bin/music-statusline"
  }
}
```

```
┌──────────────────────────────────────────────────────────────┐
│  ▶ Everything In Its Right Place — Radiohead  ·  Kitchen [60]│
└──────────────────────────────────────────────────────────────┘
```

---

## Feature Availability by Setup

| Feature | Free (zero auth) | + MusicTUI Companion | + Self-Hosted REST API |
|---------|:----------------:|:--------------------:|:----------------------:|
| Playback, seek, shuffle, repeat, love, library browse (`All / 12″·EP / Albums`) | Yes | Yes | Yes |
| Verified multi-room AirPlay, AirPods, per-speaker volume, venue EQ | Yes | Yes | Yes |
| Library search (`--library`), local playlist create/add/delete/remove, radio favorites & URLs | Yes | Yes | Yes |
| On-device DJ: unheard genre mixes from your library (macOS 26+) | Yes | Yes | Yes |
| Full catalog search, Discover feed, radio catalog search, `similar <title>`, recent & rotation | — | Yes *(no dev key; CLI search songs/albums)* | Yes |
| Library-clean catalog/Discover playback (no library adds) | — | Yes *(MusicTUI Companion, coming soon, on paired iPhone/iPad or via Listen on this Mac)* | — |
| Per-song Mac USB DAC sample-rate switching & iPhone/iPad DAC endpoints | — | Yes *(iOS/iPadOS requires Mac Companion)* | — |
| On-device DJ: catalog artist mixes (macOS 26+) | — | Yes *(requires Companion data + output)* | — |
| Bare `music similar`, `discover --recent`, `suggest`, `new-releases`, `mix`, catalog playlist adds via REST | — | — | Yes |

---

## Self-Hosted REST API (Advanced)

If you prefer not to use **MusicTUI Companion** and already have an **Apple Developer account** ($99/year at [developer.apple.com](https://developer.apple.com)), you can connect MusicTUI directly to Apple's Music API with your own MusicKit `.p8` key:

```bash
music auth setup    # guided setup: Key ID, Team ID, .p8 path
music auth          # browser MusicKit JS sign-in → saves user token
music auth status   # verify credentials
```

Credentials are stored as owner-only plain files under `~/.config/music/` (`0700` dir, `0600` files: `config.json`, `AuthKey.p8`, `user-token`), matching `aws` and `gh` rather than macOS Keychain so they survive rebuilds and work over SSH.

---

## Documentation & Developers

- **[docs/guide.md](docs/guide.md)**: complete behavioral reference — data source vs. output, Companion CLI rules, Mac USB DAC route details and known limits, Discover playback and library consent, bounded playback, and gotchas.
- **[ARCHITECTURE.md](ARCHITECTURE.md)**: three-transport design (AppleScript, Companion TLS 1.2 ECDHE-PSK, REST), TUI scene model, on-device DJ, rejected alternatives, and current rough edges.
- **[docs/platform-notes.md](docs/platform-notes.md)**: measured macOS `Music.app` findings — Apple Event timings, the `-1728` non-library track bug, prerelease tracks, and undocumented station endpoints.
- **[CONTRIBUTING.md](CONTRIBUTING.md)**: build, test, and the rule that a green suite is not a working playback change.

5,200+ unit tests run in CI on pushes to `main` and pull requests targeting `main`, with no Apple Developer account and no running `Music.app`.

## Requirements & Credits

- **macOS 14+** (Homebrew install: Apple Silicon and macOS 15+; [install script](#intel-macs-and-macos-14) on Intel Macs and macOS 14; macOS 26+ with Apple Intelligence for the on-device DJ)
- **Apple Music** + **Automation permission** (`System Settings → Privacy & Security → Automation`), plus **Accessibility permission** for `music eq` and Genius Shuffle
- **AirPods** must be connected via Bluetooth to appear as an output device
- **A recent Xcode or Command Line Tools** (only when building from source; oldest version built with: Xcode 16.4)
- **Single external dependency:** [swift-argument-parser](https://github.com/apple/swift-argument-parser) (Apache 2.0), plus [chafa](https://github.com/hpjansson/chafa) (installed by Homebrew) for non-Kitty cover-art fallback and the [Kitty terminal graphics protocol](https://sw.kovidgoyal.net/kitty/graphics-protocol/). Everything else uses Apple's native frameworks (`Foundation`, `CryptoKit`, `CoreGraphics`, `ImageIO`, `Network`, `Security`, `AppKit`, `ScriptingBridge`, `FoundationModels`, `SystemConfiguration`, `os`).

## License

**MusicTUI** (this CLI, TUI, Claude Code plugin, and associated documentation) is distributed under the [MIT License](LICENSE). Third-party notices (`swift-argument-parser`, Apache 2.0 with Swift Runtime Library Exception; `chafa`, `LGPL-3.0-or-later` external binary) are in [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).

**MusicTUI Companion** (the signed Mac, iPhone, and iPad apps) is separately licensed proprietary software. No trademark rights to *MusicTUI* or *MusicTUI Companion* are granted.
