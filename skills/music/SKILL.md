---
name: music
description: "Apple Music in your terminal. Play tracks, route to AirPlay speakers and AirPods, search 100 million songs, build playlists, play radio stations, discover new music, favorite tracks, seek within a song, browse your listening history, browse your library by artist, album, or track. This is the plugin's only entry point: there are no separate slash commands, so EVERY music request comes here: transport, playback routing, search, library, playlists, radio, discovery, eq, equalizer, bass, treble, 'sound like'. Trigger on anything music-related: playing a song, pausing, skipping, switching speakers, adjusting volume, seeking within a track, searching the catalog, adding tracks to the library, building or managing playlists, finding similar music, checking what's playing, favoriting a song, recalling recently played music, browsing your library by artist or album, adjusting the equalizer, playing or favoriting a radio station. Covers casual requests too: 'put on some house music', 'pause the music', 'next track', 'find me something like this', 'switch to my AirPods', 'add the bedroom to the group', 'turn down the kitchen', 'search for Gypsy Woman', 'add that track to my library', 'make a playlist from those results', 'add this to my workout playlist', 'play Kid A in the kitchen and living room at 60%', 'love this track', 'skip ahead 30 seconds', 'what was that song I played earlier', 'more bass', 'make it sound like a nightclub', 'turn off the EQ', 'put on BBC Radio 1', 'play Apple Music 1', 'what radio stations do I have', 'favorite this station', 'add this radio station'. Handles Apple Music, AirPlay, HomePod, AirPods, Bluetooth audio, albums, artists, playlists, radio stations, recommendations, new releases, listening history, heavy rotation, equalizer presets, and any audio routing on macOS."
---

# Apple Music Controller

Control Apple Music from the terminal via the `music` CLI. All commands run as bash; use `music` for structured operations, with `--json` for machine-readable output.

## If the CLI is not installed

