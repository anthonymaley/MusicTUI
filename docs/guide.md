# MusicTUI Guide

## What Is This?

MusicTUI controls Apple Music from the terminal: a TUI, a CLI, and a Claude Code plugin for macOS. Play music, manage AirPlay speakers, search the catalog, build playlists, play radio stations, and discover new tracks, all without leaving your coding session.

## Naming

One name for everything: **`music`**.

| Surface | Name | Example |
|---------|------|---------|
| Marketplace listing | Apple Music for Claude Code | `/plugin marketplace add anthonymaley/musictui` |
| Skill (natural language) | `/music` | `/music play kid a in the kitchen at 60`, or just talk to Claude |
| CLI binary | `music` | `music now`, `music search "Fouk"` |

The `name` field in `plugin.json` is `music`; this is what makes the skill appear as `/music` in the menu. "Apple Music" appears in descriptions and docs for discoverability. There are no per-action slash commands: the skill is the plugin's single entry point.

## Command Vocabulary

Long-form commands are the only registered surface: `music now`, `music volume`, `music speaker wake`. The CLI ships no short aliases: `music np` and `music vol` don't exist; define shell aliases yourself if you want them. Long-form keeps the README, marketplace copy, and skill reference searchable.

## How Users Interact

There are five interaction layers, from quickest to most flexible:

### 1. Media Keys (transport)

Play/pause, next, and previous live on your keyboard (⏯ ⏭ ⏮). They control Apple Music natively through macOS, from any app, with zero setup, zero tokens, and no plugin surface at all. The plugin deliberately ships no slash commands for transport: a hardware key beats any typed command.

### 2. Natural Language (Skill: `/music`)

The plugin's single entry point in Claude Code. Say what you want (playback with routing, search, library, playlists, discovery) and Claude composes the right `music` CLI calls.

```
> /music play kid a in the kitchen and living room at 60%
> play some Daft Punk on the kitchen speaker
> add the living room to the group and turn it down to 40
> find me something like what's playing and make a playlist
> what's new from Radiohead?
> make me a mix from Fouk and Floating Points
```

Play-shaped requests are a fast path: the skill forwards your words to `music play`, whose parser deterministically extracts the query, speaker names (several at once), filler words, and volume. Naming speakers plays on exactly those speakers. Everything else is composition: multiple CLI calls chained by Claude.

The skill triggers automatically when Claude detects music-related intent; `/music` invokes it explicitly. Requires the CLI to be built (one command: `scripts/install.sh`); if it's missing, the skill says so and points at the script.

### 3. Interactive TUI

Run bare `music` in a real terminal for the unified interactive shell: a tabbed interface with **Now**, **Discover**, **Library**, **Playlists**, **Radio**, and **Output** tabs.

```
music                           Unified shell: Now / Discover / Library / Playlists / Radio / Output tabs
```

Current TUI contract:

