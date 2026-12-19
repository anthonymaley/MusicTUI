// tools/music/Sources/TUI/Shell/DJHost.swift
//
// The Apple Music DJ box's host, hosted by the Now tab (DJ Now-box score).
// `DJBoxModel` owns the text, the stages and the request ids; this class does
// the work (a model read, the lookups behind the plan, the one play) and feeds
// each answer back with the request id it was asked under. It was Discover's
// `d` box; it moved here whole so every fence moved with it.
//
// There is no card and no second Enter. A request plays the moment its answer
// arrives, so the stamp taken at Enter is the only thing standing between the
// person's intent and the sound, and it is checked again at every step.
//
// FENCES. Every request carries the box session, its request id, and the stamp
// (both routing epochs and the play serial) it was asked under. A background
// job asks `isLive` before each step and drops itself the moment any of them
// moved; `tick` applies an answer only for the current session and request and
// only while the world is still the one it was asked in. A plan plays only
// while its stamp still holds, through `routing.perform(expecting:
// expectingPlaySerial:)`, which checks both epochs and the serial again inside
// the coordinator's boundary. An edit of the text releases a request still out.
import Foundation

/// Said (box and footer) when the person left Now before a dispatched play was
/// admitted: nothing played, and nothing will for that request.
let djLeftNowLine = "You left Now while the DJ was working, so nothing played. Ask again."

/// One dispatched DJ play's liveness. The play waits on the action queue (and,
/// for a SpanDAC genre, on a library recheck) after the box says "Playing";
/// leaving Now revokes it, and the coordinator's boundary claims it just before
/// admission, under the coordinator's lock. Whichever comes first wins: a
/// revoked play never starts, a claimed one is admitted and is NOT undone by a
/// later revoke (the sound has begun; leaving Now does not stop it).
final class DJPlayToken: @unchecked Sendable {
    private enum State { case pending, claimed, revoked }
    private let lock = NSLock()
    private var state = State.pending

    /// Throws if the play was revoked. Cheap early exit before slow work.
    func check() throws {
        lock.lock(); defer { lock.unlock() }
        if state == .revoked { throw ActionError(message: djLeftNowLine) }
    }

    /// Admission: throws if revoked, otherwise the play is claimed for good.
    func claim() throws {
        lock.lock(); defer { lock.unlock() }
        if state == .revoked { throw ActionError(message: djLeftNowLine) }
        state = .claimed
    }

    /// True when this call stopped a play that had not been admitted.
    func revoke() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard state == .pending else { return false }
        state = .revoked
        return true
    }

    var isPending: Bool { lock.lock(); defer { lock.unlock() }; return state == .pending }
}

final class DJHost {

    /// What the box reads and plays through. Fail-closed defaults; the shell
    /// wires the real ones (`DJSeams.live`) and a test hands in fakes.
    var seams: DJSeams

    /// Called after each answer is written to the slot (kept, not refused),
    /// with "dj". A test's hook to know a background job is done; nil in production.
    var inboxWritten: ((String) -> Void)?
    /// Called on the background thread when a `startRequest` job exits (even when
    /// it dropped itself as stale). Test-only synchronization hook; nil in production.
    var backgroundJobFinished: (() -> Void)?

    /// The box. Readable so the scene can draw it and a test can see it.
    private(set) var model = DJBoxModel()

    static let searchLimit = 10

    private let routing: RoutingCoordinator
    private let status: StatusStore
    private let actions: ActionRunner

    /// Count of box lives, moved on whenever the box abandons what it held, so
    /// a late answer from before can never pass for a later request of the
    /// same number (handle/tick thread).
    private var session = 0

    /// The world the latest request was asked in (handle/tick thread).
    private var askedStamp: DJStamp?

    private let lock = NSLock()
    private typealias InboxEntry = (session: Int, requestID: Int, outcome: DJOutcome)
    private var inbox: InboxEntry?                          // guarded by lock
    /// The (session, request id) a background job may still deliver for; every
    /// job asks it before each read. (-1, -1) while nothing is out.
    private var live: (session: Int, requestID: Int) = (-1, -1)   // guarded by lock
    /// A play that failed after the box said "Playing", for the next tick.
    private var playFailure: (session: Int, requestID: Int, words: String)?   // guarded by lock

    init(routing: RoutingCoordinator, status: StatusStore, actions: ActionRunner, seams: DJSeams = DJSeams()) {
        self.routing = routing
        self.status = status
        self.actions = actions
        self.seams = seams
    }

    // MARK: stamp and liveness

    private func currentStamp() -> DJStamp {
        let stamp = routing.stamp
        return DJStamp(epoch: stamp.epoch, dataEpoch: stamp.dataEpoch, playSerial: routing.playSerial)
    }

    /// Whether the job for (`session`, `requestID`) may still read and deliver:
    /// that request is the box's latest, and the world is the one it began in.
    private func isLive(_ session: Int, _ requestID: Int, _ stamp: DJStamp) -> Bool {
        lock.lock()
        let isCurrent = live.session == session && live.requestID == requestID
        lock.unlock()
        return isCurrent && currentStamp() == stamp
    }

    private func clearSlot() {
        lock.lock(); inbox = nil; live = (-1, -1); lock.unlock()
    }