If `command -v music` fails, do NOT improvise AppleScript fallbacks. Tell the user the CLI needs a one-time build and point them at the install script, then retry after they run it:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/install.sh"   # from the plugin
# or, in the repo: scripts/install.sh
```

## Standing rule: never add to the library unless asked

MusicTUI won't add catalog songs to your library for playback without your permission.

Today, catalog playback through the web API needs both a developer token and an Apple Music user token.

Never add songs, albums or playlists to the user's library unless the user explicitly asked for that add in this conversation ("add this to my library", "make a playlist of these", "put it in my workout playlist"). That means:

- Never pass `--add-to-library` on your own, not even to make a play work.
- Never run `music add`, or `music playlist add` / `create` / `create-from` / `mix` with catalogue songs, as a workaround for playing something. Those commands add the songs to the library.
- A request to play or listen is not a request to add.

**When a catalog song play is refused for this reason** (exit code **7**), nothing was added and nothing played. Both forms name the exact command to retry (with `--json`: the `retry` field, and the song's `catalogueID`).

- **"... isn't in your library. Playing it would add N songs ... run: music play "https://music.apple.com/.../song/<id>" --add-to-library"**: the song is confirmed not in the library. Ask the user, in one question, whether to add it, naming the count from the message: "'Kid A' isn't in your library. Add its 1 song to your library and play it, or cancel?" Only on their yes, run **exactly the command the message names** (the song link with `--add-to-library`), never `music play N --add-to-library` again: the last search's results may have changed, and the link is bound to the one song they agreed to. On no, stop.
- **"MusicTUI couldn't check whether ... is in your library, so it won't add it to play it. ... run: music add --id <id>"**: membership couldn't be proven either way. `--add-to-library` cannot help here and is refused for it too. Tell the user, and only if they ask to add it, run the `music add --id <id>` it names, then the `music play "<link>"` it names.

**Listen on this Mac requires MusicTUI Companion (coming soon).** Do not offer it as available today. With a compatible Companion licence, `music play "<Apple Music song link>" --listen-on-mac` or `music play N --listen-on-mac` for a catalog song plays without adding anything. Never combine it with `--add-to-library`. MusicTUI pauses local playback and AirPlay or DAC rate switching. Testing on macOS showed AAC playback at 44.1 kHz.

During the session, bare `music play` resumes Companion playback. Both `music pause` and `music stop` pause it. Use `music skip`, `music back` and `music seek` for transport and `music now` or `music output` for status. Run `music output return` or press `o` on Now or Output to restore the previous output. MusicTUI stays paused.

Up Next is empty during that session. After `music skip` or `music back`, the reply can name the previous song. Refresh with `music now` before reporting the title. Catalog DJ mixes require iPhone or iPad.

**Making a playlist from catalogue songs, or adding catalogue songs to a playlist** (`music playlist create` with catalogue results, `create-from`, `mix`, `music playlist add`, `music add ... --to`) is an explicit add: those songs are added to the library too, and the output says so ("... (songs also added to your library)"; `songsAlsoAddedToLibrary` in `--json`). Run it only when the user asked for that playlist or that add, and pass that note on to them.

## Fast path: play requests

For any request shaped like "play X [on/in speakers] [at volume%] [shuffle]", forward the user's words to `music play` in ONE bash call: strip only the leading "play" and any % sign. The CLI's parser deterministically extracts speaker names (including several at once), volume, filler words ("in", "the", "and", "at", "on"), and a trailing "shuffle":

```bash
music play kid a in the kitchen and living room at 60
music play jazz for cooking kitchen 40 shuffle
```

Naming speakers routes playback to exactly those speakers (it deselects the rest). Don't pre-chain `music speaker` + `music volume` for simple play requests: `music play` does all three. If the query itself contains a speaker-like word, use the explicit flags (`--song`, `--album`, `--playlist`) instead. Named-speaker plays are verified automatically once playback starts (`✓ <speaker> verified (…)`); a route that can't be verified prints `✗ <speaker> NOT verified` with a manual check (deselect and reselect it in Music's AirPlay menu); that doesn't prove it's silent. One that can't be checked prints `route not checked` or `routed but unverified`. Nothing is rerouted automatically.

## Architecture

The music CLI has two backends:
- **AppleScript**: playback, speakers, volume, now playing, library browsing (no auth needed)
- **REST API**: catalog search, library writes, playlists via API, discovery (needs auth)

## With MusicTUI Companion (coming soon)

MusicTUI Companion is a separate, licensed app. Don't offer it as available
today. It adds two separate things, both chosen on the TUI's **Output** tab:

- **Music data.** Companion on this Mac supplies search, Discover, the library
  and playlists, with no developer key. MusicTUI still plays through Apple's
  Music player. Choosing the user's Mac in the MusicTUI Companion section keeps
  that player, but sends its sound to the Mac, makes the chosen DAC the Mac's
  sound output and switches its sample rate per song where the DAC supports it.
- **An iPhone or iPad as the output.** The paired device plays the music itself.
  Companion then supplies the music data too.

`music now --json` tells you about the output only. Check for `error` first:
that is a failed read, not an answer. Otherwise `"output": "bridge"` means an
iPhone or iPad is the output, `"output": "listen_mac"` means Listen on this Mac
(see the standing rule), and no `output` key means MusicTUI is the output.
Nothing in it says where the music data comes from; if it matters, ask the user
what the Output tab shows.

### Whenever Companion supplies the music data, on either output

```bash
music play --playlist "Top 25 Most Played"         # plays in order
music play --playlist "Top 25 Most Played" shuffle  # trailing "shuffle" shuffles it; also for --album
music play --album "Kid A" --artist "Radiohead"
music play --song "Idioteque" --artist "Radiohead"
music play --artist "Radiohead"
music search --library "Idioteque"                 # songs only; then: music play N
music search "Idioteque"                           # catalog: songs and albums only
music play "https://music.apple.com/us/song/idioteque/1440830346"  # song links only
music play "https://music.apple.com/...?i=1440830346"              # an album link that names a song works too
music radio search "apple music"
music radio play "apple music 1"
music discover --json --limit 4
music playlist list
music playlist tracks "Top 25 Most Played"
music similar "Idioteque" --artist "Radiohead"
music recent
music rotation
```

- **Plain `music play <words>` refuses.** There is no fast path here (speaker
  names, filler words, volume). Name what to play with `--playlist`, `--album`,
  `--song` or `--artist`, or search and run `music play N`.
- The named forms play from the library only, with no catalog fallback. A
  unique exact match wins, then a unique partial match. Ambiguous matches
  refuse with a list. Use the exact name, or add `--artist` for a song or album.
  `music playlist tracks` finds a playlist the same way.
- Only songs are numbered for `music play N`; albums in a catalog search aren't.
  After the music data or the output changes, search again before using a number.
- An album link without a song ID (`?i=`), a playlist link or a station link
  counts as plain words and refuses. For a station, use `music radio play "<link>"`.
- **A catalog song** plays without being added on an iPhone or iPad. On the
  MusicTUI output it follows the standing rule at the top.
- **Companion results can't feed `music add N` or a playlist write.** The whole
  command refuses if one of the numbers came from Companion.
- `music radio play` tries the user's favorites first, then a station search. It
  never picks between two matches; it refuses with the list.
- **Refused:** bare `music similar`, `music suggest`, `music new-releases`,
  `music discover --recent` and `music playlist temp`. Some messages say to
  switch Output to MusicTUI. That is not enough while Companion supplies the
  music data: the user must also choose **Stop using MusicTUI Companion for
  music data** on the Output tab. Say so, and leave the choice to them.

### Only when an iPhone or iPad is the output

- `music play` (resume), `pause`, `skip`, `back`, `stop`, `seek`, `shuffle
  [on|off]` and `repeat off|one|all` control the device. If it doesn't offer the
  last two, MusicTUI says `No shuffle or repeat on Companion.` and changes nothing.
- `music volume` and `music speaker` refuse. Set the volume on the device.
- Commands that act on the current track refuse, because MusicTUI's own current
  track isn't what is playing: `music love`, `music unlove`, `music remove` and
  `music add --to` with no song. For `add --to`, name the song.
- `music eq` still changes only Apple's Music player, not the device.
- `music now --json` has no `album`, `duration`, `position`, `speakers` or
  `live`; a `queue` object can appear. Text output tags the title `[Companion]`.
- A play can queue fewer songs than asked, when the device doesn't have some or
  they are videos. The result line gives the counts; pass them on.

**MusicTUI doesn't count these plays.** It never adds what an iPhone or iPad
plays to the play counts in Apple's Music player on this Mac. `music sync-plays`
is left over from when Companion played on the Mac; today's Companion has no
plays to give it. Never tell the user that it will count a device's plays.

## Playback (no auth for local playback)

```bash
music play                                    # resume (shows now playing + speakers)
music play "Working Vibes"                    # play a playlist by name
music play "Working Vibes" shuffle            # play with shuffle
music play 3                                  # play result #3 from last search (in the library; else exit 7, see the standing rule)
music play "https://music.apple.com/us/song/1581424482" --add-to-library  # ONLY after the user said yes, exactly as the exit-7 message names it
music play "Working Vibes" kitchen 20         # play on Kitchen speaker (only) at vol 20
music play "Working Vibes" kitchen 20 shuffle # routed + shuffled
music play kid a in the kitchen and living room at 60  # multi-room: filler words OK, group volume
music play deck and pool                      # resume on Deck + Pool (exactly those)
music play "Gypsy Woman" "Tom Misch"          # song + artist; a catalog song not in the library: exit 7
music play "https://music.apple.com/...?...i=1581424482" # catalog song URL; quote it in zsh; not in the library: exit 7
music play --playlist "Working Vibes"         # explicit playlist flag
music play "Gypsy Woman (Quarantine Sessions)" # play matching local Library album/song
music play --album "Kid A" --artist "Radiohead" # explicit local Library album + artist; also `music play "X"` when X resolves to an album
                                                # creates temp playlist, bounded only when Autoplay off; see TUI Autoplay note
                                                # if the name matches more than one distinct album, nothing plays; add --artist or a more specific name
