// tools/music/Sources/TUI/MacRouteAlbumPlay.swift
import Foundation

// A Discover or search album, playlist or song on a MusicTUI output, once
// every song is in the library and verified by identity (Option B §1.1 B4,
// §1.3; mac-route-plan.md P9 before it).
//
// Until 2026-12-20 this file held `playAlbumOnRoute`, which added the album's
// missing songs itself and then polled inside the routing boundary, one
// `osascript` per song per poll, swallowing lookup errors (`try?`), and
// refused the whole play when any song had not appeared after twenty checks.
// That is the 61-track bug. The add, the write-ahead record and the batched,
// monotonic wait now live in `LibraryAddAndVerify.swift`, shared by every
// MusicTUI output and run OUTSIDE the boundary; what is left here is the one
// step that differs by output, the play itself:
//
//   - the Mac DAC route: `MacRouteSongPlay`, one song at a time through the
//     rate-aware transition;
//   - AirPlay and this Mac's own output: the app queue, addressed by
//     persistent ID (`liveDiscoverQueuePlayer`).
//
// Neither builds a temporary playlist, so there is nothing to sweep, prove or
// remove; the songs he agreed to add stay in his library.

/// Plays verified songs by identity on whichever MusicTUI output is chosen.
/// Nil when it started; otherwise the sentence saying it did not.
func playVerifiedSongsOnMusicTUI(label: String, songs: [DiscoverQueueSong], route: MacRouteSongPlay?,
                                 queue: DiscoverQueuePlaying?) -> String? {
    guard !songs.isEmpty else { return discoverQueueNotStarted(label) }
    if let route, route.isOn() {
        // Each song under its own title (review I5); a route with no named
        // play (the CLI's) gets the identities alone.
        let started = route.playNamed.map { $0(label, songs) } ?? route.play(label, songs.map(\.hex))
        return started ? nil : macRouteSongPlayNotStarted
    }
    guard let queue, queue(label, songs) else { return discoverQueueNotStarted(label) }
    return nil
}