    /// Nothing is out for the box any more: the world it was asked in is
    /// forgotten, the slot is emptied, and a job still running finds itself not live.
    private func release() {
        askedStamp = nil
        clearSlot()
    }

    // MARK: keys

    /// A key typed into the focused box. True when the screen changed.
    func handle(_ key: KeyPress) -> Bool {
        var next = model
        let wasOut = next.isRequestOut
        let out = next.handle(key)
        model = next
        // An edit that dropped the request still out: its job is released too,
        // so it stops reading and can deliver nothing.
        if out.emission == nil, wasOut, !model.isRequestOut { release() }
        switch out.emission {
        case .ask(let prompt, let requestID)?:
            let seams = self.seams
            startRequest(requestID: requestID) { live, stamp, report in
                let reading = Self.blockingRead(seams.reader, prompt, timeout: seams.readerTimeout)
                return self.outcome(for: reading, seams: seams, stamp: stamp, report: report, live: live)
            }
            return true
        case .choose(let hit, let requestID)?:
            // The picker's world must still be the one it was read in, and the
            // original `askedStamp` is carried into the continuation job so a
            // concurrent play or output switch can never be silently adopted.
            guard let asked = askedStamp, asked == currentStamp() else {
                drop(saying: djChangedLine)
                return true
            }
            let seams = self.seams
            seams.beforePickerContinuation()
            startRequest(requestID: requestID, stamp: asked) { live, stamp, report in
                self.artistMixOutcome(name: hit.title, chosen: hit, seams: seams, stamp: stamp,
                                      report: report, live: live)
            }
            return true
        case .chooseMulti(let resolved, let remaining, let requestID)?:
            guard let asked = askedStamp, asked == currentStamp() else {
                drop(saying: djChangedLine)
                return true
            }
            let seams = self.seams
            seams.beforePickerContinuation()
            startRequest(requestID: requestID, stamp: asked) { live, stamp, report in
                self.multiArtistMixOutcome(resolved: resolved, remaining: remaining,
                                           seams: seams, stamp: stamp, report: report, live: live)
            }
            return true
        case .chooseAlbumMix(let artist, let albums, let requestID)?:
            guard let asked = askedStamp, asked == currentStamp() else {
                drop(saying: djChangedLine)
                return true
            }
            let seams = self.seams
            seams.beforePickerContinuation()
            startRequest(requestID: requestID, stamp: asked) { live, stamp, report in
                self.albumMixOutcome(artistName: artist.title, chosenArtist: artist, albums: albums,
                                     seams: seams, stamp: stamp, report: report, live: live)
            }
            return true
        case nil:
            return out.changed
        }
    }

    /// Plays handed to the action queue and not yet admitted (handle/tick thread).
    private var pendingPlays: [DJPlayToken] = []

    /// The person left Now: a play dispatched but not yet admitted is revoked, so
    /// a held action or a held recheck released later neither queues nor plays.
    /// A play already admitted is not undone. True when something was revoked.
    @discardableResult
    func revokePendingPlay() -> Bool {
        var revoked = false
        for token in pendingPlays where token.revoke() { revoked = true }
        pendingPlays.removeAll()
        guard revoked else { return false }
        // The box must not go on saying "Playing" for a play that will not start.
        // (If the person has begun typing the next request, the text stays.)
        if case .playing = model.stage { drop(saying: djLeftNowLine) }
        return true
    }

    /// The box abandons what it held and says why: used when the person left
    /// Now while a request was out, so an answer cannot play long after, unseen.
    func abandon(saying words: String) {
        session += 1
        model.drop(saying: words)
        release()
    }

    private func drop(saying words: String) {
        model.drop(saying: words)
        release()
    }

    // MARK: asking

    /// Starts one background job for a request the model just numbered, under
    /// `fixedStamp` (for picker continuations) or the stamp of now (for a fresh
    /// prompt). A nil answer is a job that found itself stale: nothing is delivered.
    private func startRequest(requestID: Int,
                              stamp fixedStamp: DJStamp? = nil,
                              _ work: @escaping (_ live: @escaping () -> Bool, _ stamp: DJStamp,
                                                 _ report: @escaping (DJOutcome) -> Void) -> DJOutcome?) {
        let session = self.session
        let stamp = fixedStamp ?? currentStamp()
        askedStamp = stamp
        lock.lock(); live = (session, requestID); inbox = nil; lock.unlock()
        let onFinished = self.backgroundJobFinished
        DispatchQueue.global().async { [weak self] in
            defer { onFinished?() }
            guard let self else { return }
            let live: () -> Bool = { self.isLive(session, requestID, stamp) }
            // Everything this job delivers, progress included, goes out under the
            // session and request it began in, never under whatever is current.
            let report: (DJOutcome) -> Void = { self.deliver(session: session, requestID: requestID, $0) }
            guard let outcome = work(live, stamp, report), live() else { return }
            report(outcome)
        }
    }