music play --song "Get It Done" --artist "Fouk"  # search library + play
music play --verbose                          # diagnostic output on stderr
music pause
music skip                                    # next track
music back                                    # previous track
music stop
music now                                     # what's playing + speakers
music now --json                              # structured: track, artist, album, speakers, state
music seek +30|-30|90|1:30                    # seek within the current track
music shuffle                                 # toggle (or: music shuffle on|off)
music repeat off|one|all
music love                                    # favorite the current track
music unlove                                  # unfavorite
music sync-plays                              # leftover: old plays by Companion on this Mac; never an iPhone's or iPad's
```

## Speakers (no auth)

```bash
music speaker list                            # all AirPlay devices + status (writes to cache)
music speaker list --json                     # structured device list
music speaker kitchen                         # add kitchen (prefix match)
music speaker kitchen 40                      # add kitchen at volume 40
music speaker kitchen stop                    # remove kitchen from group
music speaker airpods only                    # deselect all, select airpods only
music speaker 1 2 5                           # add speakers by index from last list
music speaker wake                            # verify all active speakers and report; resets nothing
music speaker wake kitchen                    # select a specific speaker, then verify and report
music speaker verify                          # network-truth verdict for all selected speakers
music speaker verify kitchen                  # verify one speaker (--json for structured output)
music speaker set "Kitchen"                   # hidden alias (skill compat)
music speaker add "Bedroom"                   # hidden alias
music speaker remove "Bedroom"                # hidden alias
```

`music speaker <name>` (add), `set`, and `only` verify the route automatically while playing: output gains a `✓ <speaker> verified (…)` line, and a route that can't be verified prints `✗ <speaker> NOT verified` with a manual check; nothing is rerouted automatically (since 3.24.2). On macOS 27.0.1 MusicTUI was seen unable to read the Mac's connection list, so routes may show `route not checked` or `routed but unverified` instead of `✓ verified`. While paused, routing can't be network-verified, so it prints `Route set; will verify on next play.` and re-checks when playback starts. Scripting's own claims (`selected`, `active`) are shown as advisory only, not trusted, because they can lie. Routing to the Mac's own output is never "verified": local output has no AirPlay session.

## Volume (no auth)

```bash
music volume                                     # show current volume per speaker
music volume 60                                  # set all active speakers to 60
music volume up                                  # +10 on all active speakers
music volume down                                # -10 on all active speakers
music volume kitchen 80                          # set Kitchen to 80 (name resolved)
```

## Equalizer (no auth)

Real Music.app EQ control. Venue presets are created on first selection and
persist as real presets (visible in Music's own EQ window). Live EQ control
drives the Equalizer window via UI scripting (Music's scripting API for live
EQ state is broken): it needs Accessibility permission for the terminal and
opens Music's Equalizer and moves it out of view without bringing Music
forward; the window may appear briefly or on another display. On a permission error, relay the command's hint:
it names the exact System Settings toggle.

| Request | Command |
|---|---|
| "make it sound like a dungeon" / "nightclub mode" | `music eq dungeon` / `music eq nightclub` |
| "more bass" | `music eq "Bass Booster"` |
| "flat" / "turn off the EQ" | `music eq flat` / `music eq off` |
| "what's the EQ?" | `music eq` |
| "remove the venue presets" | `music eq remove-pack` |

Venue pack: Nightclub, Dungeon, Open Air, Concert Hall, Jazz Club, Stadium,
Cathedral, Late Night. Any other name forwards verbatim; Music's built-in
presets (Acoustic, Hip-Hop, Loudness, …) all resolve. Unknown names print
near-matches.

## Radio (favorites/URL: no auth · search: developer token)

```bash
music radio list                              # your favorite stations
music radio play "bbc radio 1"                # play a favorite by name (fuzzy match)
music radio play "https://music.apple.com/us/station/apple-music-1/ra.978194965"  # play a URL directly
music radio add "https://music.apple.com/us/station/apple-music-1/ra.978194965"   # favorite a station by URL
music radio search "deep house"               # search catalog stations
```

`music radio play <name|url>` is the entry point for casual requests: "put on
BBC Radio 1", "play Apple Music 1", "put on some radio". It checks favorites
first (no network), then treats the argument as a URL if it looks like one,
then falls back to catalog search, which needs a developer token. A station
plays via its share URL with the scheme swapped from `https://` to `music://`;
no AppleScript, no MusicKit, and the current AirPlay route survives.

