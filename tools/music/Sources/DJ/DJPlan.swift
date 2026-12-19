// tools/music/Sources/DJ/DJPlan.swift
//
// What the DJ box carries from the DJ's answer to the play: the PLAN (the exact
// queue behind the line, frozen), the stamp it was asked under, and the words
// the box says. A plan is made once and played at most once, straight away.
import Foundation

/// Where the world stood when a request was sent (at Enter): both routing
/// epochs and the play serial. A plan plays only while all three still hold.
struct DJStamp: Equatable {
    let epoch: Int
    let dataEpoch: Int
    let playSerial: Int

    var routing: (epoch: Int, dataEpoch: Int) { (epoch, dataEpoch) }
}

/// A plan's frozen queue. The play is exactly this.
struct DJPlan: Equatable {
    enum Payload: Equatable {
        /// Catalogue ids for one `slice.queue` on a SpanDAC output.
        case artistMix(DJArtistMix)
        /// MusicTUI's own data: persistent-ID queue entries, in play order.
        case genreOpen(AppQueue)
        /// SpanDAC's data: the library rows in play order (shuffled), and the
        /// server's pick as read, for the re-check at Enter.
        case genreSpanDAC(rows: [MusicRow], pick: DJSpanDACGenrePick, title: String)
    }

    let payload: Payload
    /// The one line shown (after "Playing: "): the interpreted kind, artist or genre, and the exact scope.
    let line: String
    let stamp: DJStamp
}

/// A background request's answer, as the box applies it.
enum DJOutcome: Equatable {
    case message(String)
    /// The DJ understood and is looking things up (the artist, era, mood, or genre).
    case working(String)
    case pick(artist: String, hits: [CatalogueHit],
              resolvedArtists: [CatalogueHit] = [], remainingArtists: [String] = [],
              pendingAlbums: [String] = [])
    case plan(DJPlan)
}

// MARK: - The words

let djUnsupportedRequest =
    "The DJ can do artist, album, or multi-artist mixes, genres, unheard genres, eras, and moods."

/// A reader call that has not answered by then is abandoned.
let djReaderTimeoutSeconds: TimeInterval = 20
/// The `failed` reading's text for it, shown as it is (no "couldn't read that" prefix).
let djReaderTimedOutLine = "The DJ took too long to answer. Try again."
func djFailedLine(_ text: String) -> String { "The DJ couldn't read that: \(text)" }

/// Said (and the coordinator's own sentence) when an artist mix would play on the MusicTUI output,
/// the Mac DAC route included (D3: artist mixes stay iPhone and iPad only).
let djArtistMixSpanDACOnly =
    "The DJ plays artist mixes on an iPhone or iPad \(companionName) only. Pick one on the Output tab."

/// An artist mix reads Apple's catalogue through SpanDAC.
let djArtistMixNeedsSpanDACData = "The DJ's artist mixes need \(companionName) data on this Mac."

let djChangedLine = "The output or music source changed since the DJ answered; nothing played. Ask again."

func djNoArtistFound(_ name: String) -> String { "No artist found for \(name)." }

func djNoGenreSongs(genre: String, days: Int) -> String {
    "No \(genre) songs you haven't played in \(days) days."
}

func djNoPlainGenreSongs(genre: String) -> String {
    "No \(genre) songs found in your library."
}

func djNoAlbumFound(album: String, artist: String?) -> String {
    let cleanAlbum = DJBoxModel.clean(album)
    if let artist {
        let cleanArtist = DJBoxModel.clean(artist)
        if !cleanArtist.isEmpty {
            return "No album matching '\(cleanAlbum)' by \(cleanArtist) found."
        }
    }
    return "No album matching '\(cleanAlbum)' found."
}

func djAmbiguousAlbum(album: String) -> String {
    "Multiple artists have an album called '\(DJBoxModel.clean(album))' — include the artist name."
}

let djGenreMixNeedsOpenData =
    "Genre mixes use genre tags from your local Music library (not exposed by \(companionName) yet). Switch data to MusicTUI on the Output tab."

let djAlbumMixSpanDACOnly =
    "The DJ plays \(companionName) catalogue album mixes on an iPhone or iPad \(companionName) only. Pick one on the Output tab, or switch data to MusicTUI for your local library."

func djNoEraSongs(startYear: Int, endYear: Int, genre: String?) -> String {
    "No \(djEraTitle(startYear: startYear, endYear: endYear, genre: genre)) songs found in your library."
}

func djNoMoodSongs(mood: DJMood, genre: String?) -> String {
    "No \(djMoodTitle(mood: mood, genre: genre)) songs found in your library."
}

let djEraNeedsOpenData =
    "Era mixes use year tags from your local Music library (not exposed by \(companionName) yet). Switch data to MusicTUI on the Output tab."

let djMoodNeedsOpenData =
    "Mood mixes use genres, tags, and BPM from your local Music library (not exposed by \(companionName) yet). Switch data to MusicTUI on the Output tab."

let djLibraryReadTimedOut = "MusicTUI took too long to read your library, so the DJ couldn't use it. Nothing played."
let djLibraryMisaligned = "MusicTUI's library read didn't line up, so the DJ didn't use it. Nothing played."
let djNeedsNewerSpanDAC =
    "The DJ needs a newer \(companionName) to pick genres from your \(companionName) library. Update \(companionName)."
let djSpanDACLibraryChanged = "\(companionName)'s library changed since the DJ chose these songs, so nothing played. Ask again."
let djGenreNeedsAliases =
    "Some of those songs have no identity MusicTUI can play by, so nothing played. Pick \(companionName) on the Output tab."