    /// One answer into the slot. Only the request the box is waiting on takes
    /// it, judged here under the lock that guards the slot: an answer from a
    /// box abandoned, a request since replaced or a job since released finds
    /// the pair no longer live and is dropped. (A request at least as new as
    /// the one already there replaces it; the older never does.)
    private func deliver(session: Int, requestID: Int, _ outcome: DJOutcome) {
        lock.lock()
        var written = false
        if live.session == session, live.requestID == requestID {
            if let held = inbox, (held.session, held.requestID) > (session, requestID) {
                // A newer request already holds the slot.
            } else {
                inbox = (session, requestID, outcome)
                written = true
            }
        }
        lock.unlock()
        if written { inboxWritten?("dj") }
    }

    /// The reader is async; the job is a plain background thread. Never on the
    /// input loop.
    private static func blockingRead(_ reader: DJReader, _ prompt: String, timeout: TimeInterval) -> DJReading {
        final class Slot: @unchecked Sendable { var value: DJReading = .failed("The DJ didn't answer.") }
        let slot = Slot()
        let done = DispatchSemaphore(value: 0)
        let task = Task.detached {
            let reading = await reader.read(prompt)
            if !Task.isCancelled { slot.value = reading }
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success else {
            // Abandoned: whatever the reader says later is written nowhere this
            // call (or any box) reads.
            task.cancel()
            return .failed(djReaderTimedOutLine)
        }
        return slot.value
    }

    // MARK: tick

    /// Apply the answer in the slot, play a plan that arrived, and drop what
    /// the world has left behind. True when the screen changed.
    func tick() -> Bool {
        lock.lock()
        let incoming = inbox
        inbox = nil
        let failure = playFailure
        playFailure = nil
        lock.unlock()

        var changed = false
        if let failure, failure.session == session,
           model.playFailed(requestID: failure.requestID, saying: failure.words) {
            changed = true
        }
        if let incoming, incoming.session == session {
            // An answer from a world that has since moved is no answer.
            if let asked = askedStamp, asked != currentStamp() {
                model.drop(saying: djChangedLine)
                askedStamp = nil
                return true
            }
            switch model.receive(incoming.outcome, requestID: incoming.requestID) {
            case .ignored:
                break
            case .changed:
                changed = true
            case .play(let plan):
                changed = true
                play(plan, requestID: incoming.requestID)
            }
        }
        // A picker or a request in flight belongs to the world it was asked in:
        // an output switch or another play drops it, and says so.
        switch model.stage {
        case .reading, .working, .pick:
            if let asked = askedStamp, asked != currentStamp() {
                model.drop(saying: djChangedLine)
                askedStamp = nil
                clearSlot()
                changed = true
            }
        case .typing, .playing, .message:
            break
        }
        return changed
    }

    // MARK: the answer to one request

    private func outcome(for reading: DJReading, seams: DJSeams, stamp: DJStamp,
                         report: @escaping (DJOutcome) -> Void, live: @escaping () -> Bool) -> DJOutcome? {
        guard live() else { return nil }
        switch reading {
        case .unavailable(let reason):
            return .message(reason.message)
        case .failed(let text):
            return .message(text == djReaderTimedOutLine ? text : djFailedLine(text))
        case .card(let card):
            switch card.kind {
            case .unsupported:
                return .message(djUnsupportedRequest)
            case .artistMix:
                guard let artist = card.artist else { return .message(djUnsupportedRequest) }
                return artistMixOutcome(name: artist, chosen: nil, seams: seams, stamp: stamp,
                                        report: report, live: live)
            case .multiArtistMix:
                guard card.artists.count >= 2 else { return .message(djUnsupportedRequest) }
                return multiArtistMixOutcome(resolved: [], remaining: card.artists,
                                             seams: seams, stamp: stamp, report: report, live: live)
            case .albumMix:
                guard !card.albums.isEmpty else { return .message(djUnsupportedRequest) }
                return albumMixOutcome(artistName: card.artist, chosenArtist: nil, albums: card.albums,
                                       seams: seams, stamp: stamp, report: report, live: live)
            case .genreMix:
                let genres = card.resolvedGenres
                guard !genres.isEmpty else { return .message(djUnsupportedRequest) }
                return plainGenreOutcome(genres: genres, seams: seams, stamp: stamp,
                                         report: report, live: live)
            case .genreUnheard:
                guard let genre = card.genre else { return .message(djUnsupportedRequest) }
                return genreOutcome(genre: genre, seams: seams, stamp: stamp, live: live)
            case .eraMix:
                guard let start = card.startYear, let end = card.endYear else { return .message(djUnsupportedRequest) }
                return eraOutcome(startYear: start, endYear: end, genre: card.genre,
                                  seams: seams, stamp: stamp, report: report, live: live)
            case .moodMix:
                guard let mood = card.mood else { return .message(djUnsupportedRequest) }
                return moodOutcome(mood: mood, genre: card.genre,
                                   seams: seams, stamp: stamp, report: report, live: live)
            }
        }
    }

    /// An artist mix: SpanDAC data on a SpanDAC output only. Every other
    /// combination is told so before anything is read (the coordinator refuses
    /// the play itself again, whatever this says).
    private func artistMixOutcome(name: String, chosen: CatalogueHit?, seams: DJSeams, stamp: DJStamp,
                                  report: @escaping (DJOutcome) -> Void, live: @escaping () -> Bool) -> DJOutcome? {
        switch routing.selection {
        case .consistent(.spandacMac, .musicApp): return .message(djArtistMixSpanDACOnly)
        case .consistent(.spandacMac, _): break
        default: return .message(djArtistMixNeedsSpanDACData)
        }
        seams.beforeProgress()
        report(.working(chosen?.title ?? name))
        do {
            let choice: ProviderChoice<DJCatalogue?> = try routing.choose(.catalogSearch,
                musicApp: { nil },
                source: { BridgeMusicProvider(control: $0.control) })
            guard live() else { return nil }
            guard choice.stamp == stamp.routing, let catalogue = choice.provider else { return .message(djChangedLine) }
            let artist: CatalogueHit
            if let chosen {
                artist = chosen
            } else {
                let results = try catalogue.browseCatalogue(term: name, limit: Self.searchLimit)
                guard live() else { return nil }
                guard results.artistsServed else {
                    return .message(results.artistsNote ?? CatalogueSearchResults.artistsNeedNewerSpanDAC)
                }
                switch djResolveArtist(named: name, in: results.artists) {
                case .none: return .message(djNoArtistFound(name))
                case .pick(let hits): return .pick(artist: name, hits: hits)
                case .chosen(let hit): artist = hit
                }
            }
            let mix = try djBuildArtistMix(artist: artist, catalogue: catalogue, shuffler: seams.shuffler,
                                           isCurrent: live)
            return .plan(DJPlan(payload: .artistMix(mix), line: mix.line, stamp: stamp))
        } catch let error as DJArtistMixError {
            return error == .cancelled ? nil : .message(error.message)
        } catch {
            return .message(djErrorText(error))
        }
    }

    /// Multi-artist mix: resolves 2–5 named artists sequentially (entering the
    /// disambiguation picker whenever any artist is ambiguous) and builds a
    /// balanced round-robin mix on a Companion output (same D3 ruling as `artistMix`).
    private func multiArtistMixOutcome(resolved: [CatalogueHit], remaining: [String],
                                       seams: DJSeams, stamp: DJStamp,
                                       report: @escaping (DJOutcome) -> Void,
                                       live: @escaping () -> Bool) -> DJOutcome? {
        switch routing.selection {
        case .consistent(.spandacMac, .musicApp): return .message(djArtistMixSpanDACOnly)
        case .consistent(.spandacMac, _): break
        default: return .message(djArtistMixNeedsSpanDACData)
        }
        seams.beforeProgress()
        report(.working(remaining.first ?? djJoinArtistNames(resolved.map(\.title))))
        do {
            let choice: ProviderChoice<DJCatalogue?> = try routing.choose(.catalogSearch,
                musicApp: { nil },
                source: { BridgeMusicProvider(control: $0.control) })
            guard live() else { return nil }
            guard choice.stamp == stamp.routing, let catalogue = choice.provider else { return .message(djChangedLine) }

            var currentResolved = resolved
            for (idx, name) in remaining.enumerated() {
                guard live() else { return nil }
                if idx > 0 { report(.working(name)) }
                let results = try catalogue.browseCatalogue(term: name, limit: Self.searchLimit)
                guard live() else { return nil }
                guard results.artistsServed else {
                    return .message(results.artistsNote ?? CatalogueSearchResults.artistsNeedNewerSpanDAC)
                }
                switch djResolveArtist(named: name, in: results.artists) {
                case .none:
                    return .message(djNoArtistFound(name))
                case .pick(let hits):
                    let rest = Array(remaining.dropFirst(idx + 1))
                    return .pick(artist: name, hits: hits,
                                 resolvedArtists: currentResolved, remainingArtists: rest)
                case .chosen(let hit):
                    currentResolved.append(hit)
                }
            }
            guard live() else { return nil }
            report(.working(djJoinArtistNames(currentResolved.map(\.title))))
            let mix = try djBuildMultiArtistMix(artists: currentResolved, catalogue: catalogue,
                                                shuffler: seams.shuffler, isCurrent: live)
            return .plan(DJPlan(payload: .artistMix(mix), line: mix.line, stamp: stamp))
        } catch let error as DJArtistMixError {
            return error == .cancelled ? nil : .message(error.message)
        } catch {
            return .message(djErrorText(error))
        }
    }

    /// Plain genre mix (1 to 5 genres) over MusicTUI's local Music.app library (without an unheard-days window).
    private func plainGenreOutcome(genres: [String], seams: DJSeams, stamp: DJStamp,
                                   report: @escaping (DJOutcome) -> Void,
                                   live: @escaping () -> Bool) -> DJOutcome? {
        guard live() else { return nil }
        let title = djGenreMixTitle(genres: genres)
        do {
            switch routing.selection {
            case .consistent(.open, .musicApp):
                try refuseOpenDataPlayBeforeReading(.libraryPlay, routing: routing, spanDACData: false)
                guard live() else { return nil }
                report(.working(title))
                let read = try djReadLibraryForCatalog(run: seams.runScript)
                guard live() else { return nil }
                switch djPickMultiGenre(read.songs, genres: genres,
                                        limit: djGenreSongLimit, shuffler: seams.shuffler) {
                case .missingGenre(let missing):
                    if read.songs.isEmpty, read.skippedBadIDs > 0 {
                        return .message(djLibraryMisaligned)
                    }
                    return .message(djNoPlainGenreSongs(genre: missing))
                case .picked(let songs):
                    guard !songs.isEmpty else {
                        return .message(djNoPlainGenreSongs(genre: title))
                    }
                    guard let queue = djOpenCatalogQueue(songs, title: title) else {
                        return .message("Some of those songs have no identity MusicTUI can play by, so nothing played.")
                    }
                    return .plan(DJPlan(payload: .genreOpen(queue),
                                        line: djGenreMixLine(genres: genres, songs: songs.count),
                                        stamp: stamp))
                }
            case .consistent(.spandacMac, _):
                return .message(djGenreMixNeedsOpenData)
            default:
                try refuseOpenDataPlayBeforeReading(.libraryPlay, routing: routing, spanDACData: false)
                return .message(djChangedLine)
            }
        } catch let error as DJLibraryReadError {
            return .message(error.message)
        } catch {
            return .message(djErrorText(error))
        }
    }

    /// Specific album mix ("mix radiohead in rainbows and king of limbs and play"):
    /// runs over the local Music.app library in MusicTUI mode, or over Apple's
    /// catalogue on an iPhone/iPad Companion output.
    private func albumMixOutcome(artistName: String?, chosenArtist: CatalogueHit?, albums: [String],
                                 seams: DJSeams, stamp: DJStamp,
                                 report: @escaping (DJOutcome) -> Void,
                                 live: @escaping () -> Bool) -> DJOutcome? {
        guard live() else { return nil }
        let initialTitle = djAlbumMixTitle(artist: chosenArtist?.title ?? artistName, albums: albums)
        do {
            // A Companion artist-picker continuation (`chosenArtist != nil`) must
            // NEVER fall back into a local Music.app AppleScript read if data
            // switched away from Companion while the continuation was starting.
            if chosenArtist != nil {
                switch routing.selection {
                case .consistent(.spandacMac, .musicApp):
                    return .message(djAlbumMixSpanDACOnly)
                case .consistent(.spandacMac, _):
                    break
                default:
                    return live() ? .message(djChangedLine) : nil
                }
            }
            switch routing.selection {
            case .consistent(.open, .musicApp):
                try refuseOpenDataPlayBeforeReading(.libraryPlay, routing: routing, spanDACData: false)
                guard live() else { return nil }
                report(.working(initialTitle))
                let read = try djReadLibraryForCatalog(run: seams.runScript)
                guard live() else { return nil }
                switch djPickAlbumMix(read.songs, artist: artistName, albums: albums,
                                      limit: djGenreSongLimit, shuffler: seams.shuffler) {
                case .missingAlbum(let missing, let artist):
                    if read.songs.isEmpty, read.skippedBadIDs > 0 {
                        return .message(djLibraryMisaligned)
                    }
                    return .message(djNoAlbumFound(album: missing, artist: artist))
                case .ambiguousAlbum(let album):
                    return .message(djAmbiguousAlbum(album: album))
                case .picked(let songs, let matchedAlbums):
                    guard !songs.isEmpty else {
                        return .message(djNoAlbumFound(album: albums.first ?? "", artist: artistName))
                    }
                    let title = djAlbumMixTitle(artist: artistName, albums: matchedAlbums)
                    guard let queue = djOpenCatalogQueue(songs, title: title) else {
                        return .message("Some of those songs have no identity MusicTUI can play by, so nothing played.")
                    }
                    return .plan(DJPlan(payload: .genreOpen(queue),
                                        line: djAlbumMixLine(artist: artistName, albums: matchedAlbums,
                                                             songs: songs.count),
                                        stamp: stamp))
                }

            case .consistent(.spandacMac, .musicApp):
                return .message(djAlbumMixSpanDACOnly)

            case .consistent(.spandacMac, _):
                guard live() else { return nil }
                seams.beforeProgress()
                guard live() else { return nil }
                report(.working(initialTitle))
                let choice: ProviderChoice<DJCatalogue?> = try routing.choose(.catalogSearch,
                    musicApp: { nil },
                    source: { BridgeMusicProvider(control: $0.control) })
                guard live() else { return nil }
                guard choice.stamp == stamp.routing, let catalogue = choice.provider else {
                    return .message(djChangedLine)
                }
                let resolvedArtist: CatalogueHit?
                if let chosenArtist {
                    resolvedArtist = chosenArtist
                } else if let artistName {
                    let results = try catalogue.browseCatalogue(term: artistName, limit: Self.searchLimit)
                    guard live() else { return nil }
                    guard results.artistsServed else {
                        return .message(results.artistsNote ?? CatalogueSearchResults.artistsNeedNewerSpanDAC)
                    }
                    switch djResolveArtist(named: artistName, in: results.artists) {
                    case .none:
                        return .message(djNoArtistFound(artistName))
                    case .pick(let hits):
                        return .pick(artist: artistName, hits: hits, pendingAlbums: albums)
                    case .chosen(let hit):
                        resolvedArtist = hit
                    }
                } else {
                    resolvedArtist = nil
                }
                let mix = try djBuildCatalogueAlbumMix(artist: resolvedArtist, albums: albums,
                                                       catalogue: catalogue, shuffler: seams.shuffler,
                                                       isCurrent: live)
                return .plan(DJPlan(payload: .artistMix(mix), line: mix.line, stamp: stamp))

            default:
                try refuseOpenDataPlayBeforeReading(.libraryPlay, routing: routing, spanDACData: false)
                return .message(djChangedLine)
            }
        } catch let error as DJLibraryReadError {
            return .message(error.message)
        } catch let error as DJAlbumMixError {
            return error == .cancelled ? nil : .message(error.message)
        } catch {
            return .message(djErrorText(error))
        }
    }

    /// Era / decade mix over MusicTUI's local library year (+ optional genre) tags.
    private func eraOutcome(startYear: Int, endYear: Int, genre: String?,
                            seams: DJSeams, stamp: DJStamp,
                            report: @escaping (DJOutcome) -> Void,
                            live: @escaping () -> Bool) -> DJOutcome? {
        let title = djEraTitle(startYear: startYear, endYear: endYear, genre: genre)
        do {
            switch routing.selection {
            case .consistent(.open, .musicApp):
                try refuseOpenDataPlayBeforeReading(.libraryPlay, routing: routing, spanDACData: false)
                report(.working(title))
                let read = try djReadLibraryForEra(run: seams.runScript)
                guard live() else { return nil }
                let pick = djPickEra(read.songs, startYear: startYear, endYear: endYear, genre: genre,
                                     limit: djGenreSongLimit, shuffler: seams.shuffler)
                guard !pick.picked.isEmpty else {
                    if read.songs.isEmpty, read.skippedBadIDs > 0 {
                        return .message(djLibraryMisaligned)
                    }
                    var notes: [String] = []
                    if pick.missingYear > 0 { notes.append("\(pick.missingYear) without a year tag skipped") }
                    if pick.unreadableYear > 0 { notes.append("\(pick.unreadableYear) with an unreadable year skipped") }
                    let tail = notes.isEmpty ? "" : " (\(notes.joined(separator: "; ")).)"
                    return .message(djNoEraSongs(startYear: startYear, endYear: endYear, genre: genre) + tail)
                }
                guard let queue = djOpenEraQueue(pick.picked, title: title) else {
                    return .message("Some of those songs have no identity MusicTUI can play by, so nothing played.")
                }
                return .plan(DJPlan(payload: .genreOpen(queue),
                                    line: pick.line(startYear: startYear, endYear: endYear, genre: genre),
                                    stamp: stamp))
            case .consistent(.spandacMac, _):
                return .message(djEraNeedsOpenData)
            default:
                try refuseOpenDataPlayBeforeReading(.libraryPlay, routing: routing, spanDACData: false)
                return .message(djChangedLine)
            }
        } catch let error as DJLibraryReadError {
            return .message(error.message)
        } catch {
            return .message(djErrorText(error))
        }
    }

    /// Mood / energy mix over MusicTUI's local library genres, grouping/comment tags, and BPM.
    private func moodOutcome(mood: DJMood, genre: String?,
                             seams: DJSeams, stamp: DJStamp,
                             report: @escaping (DJOutcome) -> Void,
                             live: @escaping () -> Bool) -> DJOutcome? {
        let title = djMoodTitle(mood: mood, genre: genre)
        do {
            switch routing.selection {
            case .consistent(.open, .musicApp):
                try refuseOpenDataPlayBeforeReading(.libraryPlay, routing: routing, spanDACData: false)
                report(.working(title))
                let read = try djReadLibraryForMood(run: seams.runScript)
                guard live() else { return nil }
                let pick = djPickMood(read.songs, mood: mood, genre: genre,
                                      limit: djGenreSongLimit, shuffler: seams.shuffler)
                guard !pick.picked.isEmpty else {
                    if read.songs.isEmpty, read.skippedBadIDs > 0 {
                        return .message(djLibraryMisaligned)
                    }
                    return .message(djNoMoodSongs(mood: mood, genre: genre))
                }
                guard let queue = djOpenMoodQueue(pick.picked, title: title) else {
                    return .message("Some of those songs have no identity MusicTUI can play by, so nothing played.")
                }
                return .plan(DJPlan(payload: .genreOpen(queue),
                                    line: pick.line(mood: mood, genre: genre),
                                    stamp: stamp))
            case .consistent(.spandacMac, _):
                return .message(djMoodNeedsOpenData)
            default:
                try refuseOpenDataPlayBeforeReading(.libraryPlay, routing: routing, spanDACData: false)
                return .message(djChangedLine)
            }
        } catch let error as DJLibraryReadError {
            return .message(error.message)
        } catch {
            return .message(djErrorText(error))
        }
    }

    /// "A genre I haven't heard lately", from the data source now selected.
    private func genreOutcome(genre: String, seams: DJSeams, stamp: DJStamp,
                              live: @escaping () -> Bool) -> DJOutcome? {
        let days = djUnheardDays
        let title = "\(genre) you haven't played"
        do {
            switch routing.selection {
            case .consistent(.open, .musicApp):
                // MusicTUI's own data on the MusicTUI output: a separate timed
                // read of Music's library, in the bulk-column shape.
                try refuseOpenDataPlayBeforeReading(.libraryPlay, routing: routing, spanDACData: false)
                let read = try djReadLibraryForGenre(run: seams.runScript)
                guard live() else { return nil }
                let pick = djPickUnheard(read.songs, genre: genre, now: seams.now(), days: days,
                                         limit: djGenreSongLimit, shuffler: seams.shuffler)
                guard !pick.picked.isEmpty else {
                    let skipped = pick.unreadable > 0
                        ? " (\(pick.unreadable) with an unreadable date skipped.)" : ""
                    return .message(djNoGenreSongs(genre: genre, days: days) + skipped)
                }
                guard let queue = djOpenQueue(pick.picked, title: title) else {
                    return .message("Some of those songs have no identity MusicTUI can play by, so nothing played.")
                }
                return .plan(DJPlan(payload: .genreOpen(queue), line: pick.line(genre: genre, days: days),
                                    stamp: stamp))

            case .consistent(.spandacMac, let output):
                let choice: ProviderChoice<DJSpanDACGenreSource> = try routing.choose(.searchLibrary,
                    musicApp: { throw ActionError(message: djChangedLine) },
                    source: { seams.spandacGenre($0) })
                guard live() else { return nil }
                guard choice.stamp == stamp.routing else { return .message(djChangedLine) }
                let result = try choice.provider.genreUnheard(genre: genre, days: days)
                guard live() else { return nil }
                // SpanDAC's own queue refuses two songs of one exact title, so on a
                // SpanDAC output keep the first (oldest) of each before the plan is
                // frozen. The MusicTUI output is a hand-off with no such refusal.
                var offered = Array(result.rows.prefix(djGenreSongLimit))
                var repeated = 0
                if output != .musicApp {
                    (offered, repeated) = djFirstPerTitle(offered, title: \.title)
                }
                let rows = seams.shuffler.shuffled(offered)
                guard !rows.isEmpty else { return .message(djNoGenreSongs(genre: genre, days: days)) }
                // The MusicTUI output plays only songs with a verified alias; one
                // without fails the whole pick, nothing substituted.
                if output == .musicApp, rows.contains(where: { $0.alias == nil }) {
                    return .message(djGenreNeedsAliases)
                }
                return .plan(DJPlan(payload: .genreSpanDAC(rows: rows, pick: result, title: title),
                                    line: djGenreLine(genre: genre, days: days, songs: rows.count,
                                                    repeatedTitles: repeated), stamp: stamp))

            default:
                // MusicTUI's own data with a SpanDAC output stored: refuses as
                // a marked play does, before any read.
                try refuseOpenDataPlayBeforeReading(.libraryPlay, routing: routing, spanDACData: false)
                return .message(djChangedLine)
            }
        } catch let error as DJLibraryReadError {
            return .message(error.message)
        } catch let error as DJGenreSourceError {
            return .message(error.message)
        } catch {
            return .message(djErrorText(error))
        }
    }

    // MARK: playing the plan

    /// Plays exactly the frozen plan, once, on the action queue. The stamp of
    /// the Enter that asked for it must still hold now (and is checked again
    /// inside the coordinator, with the play serial, when the action runs).
    private func play(_ plan: DJPlan, requestID: Int) {
        guard plan.stamp == currentStamp() else {
            drop(saying: djChangedLine)
            return
        }
        askedStamp = nil
        clearSlot()
        let routing = self.routing
        let status = self.status
        let seams = self.seams
        let stamp = plan.stamp.routing
        let serial = plan.stamp.playSerial
        let session = self.session
        let token = DJPlayToken()
        pendingPlays.removeAll { !$0.isPending }
        pendingPlays.append(token)
        actions.run("Play") { [weak self] in
            do {
                // Left Now since it was dispatched: nothing starts, nothing is read.
                try token.check()
                switch plan.payload {
                case .artistMix(let mix):
                    try Self.playArtistMix(mix, stamp: stamp, serial: serial, token: token, routing: routing,
                                           status: status)
                case .genreOpen(let queue):
                    try Self.playGenreOpen(queue, stamp: stamp, serial: serial, token: token, routing: routing,
                                           status: status, seams: seams)
                case .genreSpanDAC(let rows, let pick, let title):
                    try Self.playGenreSpanDAC(rows: rows, pick: pick, title: title, stamp: stamp, serial: serial,
                                              token: token, routing: routing, status: status, seams: seams)
                }
            } catch let error as ActionError {
                self?.noteFailure(session: session, requestID: requestID, error.message)
                throw error
            } catch {
                // ActionRunner reduces anything but an ActionError to "Play failed."
                let words = djErrorText(error)
                self?.noteFailure(session: session, requestID: requestID, words)
                throw ActionError(message: words)
            }
        }
    }

    /// A play that did not start: the box stops saying "Playing" at the next tick.
    private func noteFailure(session: Int, requestID: Int, _ words: String) {
        lock.lock(); playFailure = (session, requestID, words); lock.unlock()
        inboxWritten?("dj")
    }

    /// One `slice.queue` of the frozen catalogue ids on a SpanDAC output. The
    /// coordinator refuses the artist-mix origin on the MusicTUI output before
    /// any body runs.
    private static func playArtistMix(_ mix: DJArtistMix, stamp: (epoch: Int, dataEpoch: Int), serial: Int,
                                      token: DJPlayToken, routing: RoutingCoordinator,
                                      status: StatusStore) throws {
        try routing.perform(.discoverTrackPlay, expecting: stamp, expectingPlaySerial: serial, origin: .djArtistMix,
            claim: { try token.claim() },
            musicApp: { _ in throw ActionError(message: djArtistMixSpanDACOnly) },
            source: { client in
                let played = try BridgeMusicProvider(control: client.control).playCatalogueRetainingToken(ids: mix.ids)
                let skipped = played.skippedUnavailable
                // The rows behind the ids, with the reply's token: Up Next and the
                // album line on Now are drawn from them. SpanDAC drops songs it
                // cannot queue without saying which, so a play that lost any keeps
                // them unordered (no Up Next after the playing song).
                routing.recordSpanDACPlay(mix.rows, token: played.queueToken, sentOrderUnreliable: skipped > 0, catalogue: true)
                let cleanName = DJBoxModel.clean(mix.artistName)
                let base = "Playing \(cleanName) mix on \(companionShortName) \u{2014} \(djCount(mix.ids.count, "song"))."
                status.post(skipped > 0 ? base + " " + bridgeUnavailableSongsNotice(skipped) : base,
                            untilStateChange: skipped > 0)
            },
            unaffected: {})
    }

    /// MusicTUI's own data: the app-owned queue, addressed by persistent ID,
    /// set and started exactly as a marked play does.
    private static func playGenreOpen(_ queue: AppQueue, stamp: (epoch: Int, dataEpoch: Int), serial: Int,
                                      token: DJPlayToken, routing: RoutingCoordinator, status: StatusStore,
                                      seams: DJSeams) throws {
        let store = seams.appQueue
        try routing.perform(.libraryPlay, expecting: stamp, expectingPlaySerial: serial,
                            origin: .openData(resultNumber: nil), claim: { try token.claim() },
            musicApp: { path in
                guard path == .shipped else { throw ActionError(message: pickASpanDACOutput) }
                store.set(queue)
                guard seams.playFirst(queue) else {
                    store.clear()
                    throw ActionError(message: "Couldn't play '\(queue.contextLabel)'.")
                }
                status.post(LibraryProvenance.playingOnMusicTUI(queue.contextLabel))
            },
            source: { _ in throw ActionError(message: LibraryProvenance.bridgeSelectedMusicAppList) },
            unaffected: {})
    }

    /// SpanDAC's data: the library rows, queued by library id on a SpanDAC
    /// output (as a combined play), or handed to the MusicTUI output by
    /// verified alias. The library is re-checked first; a changed one plays nothing.
    private static func playGenreSpanDAC(rows: [MusicRow], pick: DJSpanDACGenrePick, title: String,
                                         stamp: (epoch: Int, dataEpoch: Int), serial: Int, token: DJPlayToken,
                                         routing: RoutingCoordinator, status: StatusStore, seams: DJSeams) throws {
        do {
            // The check is of the very rows about to be queued or handed off.
            let chosen = DJSpanDACGenrePick(rows: rows, total: pick.total, instance: pick.instance,
                                            generation: pick.generation, genre: pick.genre, days: pick.days)
            try seams.spandacGenre(routing.dataClient()).recheck(chosen)
        } catch let error as DJGenreSourceError {
            throw ActionError(message: error.message)
        } catch {
            throw ActionError(message: DJGenreSourceError.failed(djErrorText(error)).message)
        }
        // The recheck can be slow, and the person may have left Now meanwhile: the
        // claim inside the boundary below is the final word, this is just the early exit.
        try token.check()
        try routing.perform(.libraryPlay, expecting: stamp, expectingPlaySerial: serial, origin: .spandacLibrary,
            claim: { try token.claim() },
            musicApp: { path in
                guard path == .handoff else { throw ActionError(message: pickASpanDACOutput) }
                guard rows.allSatisfy({ $0.alias != nil }) else { throw ActionError(message: djGenreNeedsAliases) }
                let report = try playThroughHandoff(seams.handoff, rows: rows, startAt: 1, startRequired: false,
                                                    shuffle: false, title: title)
                status.post(LibraryProvenance.playingOnMusicTUI(title, report: report),
                            untilStateChange: report.notice != nil)
            },
            source: { client in
                let played = try spanDACOutputPlayer(client).playReportingUnconfirmedStatus(
                    ids: rows.map(\.id), startRequired: false)
                routing.recordSpanDACPlay(rows, token: played.queueToken, sentOrderUnreliable: played.skippedUnavailable > 0)
                // The queue was accepted and the status read after it failed: the play
                // started, unconfirmed, and the queue's count is kept (never an error).
                if played.statusUnconfirmed != nil {
                    status.post(bridgePlaylistPlayUnconfirmedMessage(
                                    name: title, skippedVideos: 0, skippedUnavailable: played.skippedUnavailable,
                                    skippedNotInLibrary: 0, skippedRepeated: 0),
                                untilStateChange: true)
                    return
                }
                let base = "Playing \(title) on \(companionShortName) \u{2014} \(djCount(rows.count, "song"))."
                status.post(played.skippedUnavailable > 0
                                ? base + " " + bridgeUnavailableSongsNotice(played.skippedUnavailable) : base,
                            untilStateChange: played.skippedUnavailable > 0)
            },
            unaffected: {})
    }
}