**Apple's station search is shallow and unreliable**: roughly 5-7 results, no
pagination, and it misses real stations outright. It can't find BBC Radio 1 at
all, not even by its own catalog id, though the station plays fine once you
have its URL. When `music radio search` or `music radio play <term>` comes
back empty, do NOT tell the user the station doesn't exist; ask them for the
station's share URL from music.apple.com (or the Music app's share menu) and
play or favorite that instead:

```bash
music radio play "https://music.apple.com/us/station/<slug>/<id>"
music radio add "https://music.apple.com/us/station/<slug>/<id>"
```

Favorites are stored locally at `~/.config/music/stations.json` and don't sync
to other devices.

## Search (catalog: developer token · library: no auth)

```bash
music search "Bohemian Rhapsody Queen"        # search songs (writes to cache)
music search "Fouk" --limit 20               # control result count
music search "house" --types songs,albums,artists,playlists  # multi-type catalog search
music search "The Smiths" --library          # search YOUR library (no token, Music's own library)
music search "kid a" --library --types playlists             # library, specific types
music search --artist "Radiohead"             # narrow the query text by artist (on --library these filter the library, not the query text)
music search --album "OK Computer"            # narrow the query text by album
music search "query" --json                   # structured results with catalog IDs
```

`--types` accepts any of `songs,albums,artists,playlists` (default `songs`). Only songs are numbered/cached for index-based `add`/quick-pick; albums, artists, and playlists print with their catalog/library ids.

