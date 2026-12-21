// tools/music/Sources/Listen/ListenSessionRecord.swift
//
// The listening session's record (Option B plan §2.2): `listen-session.json`
// beside `mode.json`. It is the one shared answer, across the TUI and every
// CLI command, to "is MusicTUI Companion listening on this Mac for us, and
// where does the sound go back to afterwards".
//
// - **Written only under `output.lock`**, by `ListenSessionController`, and
//   every write carries the rate fence the transition took (`fence`), so a
//   reader that saw fence N knows whether anything has happened since.
// - **Durable.** Written by `DurableFile.replace` (temporary file, full
//   fsync, rename, directory sync), so a crash leaves the old record or the
//   new one, never a mixture.
// - **The stored output preference is never rewritten.** `mode.json` and
//   `mac-route.json` are read at Start into `savedRoute` and never written by
//   a session; Return restores the sound to what the record saved.
// - Read without the lock by the poller, the rate executor and the routing
//   coordinator's gate: a whole-file read of a file that is only ever
//   replaced by rename.
import Foundation

/// Where a listening session is (§2.2).
enum ListenPhase: String, Codable, Equatable, CaseIterable {
    case inactive, starting, active, paused, stopping, recovering

    /// Every phase but `inactive` holds MusicTUI's own player: Music.app
    /// transport and rate writes are refused or redirected.
    var holdsMusicTUI: Bool { self != .inactive }
}

/// What the sound went back to before the session, saved at Start.
struct ListenSavedRoute: Codable, Equatable {
    /// `mode.json`'s value at Start (`PlaybackMode.storedValue`).
    var outputMode: String
    /// Whether the Mac DAC route (`mac-route.json`) was chosen.
    var macDACRoute: Bool
    /// The AirPlay devices Music had selected, by name, in Music's order. Nil:
    /// the selection could not be read at Start (never confused with an empty
    /// one), so Return cannot restore or verify it by name.
    var airPlayNames: [String]?
    /// The DAC's identity on the route. Companion's status names the DAC but
    /// carries no UID today, so this is nil until it does.
    var dacUID: String?
    /// The DAC's name on the route, as Companion's status named it.
    var dacName: String?
    /// The routing generation (`RoutingCoordinator.epoch`) of the process that
    /// started the session. In-process only; recorded for the record.
    var routingEpoch: Int
    /// What a person reads: "Kitchen + Office", "SSL 2+", "MusicTUI".
    var displayName: String
}

struct ListenSessionRecord: Codable, Equatable {
    static let currentVersion = 1

    var version: Int = ListenSessionRecord.currentVersion
    /// The rate fence (`rate.fence`) this transition took under the lock. It
    /// only ever grows.
    var fence: Int
    var phase: ListenPhase
    var sessionID: String
    /// Companion's process identity, once it has confirmed a play. Nil while
    /// starting.
    var instanceID: String?
    var queueToken: String
    var savedRoute: ListenSavedRoute
    /// What is playing, for the line ("Kid A").
    var title: String
    var ids: [String]
    /// While `recovering`: the phase to return to once Companion answers for
    /// this session.
    var resumePhase: ListenPhase?
    /// A queue replacement on its way (B2): sent with `expect` naming
    /// `queueToken`, and kept until Companion says which of the two is
    /// current. Both identities are ours until then.
    var pending: ListenPendingQueue? = nil
    /// Which process wrote it last ("tui 1234", "cli 5678").
    var writer: String
    var updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case version, fence, phase
        case sessionID = "session_id"
        case instanceID = "instance_id"
        case queueToken = "queue_token"
        case savedRoute = "saved_route"
        case title, ids
        case resumePhase = "resume_phase"
        case pending
        case writer
        case updatedAt = "updated_at"
    }
}

/// A replacement queue not yet confirmed current.
struct ListenPendingQueue: Codable, Equatable {
    var queueToken: String
    var title: String
    var ids: [String]

    enum CodingKeys: String, CodingKey {
        case queueToken = "queue_token"
        case title, ids
    }
}

/// What the record file says.
enum ListenSessionRead: Equatable {
    /// No session: no file, or a record whose phase is `inactive`. `fence` is
    /// the last fence written, 0 with no file.
    case none(fence: Int)
    case held(ListenSessionRecord)
    /// A file that is there and cannot be read or decoded. Held (fail closed):
    /// Music.app transport is refused until Return resets it.
    case unreadable(String)

    /// The durable session fence: the last fence written, held or not. Nil
    /// for an unreadable record. A reservation or a prompt choice made under
    /// one fence is stale once it moved (B6).
    var fence: Int? {
        switch self {
        case .none(let fence): return fence
        case .held(let record): return record.fence
        case .unreadable: return nil
        }
    }

    var heldRecord: ListenSessionRecord? {
        if case .held(let r) = self { return r }
        return nil
    }

    /// Whether MusicTUI's own player is held.
    var holds: Bool {
        switch self {
        case .none: return false
        case .held, .unreadable: return true
        }
    }
}

final class ListenSessionStore {
    static let fileName = "listen-session.json"

    let path: String

    init(path: String) { self.path = path }

    /// Beside `mode.json`, so a test's temp mode store gets a temp record.
    convenience init(beside modes: PlaybackModeStore) {
        let dir = (modes.lockPath as NSString).deletingLastPathComponent
        self.init(path: (dir as NSString).appendingPathComponent(Self.fileName))
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    func read() -> ListenSessionRead {
        switch DurableFile.read(URL(fileURLWithPath: path)) {
        case .missing:
            return .none(fence: 0)
        case .failed(let code):
            return .unreadable("Couldn't read \(path) (\(String(cString: strerror(code)))).")
        case .contents(let data):
            guard let record = try? Self.decoder.decode(ListenSessionRecord.self, from: data) else {
                return .unreadable("Couldn't read the listening record at \(path).")
            }
            guard record.version == ListenSessionRecord.currentVersion else {
                return .unreadable("The listening record at \(path) is from another version of MusicTUI.")
            }
            return record.phase == .inactive ? .none(fence: record.fence) : .held(record)
        }
    }

    /// Writes `record` durably. The caller holds `output.lock`.
    func write(_ record: ListenSessionRecord) throws {
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let data = try Self.encoder.encode(record)
        do {
            try DurableFile.replace(URL(fileURLWithPath: path), with: data)
        } catch let error as DurableFileError {
            throw ActionError(message: "Couldn't save the listening record at \(path) "
                              + "(\(error.step): \(String(cString: strerror(error.code)))).")
        }
    }
}
