# Platform Notes: Scripting Apple Music on macOS

Findings from building MusicTUI against Music.app. Every entry below was observed on a
real system, with the date it was checked. Where a claim has not been re-verified
recently, it says so.

Most of this is undocumented, and several of the failures are silent. If you are
automating Music.app, start here.

Tested on macOS 26 (Tahoe), Apple Silicon, Music.app with an active Apple Music
subscription. Behaviour on earlier macOS versions is untested.

---

## Apple Event cost: the first one is expensive, the rest are nearly free

Measured 2026-07-25, five runs each, steady state after warm-up:

| Operation | Wall time |
|---|---|
| Bare process spawn (`/usr/bin/true`) | ~0 ms |
| `osascript` startup, no Apple Events (`-e 'return 1'`) | ~50 ms |
| Precompiled `.scpt` + 1 Apple Event to Music | ~140 ms |
| `osascript -e` + 1 Apple Event to Music | ~160 ms |
| Same script, 8 properties instead of 1 | ~210 ms |

Two consequences:

**Compiling the script is not the bottleneck.** A precompiled `.scpt` saves roughly
20 ms out of 160. Caching compiled scripts is close to pointless.

**Establishing the channel to Music.app is the bottleneck.** The first Apple Event
costs roughly 90 ms once you subtract `osascript` startup. Each additional property
in the same script costs about 7 ms. That is a 13x difference, so the single most
effective optimisation is putting more properties into one script rather than issuing
several.

Because the cost is per *invocation* rather than per *query*, the language calling
`osascript` is irrelevant to performance. Swift, Rust, Go, and Python all wait the
same ~150 ms.

## `current track` throws -1728 for tracks outside your library

On macOS 26, reading `current track` properties fails for anything not in the user's
library, including streamed catalog tracks:

```
error "Music got an error: Can't get name of current track." number -1728
```

The same failure hits `duration of current track` and `player position`.