## Add to Library (requires user token)

Only when the user asked to add (see the standing rule at the top). These commands are themselves the user's consent for the add they name, so run exactly the one asked for.

```bash
music add "Get It Done" "Fouk"                # search + add top result
music add 3                                   # add result #3 from last search
music add --id 1844648631                     # add by catalog ID
music add --to "House"                        # add current song to playlist
music add --to "House" --to "Chill"           # add current song to multiple playlists
music add 3 --to "House"                      # add result #3 to playlist
```

## Remove from Playlist (requires user token)

```bash
music remove                                  # remove current song from current playlist
music remove "House"                          # remove current song from "House"
music remove all                              # remove current song from all playlists
```

## Playlists (requires user token for API, AppleScript fallback for local)

```bash
music playlist list                           # list all playlists
music playlist tracks "Working Vibes"         # list tracks in playlist
music playlist create "New Playlist"          # create empty playlist
music playlist create "New Playlist" 1 3 5    # create from result indices
music playlist add "House" 1 3 5              # add result indices to existing playlist
music playlist add "Working Vibes" "Song" "Artist"  # add track by name
music playlist delete "Old Playlist"          # delete (via AppleScript)
music playlist remove "Playlist" "Song"       # remove track
music playlist share "Playlist" --imessage "+1234567890"  # share via iMessage
music playlist share "Playlist" --email "a@b.com"         # share via email
music play --song "Teardrop"                 # plays exactly that song, then stops
music play "Teardrop" "Massive Attack"       # same, title + artist

music playlist temp "Song1" "Artist1" "Song2" "Artist2"   # temp playlist, play; hidden from the rail, cleanup is manual
music playlist create-from "Song1" "Artist1" "Song2" "Artist2" --name "My Mix"  # create + populate
music playlist cleanup                        # get approval first (see below)
```

**Warning:** `music playlist cleanup` deletes playlists whose names start with `__temp__` or `__album__ ` (including the trailing space) without asking, even ones you made. It protects playing or paused playlists. `music play` can also delete unused `__album__ ` playlists without asking. Before running cleanup, check the local Music app’s playlist names for both prefixes, show the user any matches and get their explicit OK. Never assume a matching playlist belongs to MusicTUI. In an interactive terminal, cleanup lists eligible old `__discover__ ` playlists and asks before deleting them. Without a terminal it only lists those leftovers. Get separate approval before answering yes.

## Discovery (requires user token)

```bash
music similar                                 # similar to now playing
music similar Hotel California                # similar to a specific track (--artist to narrow)
music discover                                # your Discover feed: curated rails + recently played
music discover --all                          # every rail the API returns, in Apple's own order
music discover --recent                       # just the Recently Played rail (mixed types)
music discover --json --limit 5               # rails as JSON
music recent                                  # recently played tracks (needs user token; cached for `play N`)
music rotation                                # your heavy-rotation music
music suggest                                 # suggest tracks from now playing
music suggest 10 --from "Working Vibes"       # suggest from playlist vibe
music new-releases --like-current             # new releases from current artist
music new-releases --artist "Fouk"            # new releases from specific artist
music mix --artists "Fouk,Floating Points" --count 20 --name "Friday Mix"  # mixed playlist
```

