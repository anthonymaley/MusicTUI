// tools/music/Tests/MusicTests/SpanDACCatalogPlaylistTests.swift
//
// Score step C1: the wire client for Discover play-from-here. Decoding
// `duration_ms`, and the read of his library's copies of a catalogue playlist.
//
// Nothing here opens a socket or reaches a real SpanDAC: every transport is a
// recording closure.
import XCTest
@testable import music

/// A transport that records every request line and answers from a script.
private final class RecordingTransport {
    private let lock = NSLock()
    private var lines: [String] = []
    private let answer: (String) throws -> String

    init(_ answer: @escaping (String) throws -> String) { self.answer = answer }

    static func replying(_ reply: String) -> RecordingTransport { RecordingTransport { _ in reply } }
    static func throwing(_ error: Error) -> RecordingTransport { RecordingTransport { _ in throw error } }

    var sent: [String] { lock.lock(); defer { lock.unlock() }; return lines }

    func send(_ path: String, _ line: String) throws -> String {
        lock.lock(); lines.append(line); lock.unlock()
        return try answer(line)
    }

    var transport: (String, String) throws -> String { { [self] in try send($0, $1) } }
}

final class SpanDACCatalogPlaylistTests: XCTestCase {
    private let playlist = "pl.136cbfb46d9b498498b124e8bb816b54"

    // MARK: duration_ms decoding (K1 through the feed)

    private func reply(_ rows: [String]) -> [String: Any] {
        let text = #"{"ok":true,"op":"slice.containerTracks","items":[\#(rows.joined(separator: ","))]}"#
        return try! JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
    }

    private func lengths(_ rows: [String]) throws -> [RowLength] {
        try BridgeDiscoverFeed.tracks(fromReply: reply(rows)).map(\.length)
    }

    private func song(_ n: Int, _ tail: String) -> String {
        #"{"id":"\#(n)","kind":"song","name":"S\#(n)","subtitle":"A"\#(tail)}"#
    }

    func testRowLengthCasesThroughTheFeed() throws {
        XCTAssertEqual(try lengths([song(1, "")]), [.absent])
        XCTAssertEqual(try lengths([song(1, #","duration_ms":null"#)]), [.null])
        XCTAssertEqual(try lengths([song(1, #","duration_ms":291840"#)]), [.milliseconds(291840)])
        for bad in ["true", "false", #""291840""#, "291840.5", "0", "-5", "[]", "{}"] {
            XCTAssertEqual(try lengths([song(1, #","duration_ms":\#(bad)"#)]), [.malformed], bad)
        }
    }

    func testAMixedReplyKeepsEachRowsOwnCase() throws {
        let got = try lengths([
            song(1, #","duration_ms":1000"#),
            song(2, #","duration_ms":null"#),
            song(3, ""),
            song(4, #","duration_ms":"x""#),
        ])
        XCTAssertEqual(got, [.milliseconds(1000), .null, .absent, .malformed])
    }

    func testRowsThatAreNotSongsStayAbsentEvenWithTheKey() throws {
        let rows = [
            #"{"id":"1","kind":"album","name":"A","duration_ms":5000}"#,
            #"{"id":"2","kind":"playlist","name":"P","duration_ms":5000}"#,
            #"{"id":"3","kind":"station","name":"R","duration_ms":5000}"#,
            song(4, #","duration_ms":5000"#),
        ]
        XCTAssertEqual(try lengths(rows), [.absent, .absent, .absent, .milliseconds(5000)])
    }

    private func ops(_ transport: RecordingTransport) -> SpanDACCatalogPlaylist {
        SpanDACCatalogPlaylist(path: "p", transport: transport.transport)
    }

    // MARK: Copies (W3)

    private func parse(_ line: String) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
    }

    func testCopiesReadsEachW3Shape() throws {
        let one = RecordingTransport.replying(
            #"{"ok":true,"op":"slice.libraryPlaylistCopies","copies":[{"alias":"7879824511367631203"}]}"#)
        XCTAssertEqual(try ops(one).copies(ofCatalogPlaylist: playlist),
                       [CatalogPlaylistCopy(alias: "7879824511367631203")])
        XCTAssertEqual(one.sent.count, 1)
        let request = try parse(one.sent[0])
        XCTAssertEqual(request["op"] as? String, "slice.libraryPlaylistCopies")
        XCTAssertEqual(request["id"] as? String, playlist)
        XCTAssertEqual(request.count, 2)

        let none = RecordingTransport.replying(#"{"ok":true,"op":"slice.libraryPlaylistCopies","copies":[]}"#)
        XCTAssertEqual(try ops(none).copies(ofCatalogPlaylist: playlist), [])

        let two = RecordingTransport.replying(
            #"{"ok":true,"copies":[{"alias":"7879824511367631203"},{"alias":null}]}"#)
        let got = try ops(two).copies(ofCatalogPlaylist: playlist)
        XCTAssertEqual(got.count, 2)
        XCTAssertNil(got[1].alias)
    }

    func testANullAliasHasNoHexAndTheProbeAliasGivesItsHex() throws {
        XCTAssertNil(CatalogPlaylistCopy(alias: nil).hex)
        XCTAssertNil(CatalogPlaylistCopy(alias: "not a number").hex)
        XCTAssertEqual(CatalogPlaylistCopy(alias: "7879824511367631203").hex, "6D5AC2A4DC7BD163")
    }

    func testCopiesFailuresAreFailedOrNotOffered() {
        func failure(_ transport: RecordingTransport) -> SpanDACLibraryOpError? {
            do { _ = try ops(transport).copies(ofCatalogPlaylist: playlist); return nil }
            catch { return error as? SpanDACLibraryOpError }
        }
        XCTAssertEqual(failure(.replying(
            #"{"ok":false,"op":"slice.libraryPlaylistCopies","error":{"kind":"upstream","detail":"Could not check."}}"#)),
                       .failed("Could not check."))
        XCTAssertEqual(failure(.replying(
            #"{"ok":false,"error":{"kind":"bad_request","detail":"Not a playlist id."}}"#)),
                       .failed("Not a playlist id."))
        XCTAssertEqual(failure(.replying(#"{"ok":false,"error":{"kind":"unknown_op","detail":"no"}}"#)), .notOffered)
        XCTAssertEqual(failure(.replying(#"{"ok":false,"error":{"kind":"unauthorized","detail":"no"}}"#)), .failed("no"))
        for unreadable in ["", "nope", #"{"ok":true}"#, #"{"ok":true,"copies":"x"}"#, #"{"ok":true,"copies":[{}]}"#,
                           #"{"ok":true,"copies":[{"alias":5}]}"#, #"{"ok":true,"copies":[3]}"#] {
            guard case .failed? = failure(.replying(unreadable)) else {
                return XCTFail("\(unreadable) must be a failure, never an empty list")
            }
        }
        // A thrown error is a failure of a read; never outcome-unknown.
        for error in [SourceAppError.timedOut, .notRunning] {
            guard case .failed? = failure(.throwing(error)) else { return XCTFail("\(error)") }
        }
    }

    /// The client's read goes over its own command transport, once, never the library one.
    func testTheClientReadsOverItsCommandTransport() throws {
        let command = RecordingTransport.replying(#"{"ok":true,"copies":[]}"#)
        let library = RecordingTransport.replying("")
        let client = SourceAppClient(path: "p", transport: command.transport, libraryTransport: library.transport)
        XCTAssertEqual(try client.catalogPlaylistCopies().copies(ofCatalogPlaylist: playlist), [])
        XCTAssertEqual(command.sent.count, 1)
        XCTAssertTrue(library.sent.isEmpty)
    }
}