- The Playlists tab does not fetch tracks on every playlist highlight; it loads tracks on selection. `/` filters the playlist rail as you type (arrows still navigate while filtering). When signed in, the focused playlist's hero shows its real cover art; built-in smart playlists (Recently Played, Top 25…) aren't API-visible and keep the generated placeholder.
- Playing a playlist on an iPhone or iPad MusicTUI Companion plays the songs the device holds and leaves out the rest, and the footer says what it skipped: "Skipped 30 not in your library, 1 repeat · Playing '2018' on Companion — 22 tracks." A song listed twice plays once. This needs Companion 0.3.12+ on the device; an older build still refuses a playlist with songs it does not hold. If Companion accepts a play (a playlist, album, artist, song, marked set or DJ genre) but its status cannot be read afterwards, the footer says the play was requested but not confirmed instead of looking failed, and it keeps the counts Companion gave; the play is never sent twice. The footer never cuts a number in half. An error too long for the footer line shows instead as a bordered card labelled "Error" just above it, wrapped over up to four lines (cut with "…" past that, or on a short screen at most half the screen), and stays until you press `Esc`, which dismisses it and does nothing else, or until a newer message replaces it (an error saying something did not play also goes once playback or the output moves on, as before); shorter errors and other messages stay in the footer line as before.
- The Mac route (new in 3.28.0): on the Output tab, choose **MusicTUI Companion on this Mac** (the first row of the **MUSICTUI COMPANION** section) with a DAC plugged in. MusicTUI then plays through Apple's Music app as before, and Companion sets the DAC's sample rate to each song's own rate as it starts, so a 44.1 kHz song and a 96 kHz song each reach the DAC at their own rate; when a song's rate is higher than the DAC can take, it is converted to the DAC's limit and says so. Now and the Output tab's Mac row say what is actually playing ("96 kHz · own rate", "converted to 192 kHz: DAC limit", "DAC rate switch unconfirmed", "rate unknown") and claim nothing they were not told. The choice is remembered across launches, and leaving it (choosing the plain MusicTUI row, toggling an AirPlay speaker, or switching to a network Companion) puts the DAC's rate back. `music play`, `music skip` and `music back` work on the route. With Companion as the data source, `music play --playlist`, `--album` and `--artist` on the route follow Music's song or album shuffle setting: song shuffle shuffles the songs, and album shuffle plays the albums in random order, each album's songs in the playlist's order (an album here is its name and artist, so a compilation is shuffled by artist), and if Music doesn't answer within a few seconds the play starts unshuffled (add `shuffle` to shuffle by song either way; grouping shuffle is not followed on the route); with MusicTUI's own data, and in the TUI, plays on the route do not follow that setting yet. It needs a Companion build that supports rate follow; an older one asks you to update Companion. Known limits: a skip pressed in the first seconds of a queue may say "Couldn't skip: the queue that follows the DAC's sample rate didn't answer." (press it again); a pause pressed just as a song's rate is being switched can show "paused to switch the DAC rate, press play", and one press of play resumes it.
- The Mac route, 3.29.0: a play on the route now makes the chosen DAC the Mac's output first, or refuses with Companion's own message and does not play (this needs Companion 0.3.14+). Shuffle-following on the route keeps the Companion-data CLI scope above (song or album shuffle; grouping not followed). Opening the TUI over a running `music play` keeps that play's queue, and `<` and `>` move it instead of restarting the song. Known limits: if Companion fails, answers late, or is an older build, the play goes ahead on whatever the Mac's output is at that moment; pausing in the TUI over a CLI play ends that play's queue.
- If an iPhone or iPad Companion has gone quiet and cannot be reached, switching away from it asks "Can't reach <device>. It may still be playing. Leave it and use <target>?" and waits for `y` or `n`, instead of refusing every switch; the question is dropped if you leave the Output tab or another switch lands first.
- Apple-curated playlists added to the library (AppleScript class `subscription playlist`) appear in the rail with an `APPLE` badge. They're read-only on Apple's side: edits fail with a toast, by design.
- Selecting a playlist pins it on the Now tab, which shows the full playlist and keeps `↑↓` navigation local.
- The Now tab shows the current album context, not a real Apple Music queue.
- Quitting the TUI saves the app-owned queue to `~/.config/music/queue.json`; relaunch adopts it again if the same track is still playing, so an album keeps its scoped Up Next across a restart. The match is strict: if a track ended during the quit→relaunch gap, the saved queue is discarded rather than resumed one track off.
- The Library tab (no token needed) browses your library through one bulk AppleScript read of Music's Library playlist (about a second for 14,000 tracks) in three sub-views: Artists, Albums, Songs (opens on Artists), switched with `[`/`]`. Enter opens an album's tracks or drills Artist → their albums → tracks; `p` plays and `s` shuffles the focused item (albums/artists play as app-owned queues, a scoped, navigable Up Next that stops at the album's end; needs Music's Autoplay ∞ off). On the Artists list, `a` cycles a track-count filter: All → 12″/EP (artists with a 2 to 5 track release) → Albums (artists with a 6+ track album). It separates 12″s/EPs (which dominate house/electronic libraries) from full-album deep cuts, and the one-track "album" Apple creates for a loose playlist song falls in neither tier (otherwise the filter would keep the very playlist artists it's meant to drop). Drilling into an artist while a tier is active shows only that tier's albums (their 6+ LPs under Albums, their 2 to 5 releases under 12″/EP). Apple's library-artists list otherwise includes every artist with any library track, so it bloats fast. The first activation each session paints instantly from a cache (`~/.config/music/artist-tiers.json`, revalidated in the background); the match is a lowercase artist name (compilations / "feat." credits may miss). The focused album's hero shows its real cover (the track's embedded artwork, or with a developer key and sign-in Apple's library lookup as a fallback; bytes cached once in `~/.config/music/art-cache/`, gradient placeholder while loading or when no cover can be found); on kitty-protocol terminals (iTerm2 3.5+, Kitty, WezTerm, Ghostty) covers render as true pixels, elsewhere as chafa half-blocks (plain brightness-mapped blocks when chafa isn't installed), with a gradient placeholder while art loads or when there is none. Vim keys work everywhere: j/k/h/l, g/G, ctrl-d/ctrl-u (l and g/G keep their love/Genius meanings on the Now tab).
- **Discover today.** With web data, Discover lets you browse and play stations. It refuses to play songs, albums and playlists, even if every song is in your library. The web feed requires a developer token and an Apple Music user token. Recently Played comes first in For You. By default you see five curated rails with four items each. You can also browse Recently Added (catalog albums and Apple playlists you added), Recent Stations and storefront Top charts. Each level remembers its cursor and scroll position. Press `r` to refresh, `→` to drill in, or `←` or `Esc` to go back. `Enter` plays a station, opens an album or playlist’s tracks, or expands a `View all N` row.
- **Discover with MusicTUI Companion (coming soon).** As the data source, Companion supplies its own sections in order without falling back to the web. Stations still play. `Enter` plays a rail song or plays from the selected track to the end of an album or playlist. `p` plays a whole album or playlist and does nothing on stations, track rows or `View all N`. MusicTUI turns Shuffle off for album and playlist playback.
- **Catalog search requires MusicTUI Companion (coming soon) as the data source.** `/` on the Discover tab searches the whole Apple Music catalogue, not only your library. Type a name and press Enter; results come back below the box, grouped as Artists, Albums and Songs (ten of each). `Enter` on an artist lists that artist's albums (the first 25, and the screen says so when there are more); `Enter` on an album opens its track list, the same one Discover uses; `p` on an album plays it whole; `Enter` on a song plays it. `Esc` or `←` goes back one level and finally closes the search; `/` reopens the box with your last search. On MusicTUI output, Discover and search play library songs without asking and [prompt before adding missing songs](#playing-without-adding). On a paired iPhone or iPad, Companion plays catalog songs without adding them. Older builds without artist search still find albums and songs.
- **Up Next.** With Shuffle off, you can jump forward or backward in Up Next when Apple’s Music app is already playing a supported playlist with songs outside your library. The playlist stays active. Long jumps can time out after 12 seconds.
- The Apple Music DJ is the bordered box labelled "Virtual DJ" at the bottom of the Now tab, under the art, the controls and Up Next, with a dim `Ask Virtual DJ… e.g. "jazz, fusion, rock" or "90s chill"` in it until you go there (cut short with "…" on a narrow screen). Press `↓` past the last row of the controls or of Up Next to move into it (on a screen with nothing to browse, `↓` goes straight there); `↑` or `Esc` goes back to where you were, and what you typed stays. While you are in the box every key types, `Space` included, and Now's shortcuts do not fire. Type a request in your own words and press `Enter`: Apple's on-device model (a Mac that supports Apple Intelligence, macOS 26 or later, with Apple Intelligence turned on) reads it, and what it understood plays as soon as it answers, with no card and no second `Enter`. The box then says what is playing in one line with the exact scope, "Playing: Radiohead · 50 songs from 9 albums (3 unavailable skipped)" or "Playing: Jazz you haven't played in 90 days · 50 songs", and empties for the next request. If the output, the music source or another play changes between your `Enter` and the play, nothing plays and the box says so; if you switch to another tab while it is working, it drops the request instead of playing later, unseen. Editing the request while it is working asks again. The DJ understands artist, several-artist, album, genre, unheard-genre, era and mood mixes. Two examples follow. An artist mix is a random 50 songs from the artist's first 25 albums (the line says so when there are more); two artists of one name, or no exact match, give a short list to pick from inside the box (`↑` `↓` and `Enter`; choosing plays it, and `Esc` leaves), and none says "No artist found". It needs MusicTUI Companion as the data source and plays only on the Companion output, where your library is not touched; on the MusicTUI output it says so and plays and adds nothing. A genre you haven't heard lately is your oldest 50 songs of that genre (the genre matches by name in either direction, so "jazz" finds "Vocal Jazz") that were last played more than 90 days ago or never, shuffled; with MusicTUI's own data it reads your library and plays on the MusicTUI output, and with MusicTUI's own data and a Companion output it says so and reads nothing; with Companion as the data source it needs a Companion build that can pick songs by genre, and an older one says to update it. "Like X", "similar to X" and "not X" are not understood yet and say what the DJ can do. If the model is off, still downloading or not available on this Mac, the box says which, and nothing plays. The model's reading is a reading, not a guarantee: nothing asks you to confirm it, so the "Playing:" line is where a misread shows.
- The Radio tab browses stations in three sub-views: Favorites, Live, Personal. It opens on Favorites, switched with `[`/`]`. Favorites needs no token at all (it reads and plays straight from disk); Live and Personal need a developer token to load.
- Radio keys: `Enter` plays the selected station, `f` favorites/unfavorites it. Of the vim aliases, only `j`/`k` (down/up) do anything here. `h`, `l`, `g`/`G`, and ctrl-d/ctrl-u are inert on this tab.
- `/` opens a catalog search: it's the same `/` everyone reaches for everywhere else in the shell, but on Radio it runs a network search rather than filtering the current sub-view (Favorites/Live/Personal are short, scannable lists; a local filter isn't worth stealing `/` from search). Type a term, `Enter` runs it; hits land in the list, `f` favorites one, `Esc` clears back to the sub-view.
- `a` opens an add-by-URL field. Paste a station's share URL to favorite it directly: it's added from the URL immediately, so it's never lost even when the catalog can't resolve it, and a later resolve just upgrades the name and art in place. Anything that isn't a URL is rejected with a message pointing at `/` instead of being guessed at as a search term.
- Live stations show a `LIVE` badge instead of a progress bar (a livestream carries no duration). Favorites persist locally at `~/.config/music/stations.json` and do not sync across devices.
- Apple's station search is shallow (5-7 results, no pagination) and misses real stations outright. It cannot find BBC Radio 1 by name or even by its own catalog id, though the station plays perfectly once you have its URL. An unresolved station's name falls back to a title-cased slug from the URL, e.g. "Bbc Radio 1".
- `Enter` plays the highlighted row.
- Keys: `1/2/3/4/5/6` jump to a tab, `Tab`/`Shift-Tab` cycle, `[`/`]` switch Library sub-view or Radio Favorites/Live/Personal, `a` cycle Library Artists tier (All / 12″/EP / Albums) or open Radio's add-by-URL field, `↑↓` + `PgUp/PgDn/Home/End` navigate (Radio has no page/home/end jumps), `Space` play/pause, `</>` previous/next, `[ ]` seek (Now) / `←→` per-speaker volume (Speakers), `z` shuffle-play, `l` favorite (Now) / `f` favorite (Radio), `+/-` master volume, `n` next-up options, `/` filter (Playlists/Library) or search (Radio), `Esc` back, `q` or `Ctrl-C` quit (Ctrl-C quits even from inside a search or filter field).
- The Now tab has a **playback-control grid** (Shuffle / Order / Repeat / Genius) under the track progress, showing each value live with the active one lit. Press `←` to focus the grid and `→` to return to the Up Next list; `↑↓` move between control rows and `Enter` cycles the focused row's value (Shuffle on/off, Order Songs→Albums→Groupings, Repeat Off→All→One, Genius triggers). The `s`/`m`/`r`/`g` keys do the same from anywhere. Shuffle/order/repeat write Music's state directly (no extra permission); Genius rebuilds the queue from the current song and is UI-scripted (needs the same Accessibility permission as the equalizer). Distinct from the global `z` (footer: *Reshuffle*), which shuffle-plays the current context.
- Named-speaker `music play`, and `music speaker` add/`set`/`only`, verify the route automatically while playing (network-truth: established TCP connections to the speaker, not the AppleScript `selected` claim, which can lie) and print `✓ <speaker> verified (…)`; while paused, routing prints `Route set; will verify on next play.` instead, since a paused route can't be network-verified. Since 3.24.2 nothing is rerouted automatically: a route that can't be verified prints `✗ <speaker> NOT verified` with a manual check (click the AirPlay icon in Music, deselect and reselect the speaker); "not verified" doesn't prove the speaker is silent. A route that can't be checked prints `route not checked` or `routed but unverified`. On macOS 27.0.1 MusicTUI was seen unable to read the Mac's connection list, so routes may show `route not checked` or `routed but unverified` instead of `✓ verified`. `music speaker wake` verifies and reports the same way; it no longer resets speakers. The automatic heal was turned off because it moved the whole group and could tear down working speakers. Routing to the Mac's own output is never "verified": local output has no AirPlay session.
- Toggling a speaker on in the Speakers scene while playing verifies the route the same way and toasts if it couldn't be verified; toggling off, or toggling while paused, skips verification.
- The Speakers scene has an **EQ block**: an `EQ on/off` power row (`Enter` toggles it; `e` does the same from anywhere in the scene) and a `Preset` row beneath it: `Enter` expands an inline preset picker (venue pack first, then Music's built-in presets), `↑↓` to navigate, `Enter` to select and auto-enable EQ, `Escape` to collapse without changing the preset. With the Preset row highlighted but the picker collapsed, `←`/`→` quick-cycles presets one at a time.
- Music's Autoplay (∞) must stay OFF: playlist track-selection drives playback track-by-track and relies on each track stopping at its end.
- `music play --album "X"`, and `music play "X"` when X resolves to an album, play a bounded album: the CLI builds a temporary playlist, plays it, and a detached one shot helper deletes it once playback leaves it. The container appears in Music's sidebar for its duration (MusicTUI's Playlists rail hides it; Music.app shows every playlist). The album stops at its end only when Autoplay is off. Your shuffle setting is left alone, so with shuffle on the album plays shuffled within itself. If a container outlives its watcher, `music playlist cleanup` collects it. If X matches more than one distinct album (a broad query like "live", or two different artists' albums sharing a title), nothing plays: the CLI lists the matches and asks you to be more specific or add `--artist`, rather than guessing and building a container from the wrong one.
- Single-song play is bounded too and stops at the end of the song: `music play --song "X"`, `music play "Song" "Artist"`, `music play <N>` off a listing, and a bare `music play "X"` that resolves to a song. The container is seeded by the track's persistent ID and the CLI refuses to play a container it cannot confirm holds that track. For a missing catalog song, the CLI [asks for permission](#playing-without-adding) before adding it. After approval, the added row is identified by comparing the library before and after and then by title, artist and album, and two indistinguishable new rows stop the command rather than producing a guess.

### 4. Status Line

A passive display at the bottom of Claude Code showing what's playing: track, speakers, volume. Always visible, zero token cost.

```
┌──────────────────────────────────────────────────────────────┐
│  claude >                                                    │
│                                                              │
├──────────────────────────────────────────────────────────────┤
│  ▶ Everything In Its Right Place — Radiohead  ·  Kitchen [60]│
└──────────────────────────────────────────────────────────────┘
```

Enable in `~/.claude/settings.json` (after running `scripts/install.sh`, which installs the script to a stable, update-proof path):

```json
{
  "statusLine": {
    "type": "command",
    "command": "~/.local/bin/music-statusline"
  }
}
```

### 5. Direct CLI (`music`)

For power users who want to use music outside Claude Code, in scripts, shell aliases, or other tools. Most CLI commands support `--json` output, making them scriptable.

```bash
music now --json
music search "Fouk" --limit 20 --json
music add --to "House"             # add current song to a playlist
music remove                       # remove current song from current playlist
music speaker verify --json        # network-truth verdict for selected speakers
music playlist list --json
music radio list                   # favorite stations
music radio play "bbc radio 1"     # play a favorite, or paste a station URL
```

Album playback via `music play --album` or `music play "X"` when X resolves to an album is bounded as described in the interactive TUI section above, creating a temporary playlist visible in Music and needing Autoplay off for bounded behavior.

Many commands support `--json` for structured output. Diagnostic messages (`--verbose`) generally go to stderr, but some failure paths print errors to stdout, including plain text. Scripts should check the exit status before parsing results.

## Playing without adding

MusicTUI won't add catalog songs to your library for playback without your permission.

### Command line today

With a developer token and an Apple Music user token, `music play` can play catalog songs today. If a song is missing from your library, it exits with code 7 and prints the command to approve adding that song with `--add-to-library`. If it can't check membership, it exits with code 7 even with the flag and prints `music add --id ID` instead.

This applies when `music play` resolves a catalog song from a song link, a numbered result (`music play N`), `--song` or `"Title" "Artist"`. Library songs play without an add. For a confirmed missing song, run the printed `music play "<song link>" --add-to-library` only if you want to keep it. The link identifies that exact song even if your numbered results change. When membership is unknown, the separate add is optional. The CLI also prints the play command to use afterwards.

In the `music similar` and `music suggest` pickers, `p` exits with code 7 if the song isn't found locally. Pressing `s` to shuffle a nonempty selection also exits with code 7. Neither adds songs.

Creating or updating a playlist with catalog songs adds them to your library too. Look for `(songs also added to your library)` in the output of `playlist create`, `playlist add`, `playlist create-from`, `mix` and `add --to`. Commands supporting `--json` report `songsAlsoAddedToLibrary`.

### Playlist cleanup

Discover no longer makes temporary playlists. Album playback can still create an internal playlist of library tracks.

**Warning:** `music playlist cleanup` deletes playlists whose names start with `__temp__` or `__album__ ` (including the trailing space) without asking, even ones you made. It protects playing or paused playlists. `music play` can also delete unused `__album__ ` playlists without asking, even when it then fails to find the album. Don't use that prefix for your own.

For old `__discover__ ` playlists (also with a trailing space), the name alone never triggers deletion. Cleanup skips open recovery records and lists eligible playlists with track counts. Only an interactive terminal offers to delete the listed group. Press Enter to keep them. On approval, cleanup checks each persistent ID and exact name again. Library songs remain. See [platform notes](platform-notes.md#discover-playback-and-your-library).

### Discover and search with MusicTUI Companion (coming soon)

With web data today, Discover lets you browse and play stations. It refuses to play songs, albums and playlists, even if every song is in your library. The following choices require Companion as the data source and MusicTUI as the output.

Songs already in your library play without asking. For a single song, an album or a playlist, the prompt shows how many songs would be added and, when applicable, how many are “already yours” or “can't be checked”. This applies even if you own none of the songs.

- `[A]` adds only confirmed missing songs, waits for them to appear and plays. They stay in your library. If Companion is too old to add them, MusicTUI asks you to update it.
- MusicTUI never adds songs it can't check during playback. If none are confirmed missing, the prompt omits `[A]` and suggests `music search` followed by `music add N`. Switch the data source to MusicTUI before searching, because `music add N` refuses Companion results.
- `[Esc] Cancel` at the initial prompt adds and plays nothing.

If only some songs arrive, `[Enter] Play available (N/M)` checks them against Music again and plays only those still present. `[C] Check again` checks for arrivals without adding again. `[Esc] Cancel` stops the play. Pause, Skip, an Up Next jump or Shuffle also cancels a pending play. Songs already sent to your library can still arrive.

### Listen on this Mac with Companion (coming soon)

When a compatible licensed Companion offers `[Enter] Listen on this Mac without adding`, press Enter to play the song, album or playlist through Companion. MusicTUI pauses local playback and AirPlay or DAC rate switching. Testing on macOS showed AAC playback at 44.1 kHz.

For a single song, use an Apple Music song link or the number of a catalog search result.

```sh
music play "<Apple Music song link>" --listen-on-mac
music play N --listen-on-mac
```

Use `music output` to check the session. Press `o` on Now or Output, or run `music output return`, to restore your previous output. MusicTUI stays paused.

Up Next is empty during the session. After `music skip` or `music back`, the CLI may still show the previous song. Refresh with `music now`. Catalog DJ mixes require iPhone or iPad.

## MusicTUI Companion

Companion on Mac will provide catalog access without your own developer key and automatic USB DAC sample-rate switching. A paired iPhone or iPad will let you play music through that device and its connected DAC.

**MusicTUI Companion** *(coming soon)* is the signed native companion app for Mac, iPhone, and iPad — **$12 one-time** via Polar (covers **3 Macs + paired iPhone/iPad**, includes all v1.x updates, with an auto-starting **14-day free trial** and no $99/yr Apple Developer account needed). It is configured from the TUI's **Output** tab.

### Licensing & 14-day free trial

- **One-time purchase ($12 via Polar):** One licence activates up to **3 Macs** (with self-serve deactivation when switching machines) and covers paired **iPhone/iPad** endpoints on those Macs, including all v1.x updates. No subscription.
- **Offline-friendly:** Activation checks online once and refreshes silently when online; an already-activated Mac is never hard-locked for being offline.
- **14-day free trial:** Starts automatically on first launch of MusicTUI Companion on that Mac — no account, email, or credit card. Days 1–10 are silent; days 11–14 show a subtle reminder on the **Output** tab only (never interrupting playback or Now Playing).
- **Lapsed trial fallback:** After day 14 without a licence, Companion stops serving gated features without cutting off a track mid-song, and MusicTUI falls back cleanly to the free **MusicTUI** (`Music.app`) output — which works forever without Companion.
- **Privacy boundary:** MusicTUI never sees, stores, or transmits your licence key; it receives Companion's licence status (`serving`, `state`, and message) and displays Companion-provided status text after sanitizing terminal control sequences.

### Data source vs. output

MusicTUI tracks **data source** and **playback output** as two independent selections:

- **Data source** (`MusicTUI` open/web vs. `MusicTUI Companion` on this Mac): controls where catalog search, Discover, library lookups, and playlist reads come from. Choosing an iPhone or iPad endpoint requires MusicTUI Companion on this Mac first.
- **Playback output**:
  - **MusicTUI** (local `Music.app` + AirPlay speakers) — `music now --json` reports local output. With web data, Discover plays only stations. With Companion data (coming soon), Discover and `/` search queue library songs without a playlist copy and [ask before adding missing songs](#playing-without-adding).
  - **Mac USB DAC route** (`MusicTUI Companion on this Mac`) — plays through local `Music.app` while Companion switches the connected DAC's hardware sample rate per song (does *not* report `"output": "bridge"`).
  - **MusicTUI Companion iPhone/iPad output** — plays catalog/Discover songs without adding them to your library; `music now --json` reports `"output": "bridge"` (wire-level field kept stable for scripts).

### Mac USB DAC route

Select **MusicTUI Companion on this Mac** under the **MUSICTUI COMPANION** section on the Output tab with a USB DAC connected. MusicTUI plays through `Music.app` while Companion switches the DAC's hardware sample rate per song (`96 kHz · own rate`, `converted to 192 kHz: DAC limit`, `DAC rate switch unconfirmed`, or `rate unknown`) and restores the previous rate when you leave the route. See the [Interactive TUI contract](#3-interactive-tui) above for full 3.28.0 / 3.29.0 shuffle scope, output-selection enforcement, and known limits.

### iPhone and iPad endpoints

Pair an iPhone or iPad running MusicTUI Companion over your local network from the Output tab (requires MusicTUI Companion on this Mac first). Connections use mutually authenticated TLS 1.2 ECDHE-PSK (`0xCCAC`). Playing a playlist on an iPhone or iPad skips songs not held in that device's library and plays repeated titles once (needs Companion 0.3.12+); switching away from an unreachable device asks `y`/`n` instead of stranding the output. See the [Interactive TUI contract](#3-interactive-tui) above for exact footer messages and edge cases.

### CLI commands with MusicTUI Companion

```bash
music play --playlist "Top 25 Most Played"     # plays in order; add "shuffle" to shuffle it
music play --album "Kid A" --artist "Radiohead"
music play --song "Idioteque" --artist "Radiohead"
music search --library "Idioteque"             # then: music play N
```

With **MusicTUI Companion** as the data source, the CLI also serves catalog search (songs and albums), song links, radio search/add/play, `discover` (without `--recent`), playlist listings, `similar <title>`, `recent`, and `rotation` directly with no Apple Developer key:

```bash
music search "Idioteque"                       # catalog: songs and albums only (refuses artists/playlists)
music play "https://music.apple.com/...?i=1440830346"
music radio play "apple music 1"               # exact name or one unambiguous hit only
music playlist tracks "Top 25 Most Played"
```

### MusicTUI Companion CLI boundaries & play counting

- **Output vs. data-source refusals:** Plain `music play <words>`, `playlist temp`, bare `music similar`, `suggest`, `new-releases`, and `discover --recent` are refused while **MusicTUI Companion** is the active **data source** (switching Output back to MusicTUI alone does not re-enable them; stop using Companion for music data to return to the open/REST path). Non-song Apple Music links, volume, and speaker routing refuse when Companion is the active **output**. `music shuffle` and `music repeat` work on Companion output when the Companion advertises those capabilities (older builds refuse them).
- **Numbered results (`music play N`):** A MusicTUI-mode listing does not feed Companion output's `music play N`, and a Companion row (library or catalog) cannot yet feed `add N` or a playlist write. With Companion as the data source and **MusicTUI** as the output, both Companion library and catalog rows *do* play via `music play N` (catalog songs follow the [library consent rules](#playing-without-adding)).
- **Play-count sync:** Library plays that Companion finishes are recorded into `Music.app`'s play count and last-played date via `music sync-plays` (and so are catalog and Discover plays when the song has exactly one copy in your library; radio station plays are never counted).
- **Legacy companion wording:** Older Companion builds send their own sentences as received (including legacy `"SpanDAC …"` wording); MusicTUI displays companion-sent sentences verbatim rather than rewriting them.

## Architecture

```
┌─────────────────────────────────────────────────────────────┐
│                    Claude Code Plugin                         │
│                                                              │
│        ┌──────────────┐        ┌──────────────────┐          │
│        │   Skill      │        │   Status Line    │          │
│        │   (/music)    │        │   statusline.sh  │          │
│        │   natural    │        │   now playing    │          │
│        │   language   │        │   zero tokens    │          │
│        └──────┬───────┘        └────────┬─────────┘          │
│               │                          │                    │
│               ▼                          ▼                    │
│  ┌─────────────────────────────────────────────────────┐     │
│  │                    music CLI                          │     │
│  │           Swift binary, 30 subcommands              │     │
│  │                                                     │     │
│  │  ┌──────────────┐ ┌──────────────┐ ┌──────────────┐ │     │
│  │  │ AppleScript  │ │  Companion   │ │  REST API    │ │     │
│  │  │ Backend      │ │  Transport   │ │  Backend     │ │     │
│  │  │              │ │  (TLS PSK /  │ │  (optional   │ │     │
│  │  │ • playback   │ │   Unix sock) │ │   BYO key)   │ │     │
│  │  │ • AirPlay    │ │ • catalog    │ │ • catalog    │ │     │
│  │  │ • EQ, vol    │ │ • Discover   │ │ • playlists  │ │     │
│  │  │ • library    │ │ • DAC route  │ │ • discovery  │ │     │
│  │  │              │ │ • iOS/iPad   │ │              │ │     │
│  │  │ Auth: none   │ │ Auth: native │ │ Auth: ES256  │ │     │
│  │  │              │ │ MusicKit     │ │ + user token │ │     │
│  │  └──────────────┘ └──────────────┘ └──────────────┘ │     │
│  └─────────────────────────────────────────────────────┘     │
│                                                              │
└─────────────────────────────────────────────────────────────┘

  Media keys (⏯ ⏭ ⏮) ──► Music.app directly (no plugin involved)
  Radio playback ──► station share URL, https:// swapped to music://,
                     handed to `open` — no AppleScript, no REST write;
                     favorites live in ~/.config/music/stations.json
```

### How a play request executes

```
User says:  /music play Fouk in the kitchen and living room at 60%

1. Claude detects music intent → loads music skill
2. Fast path: forwards the words to the CLI in ONE call
   music play Fouk in the kitchen and living room at 60
3. The CLI's PlayParser (deterministic, unit-tested) extracts:
   query "Fouk" · speakers Kitchen, Living Room · volume 60
4. Routes to exactly those speakers, sets volume, plays
5. Verifies each route (network-truth) once playback starts;
   a route that can't be verified is reported with a manual check (no automatic heal since 3.24.2)
```

### How a composition request executes

```
User says:  "find me something like what's playing and make a playlist"

1. Claude detects music intent → loads music skill
2. Skill provides full music CLI reference to Claude
3. Claude composes commands:
   music similar --json
   music playlist create-from "Track 1" "Artist 1" "Track 2" "Artist 2" --name "Discovered"
   music play "Discovered" shuffle
4. Claude executes via Bash tool (chained with &&)
5. Claude summarizes results in natural language
```

### How a radio play executes

```
User says:  put on BBC Radio 1

1. Claude detects music intent → loads music skill
2. Skill resolves to: music radio play "bbc radio 1"
3. RadioPlay checks favorites first (no network) — if it's not
   there, and the argument looks like a music.apple.com station
   URL, plays it directly
4. Otherwise falls back to catalog search (needs a developer
   token); the first hit plays
5. Playback is a URL scheme swap — the station's share URL with
   https:// rewritten to music:// — handed to `open`. No
   AppleScript, no MusicKit; the current AirPlay route survives
6. If search finds nothing (Apple's station search is shallow and
   misses real stations, e.g. BBC Radio 1), Claude asks for the
   station's music.apple.com URL instead of claiming it doesn't
   exist
```

### How the status line works

```
Every few seconds, Claude Code runs statusline.sh:

1. Script checks: is music installed?
   ├─ YES → music now --json → parse track, speakers, volume
   └─ NO  → osascript (raw AppleScript query)
2. Output: "▶ Track — Artist  ·  Speaker [Volume]"
3. Displayed at bottom of terminal, no tokens consumed
```

## File Structure

```
apple-music/
├── .claude-plugin/
│   ├── plugin.json              # Plugin metadata (name: "music")
│   └── marketplace.json         # Marketplace listing
├── .github/workflows/pages.yml  # Deploys site/ to GitHub Pages (musictui.com)
├── site/                        # musictui.com — static page + assets
├── media/                       # README screenshots + demo gif
├── skills/music/
│   └── SKILL.md                 # Conversational skill (music CLI reference)
├── scripts/
│   ├── statusline.sh            # Status line (now playing)
│   ├── airplay-live-probe.sh    # AirPlay route diagnostics
│   └── install.sh               # Build + install music CLI
├── tools/music/                 # Swift CLI source
│   ├── Package.swift            # SPM manifest
│   ├── Sources/
│   │   ├── Music.swift          # @main, all 27 subcommands registered
│   │   ├── StatusReporter.swift # --verbose diagnostics on stderr
│   │   ├── Backends/
│   │   │   ├── AppleScriptBackend.swift   # osascript wrapper + watchdog timeout
│   │   │   ├── AppleScriptEscaping.swift  # one escaping helper
│   │   │   ├── LibraryLookup.swift        # one library-track lookup script
│   │   │   ├── ExternalCallTripwire.swift # test-only: traps AppleScript/REST calls instead of firing them
│   │   │   └── RESTAPIBackend.swift
│   │   ├── Auth/
│   │   │   ├── AuthManager.swift
│   │   │   ├── JWTGenerator.swift
│   │   │   └── AuthPage.swift
│   │   ├── DJ/                        # on-device Apple Intelligence DJ (FoundationModels, macOS 26+)
│   │   ├── PlaySync/                  # recording Companion's finished library plays in Music.app (journal, writer)
│   │   ├── Commands/
│   │   │   ├── PlaybackCommands.swift     # play/pause/skip/back/stop/now/seek/shuffle/repeat
│   │   │   ├── PlayParser.swift           # play arg parser: query/speakers/volume/shuffle
│   │   │   ├── PlayResolution.swift       # play query resolution order
│   │   │   ├── LoveCommands.swift         # love/unlove
│   │   │   ├── SyncPlaysCommand.swift     # sync-plays: record Companion plays in Music.app
│   │   │   ├── HistoryCommands.swift      # recent/rotation
│   │   │   ├── SpeakerCommands.swift
│   │   │   ├── VolumeCommands.swift
│   │   │   ├── AuthCommands.swift
│   │   │   ├── SearchCommand.swift
│   │   │   ├── AddCommand.swift
│   │   │   ├── RemoveCommand.swift
│   │   │   ├── PlaylistCommands.swift
│   │   │   ├── RadioCommands.swift        # radio list/play/add/search
│   │   │   ├── DiscoveryCommands.swift
│   │   │   ├── MixCommand.swift
│   │   │   ├── CLIBridgeGate.swift        # gates a verb into Music.app's body or a Companion one
│   │   │   ├── CLIBridgeDispatch.swift    # the CLI's one dispatch seam: mode read, output lock, mutate
│   │   │   ├── CLIBridgeTransport.swift   # Companion now/pause/skip/back/stop/seek
│   │   │   ├── CLIBridgePlay.swift        # Companion `music play` (resume/N/playlist/album/song/artist/catalog song link)
│   │   │   ├── CLIBridgeSelection.swift   # matches a name against Companion's own library
│   │   │   ├── CLIBridgeNow.swift         # pure now/play-result rendering for Companion output
│   │   │   ├── CLIBridgeReads.swift       # pure renderers: catalog search, station search, discover, playlist/history reads
│   │   │   ├── CLIBridgeListings.swift    # Companion `discover`/`playlist list`/`playlist tracks`/`similar`
│   │   │   ├── CLIBridgeRadio.swift       # Companion `radio search`/`radio add` lookup/`radio play` (never auto-picks)
│   │   │   └── BridgePlaybackRef.swift    # a cached row → a Companion play request, by origin (D3, D6)
│   │   ├── Models/
│   │   │   ├── OutputFormat.swift
│   │   │   └── ResultCache.swift
│   │   └── TUI/
│   │       ├── Terminal.swift             # raw mode + key parsing (timed ESC disambiguation)
│   │       ├── ArtworkStore.swift         # cover-art fetch/cache + render ladder
│   │       ├── KittyGraphics.swift        # kitty graphics protocol (true-pixel covers)
│   │       ├── NowArtwork.swift           # Now-tab REST artwork lookup
│   │       ├── VimKeys.swift              # j/k/h/l, g/G, ctrl-d/u aliases
│   │       ├── LibraryDataSources.swift   # library browse: one AppleScript bulk read, grouped in Swift
│   │       ├── LibraryNav.swift           # Library tab navigation reducer
│   │       ├── RadioCatalog.swift         # catalog station search/resolve (REST)
│   │       ├── RadioNav.swift             # Radio tab navigation reducer
│   │       ├── StationStore.swift         # local favorites (stations.json)
│   │       ├── StationPlayback.swift      # https:// → music:// URL rewrite
│   │       ├── OutputLock.swift           # cross-process lock: a TUI Output switch and a CLI playback change can't race
│   │       ├── MusicAppPauseConfirm.swift # confirms Music.app actually paused before the switch commits to Companion
│   │       ├── PlaylistBrowserModel.swift, PlaylistDataSources.swift
│   │       ├── NowPlayingTUI.swift, TUILayout.swift
│   │       ├── ListPicker.swift, MultiSelectList.swift, VolumeMixer.swift
│   │       └── Shell/                     # unified tabbed shell (bare `music`)
│   │           ├── Shell.swift, Router.swift, Scene.swift
│   │           ├── GlobalKeymap.swift, ShellActions.swift, ControlGrid.swift
│   │           ├── NowPlayingScene.swift, LibraryScene.swift, PlaylistsScene.swift
│   │           ├── RadioScene.swift, SpeakersScene.swift
│   │           ├── NowPlayingStore.swift, PlaybackPoller.swift, PlaybackContext.swift
│   │           ├── AppQueue.swift         # app-owned playlist queue
│   │           ├── QueueResume.swift      # queue save/restore across TUI restarts
│   │           └── ShellChrome.swift, ShellFrame.swift
│   └── Tests/MusicTests/                  # unit suite (parsers, layout, stores, key parsing)
├── docs/
│   └── guide.md                 # This document
├── README.md                    # GitHub-facing docs
└── LICENSE                      # MIT
```

## Auth

The plugin works at three levels depending on what's configured:

| Level | What you need | What you get |
|-------|--------------|-------------|
| **No auth (Free)** | Just install via Homebrew or `scripts/install.sh` | Playback, speakers, verified AirPlay, volume, EQ, now playing, shuffle, repeat, radio favorites (list/play/add by URL), Library tab (artists, albums, songs, 12″/EP/Albums tiers), library search (`music search --library`), local playlist create/add/delete/remove, library-based DJ genre mixes |
| **MusicTUI Companion** | Signed Companion app *(coming soon)* — $12 one-time via Polar for 3 Macs + paired iPhone/iPad, all v1.x updates; auto-starting 14-day free trial; no $99 Apple Developer account | Above + catalog search (songs/albums in CLI, full in TUI), Discover feed, library-clean catalog/Discover playback on Companion output, radio catalog search, per-song Mac USB DAC sample-rate switching, iPhone/iPad DAC endpoints (requires Mac Companion), catalog DJ artist mixes (on Companion output) |
| **Self-hosted REST API (Advanced)** | Apple Developer account ($99/yr) + MusicKit `.p8` key + browser user token | Direct REST API multi-type catalog search, add to library, playlist list/create/add (delete/remove stay on AppleScript), `similar`, `suggest`, `new-releases`, `mix`, `recent`, `rotation`, `discover --recent` |

### Setting up auth

```bash
# 1. Configure your Apple Developer credentials
music auth setup
# Prompts for: Key ID, Team ID, path to .p8 key

# 2. Get a user token (opens browser)
music auth
# MusicKit JS page on localhost:8537 → authorize → token saved

# 3. Verify
music auth status
```

### Config files

```
~/.config/music/
├── config.json      # Key ID, Team ID, key path, storefront
├── AuthKey.p8       # Apple MusicKit private key (ES256)
└── user-token       # User token from MusicKit JS (~6 month expiry)
```

All three are written owner-only: files `0600` in a `0700` directory (since 3.7.1; the embedded auth-page server writes the token the same way). Tighten a pre-3.7.1 install with `chmod 700 ~/.config/music && chmod 600 ~/.config/music/{config.json,user-token,AuthKey.p8}`.

## Troubleshooting

**It says macOS isn't letting this terminal control Music, or nothing works on the first run.** macOS asks once whether your terminal may control Music. If you chose Don't Allow, open System Settings > Privacy & Security > Automation, find your terminal app, and turn on Music under it. MusicTUI picks the change up by itself; if it doesn't, quit your terminal and open it again.

**The equalizer or Genius Shuffle asks for Accessibility.** Both work Music's own controls for you. Turn on your terminal app in System Settings > Privacy & Security > Accessibility, then try again.

**An AirPlay speaker is selected but silent.** While music is playing, run `music speaker verify`. It checks whether your Mac really has a connection to each selected speaker, not only whether Music says so. If one is still silent, click the AirPlay icon in Music, deselect that speaker, then select it again.

**Covers look blocky.** MusicTUI draws covers with characters when it doesn't recognise a terminal that can show pictures. Open it directly in Kitty, WezTerm, Ghostty, or iTerm2 3.5 or later to see real covers.

**`music` isn't found, or an old version runs.** Run `which -a music` to see the copies your terminal can find. The first one listed is the one that runs. If the wrong one is first, remove the copy you don't want: `brew uninstall musictui` removes Homebrew's. If you used the install script and `~/.local/bin/music` isn't listed, add `~/.local/bin` to your `PATH`; the script prints the line to use.

**Homebrew fails or takes very long on an Intel Mac or on macOS 14.** Homebrew may have to build some of what MusicTUI needs from source there. Use the [install script](../README.md#intel-macs-and-macos-14) instead.

## Known Gotchas

| Issue | Cause | Solution |
|-------|-------|---------|
| Parameter error (-50) | AppleScript can't set speaker + play in one call | Split into separate osascript calls (music does this) |
| Auth page won't load | MusicKit JS rejects `file://` origins | Auth page served via localhost:8537 HTTP server |
| MusicKit framework hangs | macOS CLI + MusicKit framework = deadlock | Use pure REST API + CryptoKit JWT instead |
| `MusicLibrary.add()` missing | iOS-only API | Library writes go through REST API |
| Library sync delay | REST writes take 1-3s to appear in AppleScript | LibrarySync model polls and retries |
| AirPods apostrophe | Names like "Anthony's AirPods Pro" break quoting | Speaker commands use fuzzy matching |
| Play shows "Nothing playing" | AppleScript `current track` unavailable during cold start | Retry loop waits up to 3s for track to load |
| ArgumentParser crash on bare invocation | Property wrappers crash when read on directly-constructed structs | Shared logic extracted to standalone functions |
| Speaker shows selected but stays silent (ghost) | Music's `selected`/`active` scripting read-backs can lie about the real session | Run `music speaker verify --json` before touching anything — keep the output as evidence |
| Radio search misses real stations (BBC Radio 1 unresolvable even by id) | Apple's station search/lookup API is shallow and incomplete | Paste the station's share URL — `music radio play <url>` / `music radio add <url>` always works |
| `play track N of playlist X` silently broken | macOS 26 scripting regression | App-owned queue drives playback track-by-track (Autoplay ∞ off) |
| `loved` property errors | macOS 26 renamed it `favorited` | `music love`/`unlove` write `favorited` |
| `current track` reads throw -1728 on streamed tracks | macOS 26 scripting bug (filed FB19908171) | Queue resume anchors by name+artist when the persistent-id read throws |
| An iPhone or iPad Companion row says "blocked  allow Local Network for your terminal in System Settings" | macOS Local Network privacy refuses the `music` binary, and an upgrade installs a new binary that macOS asks about again; over SSH or tmux it cannot ask and refuses silently | Run `music` once in a terminal on the Mac itself and allow Local Network when asked, or switch it on for that terminal in System Settings > Privacy & Security > Local Network |

## Version

Current version: v3.31.0. All five locations stay in sync:
- `.claude-plugin/plugin.json` → `version`
- `.claude-plugin/marketplace.json` → `metadata.version`
- `.claude-plugin/marketplace.json` → `plugins[0].version`
- `tools/music/Sources/Music.swift` → `CommandConfiguration(version:)` (rebuild via `scripts/install.sh` so `music --version` matches)
- this line, which carries the version in prose