## Interactive TUI (requires real terminal, not Claude Code)

```bash
music                                         # unified shell: Now / Discover / Library / Playlists / Radio / Output tabs
```

Bare `music` is the main interactive surface: a tabbed shell with **Now**, **Discover**, **Library**, **Playlists**, **Radio**, and **Output** tabs. (`music now` also opens it when run in a terminal; use `music now --json`, or pipe `music now`, for a single snapshot. `music playlist <subcommand>`, documented above, runs outside the TUI; delete and cleanup can ask for confirmation in a terminal.) Four one-shot quick pickers also exist for terminal/slash-command use: bare `music speaker` (AirPlay picker), bare `music volume` (mixer), and the `music similar` / `music suggest` result pickers.

TUI behavior: the Now tab shows the current album context; selecting a playlist on the Playlists tab pins it on the Now tab. Cursor movement is local and fast. On the Output tab, toggling a speaker on while playing verifies the route and toasts if it couldn't be verified. The Library tab (no token needed) browses your library in three sub-views: Artists, Albums, Songs (opens on Artists), switched with `[`/`]`; Enter opens an album's tracks (or drills Artist → their albums → tracks), `p` plays and `s` shuffles the item in focus. On the Artists list, `a` cycles a track-count filter: All → 12″/EP (artists with a 2 to 5 track release) → Albums (artists with a 6+ track album), separating 12″s/EPs from full-album deep cuts; the raw list otherwise includes every artist with any library track (even one pulled in by a single playlist song). Library and Playlists heroes show real cover art (fetched once, disk-cached; gradient placeholder while loading or when no cover can be found).

With Shuffle off, you can jump forward or backward in Up Next when Apple’s Music app is already playing a supported playlist with songs outside your library.

**Discover today.** With web data, Discover lets you browse and play stations. It refuses to play songs, albums and playlists, even if every song is in your library. Browse For You, with Recently Played first, then drill into a rail and its track list. Each level remembers its cursor and scroll position. Use `r` to refresh, `←` or `Esc` to go back and `→` to drill in without playing. `Enter` plays a station, opens an album or playlist, or expands `View all N`. Discover no longer creates temporary playlists.

**With MusicTUI Companion as the data source (coming soon)**, `/` searches the catalog. `Enter` plays a rail song or starts at the selected track and continues to the end of the album or playlist. `p` plays a whole album or playlist and does nothing on stations, track rows or `View all N`. MusicTUI turns Shuffle off for albums and playlists.

On MusicTUI output with Companion data, Discover and search play library songs without asking. The prompt offers `[A]` only for confirmed missing songs, which stay in the library. `[Esc]` cancels. If only some arrive, choose `[Enter] Play available (N/M)`, `[C] Check again` or `[Esc] Cancel`. The standing rule still applies.

The Radio tab browses **Favorites · Live · Personal** stations, switched with `[`/`]` (Favorites needs no token; Live and Personal need a developer token). `Enter` plays, `f` favorites/unfavorites, `/` opens a catalog search (hits land in the list, `Esc` clears back to the sub-view), `a` opens an add-by-URL field: paste a station URL to favorite it directly; anything that isn't a URL redirects to `/` instead of being guessed at. Only `↑↓`/`j`/`k` and `Enter` move and play; no page/home/end jumps.

TUI controls: `1/2/3/4/5/6` switch tabs (Now / Discover / Library / Playlists / Radio / Output), `Tab`/`Shift-Tab` cycle tabs, `[`/`]` switch Library sub-view or Radio Favorites/Live/Personal, `↑↓` navigate (`PgUp/PgDn/Home/End` for long lists, Now/Playlists/Output/Library only), `Enter` play/open selected, `←→` switch focus (Now) or adjust volume (Output), `[`/`]` seek 30 seconds (Now), `Space` pause, `</>` previous/next track (full up/down through the playlist), `z` shuffle-play (`s`/`m`/`r`/`g` shuffle/order/repeat/Genius on Now), `l` favorite (Now), `f` favorite (Radio), `+/-` volume, `n` next-up options (Now), `/` filter playlists (arrows navigate while typing) or search the Radio catalog (Enter runs the search), `Esc` back, `q` or `Ctrl-C` quit (Ctrl-C quits even from inside a search or filter field). Playlist track-play requires Music's Autoplay (∞) turned OFF: it drives playback track-by-track and needs each track to stop at its end. CLI album playback (`music play --album`) is bounded the same way and needs the same setting.