Confirmed by Apple DTS on the Developer Forums
([thread 798267](https://developer.apple.com/forums/thread/798267), verified
2026-07-25). Quinn "The Eskimo!" at DTS: *"if I had to guess I'd say this is just a
bug."* A second DTS engineer noted it "could be interpreted as either a bug or an
enhancement request", and a filed report was later classified as a duplicate of a bug
assigned to the Music app team. Filed separately from here as FB19908171.

Verified 2026-07-25 that library tracks are unaffected: reading `name` and
`persistent ID` of a paused library track returns normally. The breakage is scoped to
non-library sources, which matches the forum thread.

**Workaround:** never assume identity reads succeed. Fall back to name plus artist
when `persistent ID` throws, and treat a missing `duration` as a valid state rather
than an error.

## Pre-release tracks are in your library and silently refuse to play

An album added before its release date appears in the library with a full tracklist.
The unreleased tracks report `cloud status = prerelease`, and `play track N of
playlist "Library"` on one of them **does nothing**. No error, no audio, no change to
`player state`.

Verified 2026-07-25 on an album releasing 2026-08-28:

```
osascript -e 'tell application "Music" to get cloud status of \
  tracks of playlist "Library" whose album is "Mere Mortals"'
→ prerelease, subscription, prerelease, prerelease, prerelease, subscription, ...
```

12 of 14 tracks were `prerelease`. Only two would play.

**Workaround:** filter by `cloud status` before queueing, and use a *denylist*, not an
allowlist. Exclude `prerelease`, `removed`, and `no longer available`. Local files
report other values including `unknown` and must stay playable, so allowlisting breaks
them.

## A library album's artist credit does not always match its stored album artist

The artist string shown by the Apple Music API can differ from the `album artist`
stored in the local library. Observed divergences on the same album:

- Separator: `"A, B"` from the API versus `"A & B"` in the library.
- Per-track soloists: on classical and collaborative releases, `artist` differs on
  nearly every track.

So this matches nothing:

```applescript
tracks of playlist "Library" whose album is X and (artist is A or album artist is A)
→ 0 tracks
```

while `whose album is X` alone returns all 14.

**Workaround:** match on album title, then disambiguate in your own code with
punctuation folded (`", "`, `" & "`, case). Do not fold `"and"`, which changes real
titles.

Found 2026-07-24, fixed in MusicTUI 3.8.1.

## A `whose` fetch returns tracks in Library position order, not album order

`every track of playlist "Library" whose album is X` yields tracks in ascending
Library `index` order, which need not match the album's track order. Observed
2026-07-27 on a 14-movement album: the fetch arrived with Movement 2 first and
Movement 1 third. A player that queues the fetch result as it arrives can start an
album mid-way.

**Workaround:** read `disc number` and `track number` per track and sort in your own
code. Every track tested returned a positive integer for both; guard the reads
anyway, since other per-track reads (`cloud status`) can throw on local files.
MusicTUI treats 0 or a failed read as no number, sorting those tracks last in
fetched order.

Found 2026-07-27, fixed in MusicTUI 3.8.2.

## AppleScript has no concept of a radio station

Verified 2026-07-25: the string `station` does not appear **anywhere** in Music.app's
scripting definition.

```
sdef /System/Applications/Music.app | grep -ci station
→ 0
```

What does exist is `radio tuner`, `radio tuner playlist`, and `radio tuner playlists`.
These are vestigial legacy Internet Radio, holding `URL track`s whose `address` is a
plain stream URL. They are unrelated to Apple Music stations.

A station URL sitting in your library as a `URL track` is an inert bookmark. Calling
`play` on it stops the player silently: no error, no stream, no audio.

**What does work** (observed 2026-07-15, re-verified 2026-08-25): take the station's
REST `url` and rewrite the scheme from `https://` to `music://`, then `open` it.

```
open "music://music.apple.com/us/station/apple-music-1/ra.978194965"
```

Music.app comes forward, `player state` becomes `playing`, audio starts, and an
existing AirPlay route survives. The same URL with `https://` opens Safari instead,
so the scheme rewrite is the entire trick.

Verified 2026-08-25 for a personal station too (`ra.u-…`, the "Made for You" station,
`format: tracks`, `hasDrm: false`), not just the live ones: opening its URL switched
playback away from an unrelated playing track and started station audio.

### The scheme is a station play verb, not a general play verb

Measured 2026-08-25, three ways, all negative:

```
open "music://music.apple.com/us/album/glory-single/6795095658"          → no playback
open "music://music.apple.com/us/album/glory/6795095658?i=6795095659"    → no playback
osascript -e 'tell application "Music" to open location "music://…?i=…"' → no playback
```

Music.app did not come forward and `player state` did not change in any of the three.
The control in the same session, a station URL, played immediately. A station URL is an
action, so it autoplays; an album or song URL is a location, and Music.app treats it as
one. There is no known way to make a catalog album play from a URL.

A playing station has no track model. It surfaces as a `URL track` whose `name`,
`artist`, and `album` update per song, but `duration` is `missing value`,
`player position` pins at `0.0`, and `current stream title` stays `missing value`.

## The stations REST endpoint has no browse-all

Catalog stations need only a developer token, no user token. But an unfiltered
`GET /v1/catalog/{storefront}/stations` returns `400 Missing Parameter`. You must pass
`ids`, `filter[featured]=apple-music-live-radio`, or `filter[identity]=personal`.

Station `playParams` contain `{format: stream, hasDrm: true, kind: radioStation,
stationHash: …}`. The DRM'd handle is why no AppleScript path exists.

Observed 2026-07-15, not re-verified.

## Personal and artist stations have a track feed, live stations do not

Undocumented, found 2026-08-25 by probing. A `GET` returns `405 Method Not Allowed`
rather than `404`, which is what gives the route away:

```
GET  /v1/me/stations/next-tracks/{stationId}  → 405 Method Not Allowed
POST /v1/me/stations/next-tracks/{stationId}  → 200, two catalog songs
```

Five successive POSTs to a personal station returned ten distinct songs with no repeat,
so it behaves as a rolling feed rather than a fixed list. It requires a Music User Token
(`403` without one) and it returns full catalog song objects, ids included.

The DRM boundary holds exactly where `playParams` says it does. A live station
(`format: stream`, `hasDrm: true`, for example Apple Music 1) returns `{"data": []}`.
Only `format: tracks` stations, which is what personal, Discovery, and
"& Similar Artists" stations are, produce songs.

Not established: whether draining this feed advances the station's real playback state
for the listener.

## The library API is add only

Verified 2026-08-25 against a Music User Token. Adding works, removing does not:

```
POST   /v1/me/library?ids[songs]=…       → 202 Accepted
DELETE /v1/me/library/songs/{id}         → 401
DELETE /v1/me/library/playlists/{id}     → 401
```

Every deletion has to go through AppleScript (`delete` on the track or playlist), which
succeeds without an error and without raising a confirmation dialog. The practical
consequence is that nothing can clean up a library write unless Music.app is running and
scriptable, so there is no such thing as a headless cleanup pass.

Timing note for the add: the response is `202`, not `200`, and materialization is
asynchronous. One song appeared in `/v1/me/library/songs` after about 2 seconds, four
songs after about 6 seconds. Any fixed sleep after an add is a race.

## Adding a catalog song to a playlist also adds it to your library

Measured 2026-08-25. Creating a library playlist with catalog song ids in
`relationships.tracks` does not just populate the playlist:

```
POST /v1/me/library/playlists  with 4 catalog song ids
→ playlists 52 → 53,  songs 14167 → 14171,  albums 2958 → 2959
```

Deleting the playlist afterwards leaves the songs and the album behind. A playlist is
therefore not a lighter-touch container for catalog content than the library itself.
This happens server side through the API, so Music.app's own "add to library" preference
does not govern it.

## Deleting a library track collapses the queue that pointed at it

Measured 2026-08-25, and the two halves are different:

Deleting the **currently playing** track does not stop it. A track removed from the
library mid-play kept playing normally, well past the point of removal.

Deleting the **rest of the queue** destroys it. After adding a four track album, playing
it, and then removing all four tracks from the library, `next track` became a silent
no-op: the position simply advanced on the one track still sounding. Music.app's play
queue holds references to library rows rather than copies, so the playing track survives
on already buffered audio while everything behind it becomes unreachable.

Deleting the **playlist** the queue came from is safe. With the same album played from a
temporary playlist, deleting that playlist mid-play left the queue intact and
`next track` continued to advance through the remaining tracks. The queue depends on the
library rows, not on the container that seeded it.

## The EQ scripting interface reports state that disagrees with the UI

`EQ enabled`, `EQ preset`, and `current EQ preset` are all declared in the scripting
definition. They do not all work, and one of them lies.

Four reads taken back to back on 2026-07-25, same moment, nothing touching the app:

| Read | Result |
|---|---|
| `name of every EQ preset` | works, returns the full list |
| `EQ enabled` | `false` |
| `name of current EQ preset` | `-1728` error |
| Music.app's own EQ window | **on, preset "Small Speakers"** |

So enumerating presets is fine, reading the current preset throws the same `-1728` seen
on `current track`, and `EQ enabled` returns a value that contradicts the actual state
of the app.

The obvious explanation, that the EQ was simply switched off and therefore had no
current preset, does not survive. The equalizer was on the whole time.

**Caveat on which one is right.** The "on, Small Speakers" reading comes from the
equalizer window rather than from AppleScript, so strictly this documents a
*disagreement* between two interfaces to the same state. Confirming which is ground
truth means opening Music's Equalizer window and looking. Either way, the two do not
agree, and code that trusts `EQ enabled` will be wrong at least some of the time.

**Workaround:** do not trust EQ reads. Probe every EQ read and write, and treat a
returned value as a hint rather than as state. If you need the real setting, read the
equalizer window through the Accessibility API instead.

## Kitty graphics: deleting a placement does not keep the image data

If you render cover art with the [kitty graphics
protocol](https://sw.kovidgoyal.net/kitty/graphics-protocol/), do not assume
transmit-once works.

The protocol's delete actions suggest that `d=i` removes placements while keeping
image data resident, so a later `a=p` could re-display an already-transmitted image
without resending bytes. **This does not hold on real terminals.** Re-placing without
re-transmitting renders nothing.

The failure mode is nasty: each image displays correctly exactly once per session.
Scroll a list down and back up and every cover is blank. It is invisible in long
lists, because nobody re-checks a cover they already scrolled past.

Worse, this was pinned by a passing unit test asserting that the second call returned
no transmit escape. The test encoded the bug, so it stayed green permanently.

**Workaround:** re-send the cached transmit escape whenever the placement changes.
Cache the encoded PNG, not the decision to skip sending it.

Also worth knowing:

- Send `q=2` on every command. Without it, terminal replies corrupt a raw-mode key loop.
- `f=100` accepts PNG only. Convert JPEG first.
- A placement stretches to fill its cell rectangle, while `chafa` letterboxes. Clamp
  the rectangle to a square equivalent (cells are roughly 1:2) or art comes out
  stretched.

Found 2026-07-15 as a shipped bug in MusicTUI 3.6.0, fixed the same day.

---

## `include=library` tells you what a user owns, never who added it

Verified 2026-08-27, both directions, against a real library.

`GET /v1/catalog/{sf}/songs?ids=a,b,c&include=library` reports library membership
for many catalog songs in a single request, with a user token. A song the user
owns comes back with one entry under `relationships.library.data`, and that
entry's `id` is the library id, for example `i.OWGzxc4eMxPv`. A song they do not
own comes back with an empty array.

Membership is three valued in practice, and the distinction matters if you plan
to act on it. Only an explicitly present empty array proves absence. An absent
`relationships` block, an absent `library` key, an absent `data` key, a `data`
value that is not an array, and an entry carrying no `id` all mean the API said
nothing useful. Treating any of those as "not in the library" is how you end up
deleting somebody's music.

The important limit is what this cannot tell you. It reports **ownership at the
moment you ask**, not **authorship**. Check before an add and check again after,
and all you have proved is that a row appeared between two observations. If the
user added the same catalog song in Music.app during that window, the identical
library id and persistent id appear, and nothing distinguishes their action from
yours. Apple exposes no created-by attribution for a library row, so any cleanup
built on a before and after comparison can delete music the user added
deliberately.

## There is no safe automatic cleanup for catalog tracks you add

Following from the two notes above, and measured 2026-08-27.

Playing catalog content requires copying it into the library first, because
`music://` plays only stations and the REST API has no play verb. Removing those
rows afterwards is where it breaks down.

Two AppleScript forms exist and neither is usable for automatic cleanup:

| Form | Effect |
|---|---|
| `delete track N of playlist "<a user playlist>"` | Unlinks from that playlist only. Library count did not move, 14192 to 14192, while the playlist emptied. |
| `delete (every track of playlist "Library" whose persistent ID is "...")` | Deletes the library row, 14192 to 14191. |

The first is the intuitive one and it is a silent no op on the library. Cleanup
built on it reports success, empties the playlist, and leaves every song behind.

The second does delete, and that is the problem: it will delete whatever you name,
and per the note above you cannot prove you are the one who added it.

AppleScript also cannot address a REST library id at all. Its dictionary exposes
`id` as an integer, `database ID` as an integer, and `persistent ID` as sixteen
hex characters. None of them is or derives from `i.OWGzxc4eMxPv`. Measured on a
single real track: `database ID 28277`, `id 49796`, `persistent ID
4AA20FFE48BCDF9C`, against a REST library id of `i.1YEo2uLBV16r`. Any pairing has
to be built while a playlist containing the rows still exists, using position as
the join key, and it is unrecoverable once that playlist is gone.

Matching on name is not an escape. The same probe found five separate rows titled
"Hand In Glove" in one library.

A playlist name alone cannot prove who created it. For old Discover copies,
MusicTUI relies on its recovery records or asks before deleting a playlist.
Deleting a playlist leaves its library songs in place.

## Discover playback and your library

The temporary playlist method tested on 2026-08-27 added catalog songs to
the library. Deleting the playlist left those songs behind.

MusicTUI won't add catalog songs to your library for playback without your permission.

With web data today, Discover supports browsing and station playback only.
It refuses songs, albums and playlists even if you own every track. The
web API’s `relate=library` returns a REST library ID. AppleScript needs a
persistent ID, and Discover cannot reliably translate between them.

With MusicTUI Companion (coming soon) as the data source and MusicTUI as
the output, Discover and its `/` search play owned songs by verified
persistent ID without asking. They use MusicTUI’s queue or the Mac DAC
route and ask before adding confirmed missing songs. Those songs stay in
your library.

Discover no longer creates temporary playlists. In an interactive terminal,
`music playlist cleanup` lists eligible `__discover__ ` playlists and asks
before deleting them by persistent ID and exact name. Without a terminal
it only lists them. Open recovery records are left to legacy recovery.

Cleanup deletes playlists starting with `__temp__` or `__album__ ` (with
the space) without asking, even ones you made. Playing or paused playlists
are protected across all three prefixes. `music play` can
also delete unused `__album__ ` playlists without asking.

## `play playlist` is bounded, `play track N of playlist` is not

Measured 2026-08-27 against a five track temp playlist, checking `current
playlist` and stepping to the end each time.

| AppleScript | `current playlist` becomes | What happens at the end |
|---|---|---|
| `play playlist "X"` | `X` | plays the five tracks and stops |
| `play track N of playlist "X"` | `Music` | queue is library rooted and continues into unrelated artists |
| `play playlist "X"`, then `play track N of playlist "X"` | `Music` | worse, `next track` becomes a permanent no op |

**Correction, 2026-09-01: the third column is Autoplay conditional and this
table does not say so.** The Autoplay setting was not recorded when these runs
were made, and it decides what happens at the end of a queue. Read the next
section before relying on any "stops" or "continues" claim above. The middle
column is not conditional: the collapse of `current playlist` to `Music` was
reproduced with Autoplay both on and off.

The second form reads like a scoped play and is not one. It is a track play
command that happens to name a playlist: Music.app plays the song, discards the
playlist as context, and roots the queue in the library. The first form
establishes a real playlist context, and `next track` then navigates inside it.

This matters for any tool that builds a temporary playlist to play a specific
album. If you start it with `play track N` you get correct audio for that track
and a queue that wanders into the rest of the library once the album ends, which
looks like a queue bug and is not.

`set current playlist` is not writable, so there is no way to attach a context
after the fact. It fails with error `-10006`.

One workaround exists and is worth knowing about: `play playlist "X"`, then
`pause`, then `next track` repeated, then `play`, keeps the bounded context the
whole way and lands on any chosen track silently. It costs one Apple Event per
step, it requires sequential non-shuffled playback, and on a setup where
transport control travels over AirPlay that is a lot of control traffic to start
one song. MusicTUI uses guarded paused stepping for native playlist jumps
in Up Next (`NativePlaylistJump`). This keeps the playlist active even when
the selected song is outside the library. With Companion data (coming soon),
Discover uses MusicTUI’s own queue for library songs on local output.

## Autoplay decides whether a bounded play stays bounded

Measured 2026-09-01 on macOS 26.x, one machine. The container was a throwaway
playlist of two local library tracks, 23.8s and 35.7s, 59.5s in total, built by
duplicating existing rows rather than adding anything. Shuffle was off and
repeat was off for every run, read back from `shuffle enabled` and `song repeat`
immediately before each play. **The playing process exited before any
observation was taken:** the play was one `osascript` invocation and every
reading came from a separate short lived invocation afterwards, so nothing of
the tool was resident while the queue ran.

| Autoplay | Context while playing | At the container's end |
|---|---|---|
| off | container name held, across the internal track advance | playback stopped, `current playlist` threw, still stopped 20s later |
| on | container name held, across the internal track advance | playback continued into a track that was not in the container, `current playlist` threw |

State was polled every 5 seconds. Audio began at about t+5 in both runs. With
Autoplay off the stop landed between t+60 and t+65 against a 59.5s container,
and the player was watched to t+85 without moving. With Autoplay on the
unrequested track was already playing at t+65 and was still playing at t+90.

**Control, so that the toggle is measured rather than assumed.** The same
conditional split appeared on `play track N of playlist "Library"`: with
Autoplay off it played the one track and stopped, between t+25 and t+30 on a
23.8s track and watched to t+45; with Autoplay on the identical call continued
into an unrequested track. `current playlist` read `Music` while the requested
track played and threw once Autoplay had taken over. This control is scoped to
`playlist "Library"` as the source. The 2026-08-27 table above used a temp
playlist as the source and was not re-measured, so its end of queue claim is
flagged rather than rewritten.

Library state was unchanged across all runs: 14,251 tracks before and after,
user playlists returned to their starting count once the container was deleted
by exact name, and both seed tracks remained in the library exactly once.
`duplicate` into a playlist adds no library rows.
Measured again on 2026-09-03, four times across two albums: the row that
`duplicate` creates in a playlist keeps the source track's `persistent ID`, which
is what lets a temporary container be confirmed by identity rather than by count.

**Autoplay is absent from the scripting interface and from preferences.** The
string does not appear anywhere in Music.app's `sdef` output, a 608 line dump
that contains `shuffle enabled` in the same read, and no autoplay, infinite or
up next key exists in `com.apple.Music` defaults. Reading it through the
accessibility API failed with "osascript is not allowed assistive access". So an
application cannot read this setting, cannot set it, and cannot verify it before
depending on it. The only control is the infinity button in Music's own Up Next
panel, which the user has to click. Anything that requires Autoplay off can
document the prerequisite, and that is all it can do.

The consequence for tool design is worth stating plainly. A temporary playlist
played with `play playlist` is bounded, but conditionally. Building a scoped
command line album play on that form would fix the end of album wander only for
users who have already turned Autoplay off, and the tool cannot detect the users
for whom it will not work, nor warn them. That makes it a product boundary
question rather than an implementation detail. It is recorded here without being
answered.

## The REST library and the AppleScript library are the same library

Measured 2026-08-28. Both surfaces were walked to exhaustion on one 14k track
library and compared row by row, to decide whether AppleScript can replace the
REST `/v1/me/library` reads for browsing your own library. It can.

| Collection | REST (`meta.total`) | AppleScript | Relation |
|---|---|---|---|
| Songs | 14,201 | 14,223 (`count of tracks of playlist "Library"`) | REST is a strict subset |
| Albums | 2,963 | 2,962 distinct (album, album artist) | Equal up to name drift |
| Artists | 1,760 | 1,762 distinct album artist | Equal up to name drift |

**Songs.** Every REST row has an AppleScript row with the same name, artist and
album. The 22 rows only AppleScript sees are all accounted for:

- 12 are local duplicates: two library rows with different `persistent ID`s for
  one subscription track (seven from one album, five from another). REST returns
  one row per song, AppleScript one per library entry.
- 4 have `cloud status` of `no longer available` and an empty album field. The
  other 100 rows with that status are present in REST, so the status alone does
  not exclude a row.
- 2 are not songs at all: a bonus footage video and a purchased PDF booklet.
  REST `songs` never lists them.
- 4 are name or album drift on the REST side: `Silhouettes` against
  `Silhouettes (I, II, III)`, `Blue Monday '88` against `Blue Monday`, a remix
  suffix, and one row whose album field is empty in AppleScript and filled in
  REST.

**Albums and artists.** After loosening the match to ignore punctuation,
diacritics, edition parentheticals and `EP` suffixes, five album titles and
three artist names still differ, and in each case REST carries the older
metadata: an album REST still titles by the single it was, an artist REST lists
under a name the band no longer uses while REST's own `songs` already credit the
new one, and an artist with eleven REST songs who has no REST artist row at all.
The REST `artists` collection is not derivable from the REST `songs`
collection; the AppleScript one is.

**Cloud status is not an iCloud marker.** 1,528 tracks report `unknown`, and all
of them are in REST. `unknown` is what a subscription track reports until the
app resolves it, not a local-only file.

**Cost.** The REST walk took 206 s for songs, 47 s for albums and 7 s for
artists, at 100 rows a page. The AppleScript read of seven properties for every
track took 26 s in one call, and that time is the per-row concatenation loop,
not the property reads: each `every track of lib` property get is a single
Apple Event. Keep serialisation bulk too, or the win evaporates.

**What this settles.** A keyless Library tab built on AppleScript sees more of
the library than the REST one does, never less. Where the two disagree the
AppleScript metadata is the newer of the two.

## A Homebrew bottle keeps a code signature only if Homebrew never touches the Mach-O

Checked 2026-08-29, Homebrew 6.0.20, Apple Silicon, macOS 26. This matters if
you want a signed binary in a bottle, for instance to use a framework that
checks the signing team such as MusicKit.

The mechanism, read from the installed Homebrew source
(`Library/Homebrew/extend/os/mac/keg.rb`, `codesign_patched_binary`, and
`keg_relocate.rb`): Homebrew re-signs a Mach-O file ad hoc only after it has
patched that file. On Apple Silicon the re-sign is done in Ruby (ruby-macho);
on Intel it shells out to `codesign --sign -` and only when its edit broke an
existing signature (brew issue 23418). Files it does not patch are left
byte for byte as they were. `docs/Bottles.md` in the brew repo describes the
three cellar classes but says nothing about signing.

Measured with the `music` binary signed with an Apple Development identity
(team 8NS66RKB45), one keg, three bottles, four pours:

| Case | What Homebrew did | Signature after |
|---|---|---|
| `brew bottle --skip-relocation`, poured into the same Cellar | nothing to the file | real, byte identical |
| natural bottle (prefix dependent, `cellar` omitted), poured into the same Cellar | nothing to the file | real, byte identical |
| same bottle, `--force-bottle` into a different prefix | poured, nothing to the file | real, byte identical |
| bottle of a binary carrying an `LC_RPATH` into the Cellar | rewrote the rpath to `@@HOMEBREW_CELLAR@@` at `brew bottle` time, re-signed ad hoc; pour rewrote it again to the new Cellar and re-signed ad hoc again | ad hoc, team not set, `codesign --verify` passes |

Two details worth knowing:

- The signature is lost at `brew bottle`, before any user pours anything.
  The placeholder rewrite happens on the build machine, so a signed keg with
  any Cellar reference in an install name or rpath ships unsigned.
- A prefix dependent bottle is not relocated at all. Poured into a Cellar
  other than the one it was built for, Homebrew silently builds from source
  instead (`poured_from_bottle: false`, "built in 41 seconds"). Only
  `--force-bottle` pours it, and then the embedded `/opt/homebrew/bin/`
  string is left pointing at the old prefix.

So a signed bottle is possible on one condition: the binary must contain no
Cellar path in any load command. Plain strings such as `/opt/homebrew/bin/`
are fine; they are neither rewritten nor re-signed. The `music` binary meets
the condition today (its only prefix reference is a string, its rpaths point
at the Swift runtime and `@loader_path`), so it bottles as
`:any_skip_relocation` when asked to and keeps whatever signature it was
given.

## Homebrew pours an older macOS bottle when there is no exact match

Checked 2026-08-30, Homebrew 6.0.20. This decides how many bottles a small tap
has to build, and the answer is fewer than one per macOS release.

The mechanism, read from the installed Homebrew source
(`Library/Homebrew/extend/os/mac/utils/bottles.rb`, `find_older_compatible_tag`):
when a formula declares no bottle for the running system's exact tag, brew looks
for one whose macOS version is less than or equal to the running version on the
same standardized architecture, and pours that instead of building. The
comparison only ever runs downward. A bottle built on macOS 26 is never poured
on macOS 15, so building on the newest system you have is the one choice that
covers nothing but itself.

So bottle coverage is a floor rather than a list. One bottle built on the oldest
macOS you support covers every newer macOS on that architecture.

When more than one older bottle qualifies, the order of the `sha256` lines
decides, not the version. Checked 2026-10-17, Homebrew 7.0.9, macOS 27.0.1
(bottle tag `arm64_golden_gate`): the fallback is `tags.find` over the
formula's declaration order, so it takes the first same-architecture line
whose macOS is older or equal. MusicTUI 3.20.8's block listed `arm64_sonoma`
before `arm64_tahoe` (the workflow sorted tags alphabetically), and the Studio
poured the Sonoma bottle on macOS 27. `brew ruby` against the same tags with
`arm64_tahoe` first chose `arm64_tahoe`. The 2026-08-30 measurement below used
a one-tag formula, so it could not show this. List Apple Silicon before Intel
(`brew audit --strict` enforces that much) and newest macOS first within each,
as Homebrew core does; `bottles.yml` emits that order. A newest-first block
audited clean in a throwaway tap, and an Intel-first control failed with "ARM
bottles should be listed before Intel bottles".

Measured on 2026-08-30, and it is worth measuring rather than trusting the
source read. A bottle built on `macos-14`, declared in the formula as
`arm64_sonoma` and nothing else, offered through a `file://` root_url, was
installed on macOS 26 Apple Silicon. Homebrew printed `Pouring
musictui-3.10.1.arm64_sonoma.bottle.tar.gz` rather than building, `brew test`
passed, and the poured binary reported its own version correctly. So the
fallback is real, and a binary built against the macOS 14 SDK runs unmodified
on macOS 26.

Verify a poured binary by its keg path, never by name. On this machine
`music` on `PATH` resolves to a local development build, and Homebrew says so
in a hint that is easy to scroll past. Use `"$(brew --prefix <formula>)/bin/<name>"`
or the check silently passes against the wrong binary.

For a tap that builds on GitHub-hosted runners, that floor is set by which
runner images exist, and two of them are on a clock:

| Runner | Bottle tag | Covers | Until |
|---|---|---|---|
| `macos-14` | `arm64_sonoma` | Apple Silicon, macOS 14 and newer | 2026-11-02 |
| `macos-15` | `arm64_sequoia` | Apple Silicon, macOS 15 and newer | while macOS 15 is supported |
| `macos-26` | `arm64_tahoe` | Apple Silicon, macOS 26 and newer | current |
| `macos-15-intel` | `sequoia` | Intel, macOS 15 and newer (MusicTUI no longer builds this) | August 2027 |

`macos-14` began deprecation on 2026-07-06 and is fully unsupported on
2026-11-02 (actions/runner-images#13518), so a bottle covering Apple Silicon
Sonoma can be produced for a limited time only. After that the oldest available
Apple Silicon runner is `macos-15`, and because the fallback never reaches
upward, Sonoma machines return to building from source unless the formula's
floor moves with it. MusicTUI made that swap on 2026-10-25, a week early to
stay clear of the last brownout windows: it builds `arm64_sequoia` on
`macos-15` and keeps the formula floor at Sonoma, so Apple Silicon Sonoma
installs from source.

`macos-15-intel` is the last x86_64 image GitHub will offer, scheduled through
August 2027 (actions/runner-images#13045), after which x86_64 is unsupported on
GitHub Actions entirely. There is no Intel Sonoma runner at all, so an Intel Mac
on macOS 14 has no bottle path and never will.

MusicTUI removed its `macos-15-intel` job on 2026-12-24. In run 50629863864
(2026-12-20, v3.30.0) `brew install --build-bottle` refused, because it will not
build a bottle when a dependency has none, and on that runner Homebrew could not
install `chafa` and 45 other dependencies from bottles. Its warning in that log
says it no longer builds bottles for macOS on Intel. Releases 3.30.0 and 3.31.0
have Apple Silicon bottles only. A plain `brew install` on an Intel Mac may need
to build dependencies from source; that has not been tested here.

One consequence worth stating plainly for anyone copying this: a bottle you can
no longer rebuild is not coverage. The bottles already attached to a published
release keep working, but every new release needs its own, so a tag whose runner
has been retired quietly stops being covered at the next version bump rather
than at the retirement date.

## Music reports the delivered sample rate over AppleScript, and did not move the device to match

Measured 2026-09-05 on one Mac Studio running macOS 26, with an SSL 2+ USB
interface, and Lossless set to Hi-Res in Music's settings for the lossless
runs. Twenty-seven plays across nine tracks, each read at least once during
playback and most of them twice.

At rest, `sample rate` on a library track did not expose the hi-res variant:
across a 14,271 row library it was 44100 on 14,093 rows and never above
48000, although 779 of those rows have a hi-res lossless variant in the
catalog. During playback
the same property on `current track` reports the stream Music is actually
delivering: 96000 while a hi-res lossless stream played, 48000 for a Dolby
Atmos or 48 kHz AAC stream, 44100 for 44.1 kHz content of either codec. It
stayed at the content rate when the output device's rate was switched under
it. Two neighbouring properties do not follow the stream: `kind` kept
reporting "Apple Music AAC audio file" while ALAC played, and `bit rate`
reported 256 during lossless playback. So the rate is readable and the codec
is not, and 44.1 kHz AAC and 44.1 kHz ALAC read the same.

The output device's nominal rate did not follow the content by itself in any
run. With a 96 kHz or a 192 kHz stream playing, the interface stayed at 48
kHz until something set it. Setting `kAudioDevicePropertyNominalSampleRate`
on the interface, to a value inside its advertised ranges, read back within
0.6 to 0.75 s in seven switches, the interface's physical format followed,
and Music kept playing with its position advancing across every switch.
Music's own audio queue for a lossless play was created with a 96 kHz ALAC
source format, its decoder logged 24-bit LPCM at 96 kHz, both with the
device still at 48 kHz, and the queue was not recreated when the device
rate changed. What that queue presents to Music's output unit, and where a
48 kHz device gets reconciled with 96 kHz content, is not exposed by Music's
log or the audio daemon's, so nothing here says whether Music itself
converts. Changing the system default
output device mid-play was followed live too. Whether a switch is audible was
not measured.

Music's own log, at debug level in a live `/usr/bin/log stream --process
Music` only, names the HLS alternates it chooses (`audio-alac-stereo-96000-24`,
`audio-alac-stereo-192000-24`, `audio-stereo-256`) and logs
`SetStreamedLosslessLimits 0` with Lossless off and `2` with Hi-Res on.
Albums that carry a Dolby Atmos mix played as Atmos, 16 channels at 48 kHz,
both on the Studio Display speakers and through a two-channel USB interface
while Music's Atmos setting was Automatic. With that setting Off, the same
album streamed its 192 kHz 24-bit ALAC alternate, Music logged "alac, high
res lossless, 24 bit, 192.0 kHz", the AppleScript rate read 192000, and the
interface switched 48 to 192 kHz and back under it with playback continuing.

## Music's Lossless setting was neither writable nor readable from an SSH-spawned shell

Measured 2026-09-05 from a shell whose responsible process was an SSH login.
Music reads a `losslessEnabled` key and a
`preferredStreamPlaybackAudioQuality` key from its preferences (its own
lookups are logged), but writing them with `defaults`, as a boolean, as the
integers 2 to 5, or as the strings `HLSLossless` and
`HLSHighResolutionLossless`, with or without relaunching Music, never changed
what it streamed. The checkbox in Music's Settings did. After that toggle,
`defaults read com.apple.Music` reported the domain did not exist and
`defaults export` returned an empty plist, while the plist file itself had
grown and could not be opened directly. A Terminal-spawned shell and a signed
app are untried. From that shell, Lossless mode was visible only through the
delivered stream: the AppleScript rate shows a hi-res stream, and at 44.1
kHz only Music's live log separates ALAC from AAC, since both read 44100.

## A process tap on Music delivered silence without a privacy grant, and an SSH-responsible process could not request it

Measured 2026-09-05 on one Mac. `AudioHardwareCreateProcessTap` on Music's process
object succeeded, the aggregate device started, and every capture was all
zeros, for a FairPlay stream and for an unprotected local file alike. The
privacy daemon's log said why: "Policy disallows prompt for
Sub:{/usr/libexec/sshd-keygen-wrapper} ... access to kTCCServiceAudioCapture
denied". The responsible process for a shell reached over SSH cannot show the
system-audio-recording prompt, so the tap is created and then muted. The
tap's format was also 48000 Hz while the device ran at 96000; it does not
follow the device.

## `current AirPlay devices` is empty when only the computer is selected

Measured 2026-09-05. With the Mac itself as the only selected output,
`current AirPlay devices` returns an empty list. `every AirPlay device whose
selected is true` returns the computer device, and `set current AirPlay
devices to {...}` by name restores a route. Inside a `tell application
"Music"` block, a variable named `names` resolves to Music terminology and
fails with -1727, `first` is a reserved word, and `AppleScript's text item
delimiters` resolves to a Music constant and fails with -10003; build strings
by concatenation and split outside the block.

## An open Settings window makes scripted playback a silent no-op

Measured 2026-09-06. With a Settings window open in Music.app, three scripted
`play` calls across two call forms all returned success and started nothing, over
about eight minutes. Each command exited 0, `player state` stayed `paused`,
`current track` kept throwing -1728, and no audio began.

At least one of those plays was deferred rather than dropped. When the window was
closed at 09:00:58 a play began immediately, at whatever volume the player was
already holding, and ran until it was stopped. Music's own log matches: the
blocked minutes carry volume changes and nothing else, with no queue set and no
item change, and the moment the window closed a `SetPlaybackQueue` command was
delivered and the now playing item changed. What the log does not show is what
became of the other two plays, so read this as one command surviving the block
rather than as a queue that replays everything in order.

Nothing in the log names the window. An `osascript` process could not see it
either, because the accessibility route is refused to a shell reached over SSH; a
locally launched or accessibility-authorised process was not tried. From the
outside this is indistinguishable from a broken track, a broken output device or
a dead playback engine. Ruled out by evidence before the window was found: the
track, the play form, the network, the audio device layout, and any logged alert.

Two practical consequences. If a scripted play returns success and nothing
happens, look at the Mac's screen before debugging anything else. And a command
sent during the block may still run when it lifts, so set the volume first rather
than assuming a silent no-op stays silent.

## With nothing loaded Music reports `paused`, and `stop` does not change it

Measured 2026-09-06 and re-observed 2026-09-07 on macOS 26.6.2. A Music.app with
no track loaded does not report `stopped`. `player state` reads `paused`, and
both `current track` and `current playlist` throw -1728. Sending `stop` in that
state returns success and leaves `paused` behind it. Both observations agree, on
two different days.

One route to a genuine `stopped` was measured: playing a single library track
with `sound volume` set to 0 and then sending `stop` reached `stopped` with no
current track, in about half a second (2026-09-06, one observation). Whether any
other verb reaches it without loading something was not tested.

`set mute to true` is not available as the quiet half of that recipe. It was
refused with Music error 9038 on both days, once during the Settings-window block
above and once in an ordinary empty state with no window open, so the refusal is
not a symptom of that block. Both observations had nothing loaded; whether mute
is settable with a track loaded was not tested.

This matters to any script that reads `stopped` as the idle state and `paused` as
a user who is listening and has paused. An idle Music.app reports the second, and
`stop` will not move it to the first.

## The main library's display name is localized

Observed 2026-12-30 on macOS 27.3 (26C60), with Music.app in French and
MusicTUI 3.31.0. `name of library playlist 1` returned `Bibliothèque`.
Addressing the same library as `playlist "Library"` threw -1728, while
`library playlist 1` returned 12,887 tracks and filtered `whose` reads worked.
The Library tab consequently reported `Couldn't read the Music library`.

**Workaround:** address the main library as `library playlist 1`, never by its
localized display name. Keep ordinary user playlists quoted by name. Queue
sources need an explicit internal main-library marker so a user playlist actually
named `Library` is not redirected to the main library. Context recognition should
likewise compare persistent IDs with `library playlist 1`, using the name only
when the ID is unreadable.

Old persisted queues are deliberately not rewritten automatically: a saved plain
`Library` can be either the old main-library marker or a real user playlist.
New queues use the explicit marker; automatically retargeting an ambiguous saved
name could play the wrong container.

## Corrections

If any of this is wrong or has changed in a later macOS release, please open an issue.
Dated observations are more useful than confident ones, and a correction with a
version number is the most useful thing you can send.
