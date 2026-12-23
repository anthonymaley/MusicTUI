// tools/music/Sources/TUI/SpanDACCatalogPlaylist.swift
//
// The one catalogue-playlist op MusicTUI still asks Companion on this Mac, so
// an add an earlier version never saw answered can be settled:
//
//   slice.libraryPlaylistCopies {"id":"pl.…"}  -> "copies":[{"alias":String|null}]   (READ, W3)
//
// The add beside it (`slice.libraryAddPlaylist`) is never sent any more
// (Option B, Phase 3).
import Foundation

struct SpanDACCatalogPlaylist {
    let path: String
    let transport: (String, String) throws -> String

    // MARK: W3, the read

    func copies(ofCatalogPlaylist id: String) throws -> [CatalogPlaylistCopy] {
        guard let line = Self.encode(["op": "slice.libraryPlaylistCopies", "id": id]) else {
            throw SpanDACLibraryOpError.failed("Couldn't write the request to \(companionName).")
        }
        let raw: String
        do {
            raw = try transport(path, line)
        } catch let error as SourceAppError {
            throw SpanDACLibraryOpError.failed(error.message)
        } catch {
            throw SpanDACLibraryOpError.failed(error.localizedDescription)
        }
        guard let reply = Self.decode(raw) else { throw Self.unreadable }
        if reply["ok"] as? Bool != true {
            let error = reply["error"] as? [String: Any]
            if error?["kind"] as? String == "unknown_op" { throw SpanDACLibraryOpError.notOffered }
            throw SpanDACLibraryOpError.failed(Self.detail(of: reply))
        }
        guard let copies = Self.copies(in: reply) else { throw Self.unreadable }
        return copies
    }

    // MARK: Wire

    private static let unreadableText = "\(companionName) sent an unreadable reply."
    private static let unreadable = SpanDACLibraryOpError.failed(unreadableText)

    private static func encode(_ body: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// The reply as an object with a boolean `ok`; nil for anything else.
    private static func decode(_ raw: String) -> [String: Any]? {
        guard let data = raw.data(using: .utf8),
              let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              reply["ok"] is Bool else { return nil }
        return reply
    }

    private static func detail(of reply: [String: Any]) -> String {
        let error = reply["error"] as? [String: Any]
        return error?["detail"] as? String ?? "\(companionName) refused."
    }

    /// The `copies` of an ok reply, or nil when it is missing, not an array, or
    /// holds an entry that lacks an `alias` key or whose alias is neither a
    /// string nor null.
    private static func copies(in reply: [String: Any]) -> [CatalogPlaylistCopy]? {
        guard let entries = reply["copies"] as? [[String: Any]] else { return nil }
        var copies: [CatalogPlaylistCopy] = []
        for entry in entries {
            guard let alias = entry["alias"] else { return nil }
            switch alias {
            case is NSNull: copies.append(CatalogPlaylistCopy(alias: nil))
            case let text as String: copies.append(CatalogPlaylistCopy(alias: text))
            default: return nil
            }
        }
        return copies
    }
}

extension SourceAppClient {
    /// The read over THIS client's own path and command transport.
    func catalogPlaylistCopies() -> SpanDACCatalogPlaylist {
        SpanDACCatalogPlaylist(path: path, transport: transport)
    }
}