## Result Cache

Search, similar, suggest, new-releases, and playlist tracks write results to `~/.config/music/last-songs.json`. Speaker list writes to `last-speakers.json`. Follow-up commands reference results by index:

```bash
music search "house"        # results cached as 1, 2, 3...
music play 3                # play result #3
music add 3                 # add #3 to library
music add 3 --to "House"    # add #3 to playlist
music playlist create "House" 1 3 5  # create playlist from results
```

Rows from `music search --library` are tagged as library rows; index follow-ups on them (`add`, `playlist add`, `playlist create`) need no token, and `music add N` on one reports that it is already in your library instead of calling the API.

## Auth Management

```bash
music auth status                             # check config + token status
music auth setup                              # guided setup (key ID, team ID, .p8 key)
music auth                                    # open browser for user token
music auth set-token <TOKEN>                  # save user token from browser
```

## Auth Tiers

| Tier | What works | What doesn't |
|------|-----------|--------------|
| No auth | play, pause, skip, back, stop, now, shuffle, repeat, speaker, volume, radio list/play/add, search --library | search, add, playlist (API), similar, suggest, new-releases, mix, radio search |
| Developer token only | Above + search, radio search | add, playlist (API), similar, suggest, new-releases, mix |
| Both tokens | Everything | — |
| MusicTUI Companion as music data (coming soon; no tokens) | play (named forms, `N`, a song link), search (songs and albums; `--library` songs), radio, discover, playlist list/tracks, `similar` with a title, recent, rotation | plain `play <words>`, playlist temp, bare similar, suggest, new-releases, `discover --recent`; on an iPhone or iPad output also speaker, volume, love, unlove, remove, and `add --to` with no song. `add`, `mix` and adding catalog songs to a playlist need both tokens; an empty playlist, or adding a library song by title, needs none |

## Workflow: Complex Requests

**Minimize tool calls.** Chain independent commands with `&&` in a SINGLE bash call where possible.

"Play X on speaker Y at volume Z" is NOT a multi-step request: `music play` handles routing and volume natively (see Fast path above):

```bash
# ONE command, not a chain
music play Working Vibes in the kitchen at 60 shuffle
```

For "find house tracks and make a playlist" (the user asked for a playlist, so building it is the add they asked for; catalogue songs put in it join their library too):

```bash
# Step 1: search to find tracks (results cached automatically)
music search "house Fouk Chris Lake FISHER" --limit 20 --json
```

```bash
# Step 2: create playlist from cached results by index
music playlist create "House Vibes" 1 3 5 7 9
```

```bash
# Step 3: play it
music play "House Vibes" shuffle
```

For bulk operations where you have title/artist pairs, use `create-from` (ONE command for all tracks):

```bash
music playlist create-from "Losing It" "FISHER" "Coconuts" "Fouk" "Stay With Me" "Chris Lake" --name "House Vibes"
```

**Rules:**
- Use result indices (`music playlist create "Name" 1 3 5`) when building from search results
- Use `create-from` when you have title/artist pairs from other sources
- Never chain `music speaker` + `music volume` + `music play` for a play request: one `music play` call does all three
- Use `--json` on search to get structured results for parsing
- Both `create-from` and index-based create handle errors gracefully
- After `music search "query" --library`, build playlists by index without a token: `music playlist create "Name" 1 2 3`. Mixed catalog and library rows need the user token for the catalog rows only; library rows are added either way.

## Output Modes

- **Default:** Human-readable text for terminal
- **`--json`:** Structured JSON for scripting and Claude

Always use `--json` when you need to parse the output programmatically.

## Error Handling

- **Exit code 7, "... isn't in your library. Playing it would add N songs to your library (M already there). ... run: music play "<song link>" --add-to-library"**: Nothing was added and nothing played. Ask the user whether to add the N songs and play, or cancel (standing rule at the top). On their yes, run exactly the command it names (the song link, not `play N` again).
- **Exit code 7, "MusicTUI couldn't check whether ... is in your library, so it won't add it to play it."**: membership couldn't be read, so no play will add it, `--add-to-library` included. Only if the user asks to add it: the `music add --id <id>` it names, then `music play "<song link>"`.
- **"Update MusicTUI Companion to listen on this Mac."** Companion is too old for Listen on this Mac (coming soon). Explain the update requirement and offer ordinary playback under the standing rule.
- **"Listening on this Mac without adding needs a MusicTUI Companion licence."** The licence does not allow Mac listening. Companion may supply its own licence message. Explain it and offer ordinary playback under the standing rule.
- **"Listening on this Mac without adding. Run music output return to go back to ... first."** The saved output name replaces `...`. An active listening session blocks another play. Ask whether to return. Only on yes, run `music output return`, then retry the requested play under the standing rule.
- **"Config not found"**: Run `music auth setup`
- **"This command requires Apple Music authorization. Run: music auth"**: Run `music auth`
- **"User token expired or invalid (status 401)..."** (or 403): Run `music auth` again
- **"No tracks found"**: Try a broader search query
- **"No station found for..."**: Radio search is shallow; ask the user for the station's share URL from music.apple.com and use `music radio play <url>` / `music radio add <url>` instead
- **Speaker commands fail**: Check exact speaker name with `music speaker list`
- **"Volume is MusicTUI only; ..."** / **"AirPlay applies on the MusicTUI output; ..."**: an iPhone or iPad is the output. Volume is set on the device; speakers need the MusicTUI output.
- **"MusicTUI Companion output is selected, and ... isn't available from the CLI on MusicTUI Companion yet."**: plain `play <words>`, a link that isn't a song, or `playlist temp`. For the first two, use a named form or a song link. Switching Output alone doesn't bring them back while Companion supplies the music data.
- **"Say what to play: music play --playlist \"<name>\" (or --album, --song, --artist); add shuffle to shuffle it."**: plain words don't play while Companion supplies the music data. Retry with the matching flag.
- **"Not available with MusicTUI Companion data in this version."**, or a message that `music suggest` or `music new-releases` needs something Companion "doesn't serve", or **"MusicTUI Companion doesn't serve the Recently Played rail. ..."**: only available without Companion's music data (see "With MusicTUI Companion"). Plain `music discover` does work.
- **"MusicTUI Companion catalogue search returns songs and albums only in this version."** / **"MusicTUI Companion library search returns songs only in this version."**: drop the other `--types`.
- **"MusicTUI hasn't finished switching to MusicTUI Companion. ..."**: the user has to finish or stop it on the Output tab.
- **"MusicTUI Companion output is selected, so MusicTUI's current track is not what you are hearing. ..."**: for `similar` and `add --to`, name the song. `love`, `unlove` and `remove` can't name one and need the MusicTUI output. `suggest` and `new-releases` don't work with Companion's music data at all, whatever the message advises.
- **"Result N came from a MusicTUI or catalogue listing, so MusicTUI Companion can't play it by its own id."** Search again with Companion selected and use the new result number.
- **"Result N came from MusicTUI Companion's library, and that saved result can't be used on this route."** Search again with `music search --library` on the selected route.
- **"Result N came from MusicTUI Companion's catalogue search, and that saved result can't be used on this route."** Repeat the catalog search without `--library` on the selected route.
- **"Result N came from before MusicTUI switched to MusicTUI Companion; search again."** Refresh the search before using a number.
- **"Result(s) N came from MusicTUI Companion. Adding MusicTUI Companion rows to your library or a playlist isn't supported yet; ..."**: `add N` and `playlist create/add` can't take a Companion row by number. For a song the user asked to add, `music add "<title>" "<artist>"` still works with both tokens.
- **"'<name>' matches N favourite stations..."** / **"'<name>' matches N stations..."**: `radio play` with Companion never guesses between two or more matches; for favorites, use the exact name or the station URL; for search results, paste the station URL.
- **"Output is being switched; nothing was changed. Try again."** / **"Output changed to ... while this command ran; nothing was changed."**: Another MusicTUI process (the TUI, most likely) changed the Output tab at the same moment. Retry the command.
- **"MusicTUI Companion is still playing."** (from `music pause`): the device didn't confirm that it paused. Try `music pause` again, or check the device.
