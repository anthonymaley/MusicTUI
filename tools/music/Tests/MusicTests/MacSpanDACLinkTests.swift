// tools/music/Tests/MusicTests/MacSpanDACLinkTests.swift
//
// The Mac link router: which way a request to SpanDAC on this Mac goes (the
// paired loopback TLS link, or the Unix socket an older SpanDAC still serves),
// and what a person reads when it goes nowhere. What is pinned: every route
// rule of the score's section 2, the TLS exchange against an in-process PSK
// peer on an OS-assigned port, a refused connect falling back to the socket, a
// refused HANDSHAKE never falling back, the Mac sentences (and the iPhone ones
// unchanged), the presence probe, and the XCTest guard on the live router.
//
// Nothing here touches the real socket, port 47321/47322, ~/.config/music or
// the keychain: every path, port and transport is injected, and the live
// router is shown to refuse inside the test process.
import Darwin
import XCTest
@testable import music

final class MacSpanDACLinkTests: XCTestCase {

    private let identity = String(repeating: "c0", count: 16)
    private let key = Data((0..<32).map { UInt8($0) })
    private let sourceID = "D2C4A6E8-1B3D-4F5A-8C7E-9A0B2C4D6E8F"

    private func record(identity: String? = nil, pairedAt: Date = Date(timeIntervalSince1970: 1_790_000_000),
                        sourceID: String? = nil) -> SpanDACPairRecord {
        SpanDACPairRecord(sourceID: sourceID ?? self.sourceID, sourceName: "Anthony’s Mac Studio",
                          pskID: identity ?? self.identity, pairKey: key,
                          serviceName: MacSpanDACLink.serviceName, pairedAt: pairedAt)
    }

    /// Counts what the router asked for, so a test can say a probe or the
    /// socket was NOT used.
    private final class Calls {
        var listening = 0
        var socket: [String] = []
        var tls: [(UInt16, String)] = []
    }

    private func link(pairs: Result<[SpanDACPairRecord], SpanDACLinkFailure> = .success([]),
                      socketExists: Bool = false,
                      listening: Bool = false,
                      port: UInt16 = 1,
                      socketReply: String = #"{"ok":true,"via":"socket"}"#,
                      calls: Calls) -> MacSpanDACLink {
        var link = MacSpanDACLink(
            loadPairs: { pairs },
            socketExists: { socketExists },
            listening: { calls.listening += 1; return listening },
            socketExchange: { line, _ in calls.socket.append(line); return socketReply })
        link.endpoint = ("127.0.0.1", port)
        let real = link.tlsExchange
        link.tlsExchange = { record, endpoint, line, timeout in
            calls.tls.append((endpoint.port, line))
            return try real(record, endpoint, line, timeout)
        }
        return link
    }

    private func thrown(_ body: () throws -> Any) -> SourceAppError? {
        do {
            _ = try body()
            XCTFail("expected a failure")
            return nil
        } catch let error as SourceAppError {
            return error
        } catch {
            XCTFail("unexpected \(error)")
            return nil
        }
    }

    // MARK: - The route rules (section 2), pure

    func testAMacPairGoesOverTLSWhetherOrNotTheSocketIsThere() {
        let r = record()
        var probed = 0
        XCTAssertEqual(MacSpanDACLink.route(pairs: .success([r]), socketExists: true,
                                            listening: { probed += 1; return true }), .paired(r))
        XCTAssertEqual(MacSpanDACLink.route(pairs: .success([r]), socketExists: false,
                                            listening: { probed += 1; return false }), .paired(r))
        XCTAssertEqual(probed, 0, "a pair never needs the presence probe")
    }

    func testNoPairAndASocketGoesOverTheSocketAsToday() {
        var probed = 0
        XCTAssertEqual(MacSpanDACLink.route(pairs: .success([]), socketExists: true,
                                            listening: { probed += 1; return true }), .socket)
        XCTAssertEqual(probed, 0, "the socket answers first; the loopback port is not probed")
    }

    func testNoPairNoSocketAndTheLoopbackPortAcceptingIsUnpaired() {
        XCTAssertEqual(MacSpanDACLink.route(pairs: .success([]), socketExists: false, listening: { true }), .unpaired)
    }

    func testNothingAtAllIsNone() {
        XCTAssertEqual(MacSpanDACLink.route(pairs: .success([]), socketExists: false, listening: { false }), .none)
    }

    func testUnusablePairingsFailClosedEvenWithASocket() {
        let why = SpanDACLinkFailure.pairingsUnavailable("SpanDAC pairings are unavailable: test.")
        var probed = 0
        XCTAssertEqual(MacSpanDACLink.route(pairs: .failure(why), socketExists: true,
                                            listening: { probed += 1; return true }), .unavailable(why))
        XCTAssertEqual(probed, 0)
    }

    func testOfSeveralPairsTheNewestIsUsed() {
        let old = record(identity: String(repeating: "aa", count: 16), pairedAt: Date(timeIntervalSince1970: 1_700_000_000),
                         sourceID: "A2C4A6E8-1B3D-4F5A-8C7E-9A0B2C4D6E8F")
        let new = record(identity: String(repeating: "bb", count: 16), pairedAt: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(MacSpanDACLink.route(pairs: .success([new, old]), socketExists: false, listening: { false }), .paired(new))
        XCTAssertEqual(MacSpanDACLink.route(pairs: .success([old, new]), socketExists: false, listening: { false }), .paired(new))
    }

    // MARK: - After a TLS failure (section 2), pure

    func testAConnectRefusedFallsBackToTheSocketOnlyWhenTheSocketIsThere() {
        XCTAssertEqual(MacSpanDACLink.afterTLS(.connectRefused, socketExists: true), .socket)
        XCTAssertEqual(MacSpanDACLink.afterTLS(.connectRefused, socketExists: false), .fail(.notRunning))
    }

    func testAPeerThatAcceptedAndThenFailedTheHandshakeNeverFallsBack() {
        // `.asleep` from the transport is a stall, a close or a reset after the
        // connect was accepted: never the socket, never "not running".
        XCTAssertEqual(MacSpanDACLink.afterTLS(.link(.asleep), socketExists: true), .fail(.macLink(.asleep)))
        XCTAssertEqual(MacSpanDACLink.afterTLS(.link(.asleep), socketExists: false), .fail(.macLink(.asleep)))
        XCTAssertEqual(SourceAppError.macLink(.asleep).message,
                       "Something on this Mac answered SpanDAC's port without finishing a secure connection; "
                           + "nothing was sent. Quit and reopen SpanDAC")
    }

    func testAHandshakeRefusalNeverFallsBackToTheSocket() {
        for status: OSStatus in [-9864, -9820, -9846, -9858] {
            XCTAssertEqual(MacSpanDACLink.afterTLS(.link(.refused(status)), socketExists: true),
                           .fail(.macLink(.refused(status))), "TLS \(status)")
        }
        XCTAssertEqual(MacSpanDACLink.afterTLS(.link(.unsafeCipher), socketExists: true), .fail(.macLink(.unsafeCipher)))
        XCTAssertEqual(MacSpanDACLink.afterTLS(.link(.notPaired), socketExists: true), .fail(.macLink(.notPaired)))
        let why = SpanDACLinkFailure.pairingsUnavailable("x")
        XCTAssertEqual(MacSpanDACLink.afterTLS(.link(why), socketExists: true), .fail(.macLink(why)))
    }

    func testNoAnswerIsATimeoutAndNeverASocketRetry() {
        XCTAssertEqual(MacSpanDACLink.afterTLS(.link(.noAnswer), socketExists: true), .fail(.timedOut))
        XCTAssertEqual(MacSpanDACLink.afterTLS(.link(.noAnswer), socketExists: false), .fail(.timedOut))
    }

    // MARK: - The router, end to end, with injected seams

    func testAPairedRequestIsAnsweredOverLoopbackTLSAndNeverTouchesTheSocket() throws {
        let server = try LoopbackPSKServer(identity: identity, key: key, reply: #"{"ok":true,"via":"tls"}"#)
        defer { server.stop() }
        let calls = Calls()
        let reply = try link(pairs: .success([record()]), socketExists: true, port: server.port, calls: calls)
            .send(line: #"{"op":"slice.status"}"#, timeout: 5)
        XCTAssertEqual(reply, #"{"ok":true,"via":"tls"}"#)
        XCTAssertEqual(server.requests, [#"{"op":"slice.status"}"#])
        XCTAssertEqual(server.negotiatedSuites, [0xCCAC])
        XCTAssertEqual(calls.tls.map(\.0), [server.port])
        XCTAssertEqual(calls.socket, [])
        XCTAssertEqual(calls.listening, 0)
    }

    func testARefusedConnectWithTheSocketThereFallsBackToTheSocket() throws {
        let server = try LoopbackPSKServer(identity: identity, key: key, reply: #"{"ok":true}"#)
        let closedPort = server.port
        server.stopAndWaitUntilClosed()
        let calls = Calls()
        let reply = try link(pairs: .success([record()]), socketExists: true, port: closedPort, calls: calls)
            .send(line: #"{"op":"slice.status"}"#, timeout: 5)
        XCTAssertEqual(reply, #"{"ok":true,"via":"socket"}"#)
        XCTAssertEqual(calls.tls.count, 1)
        XCTAssertEqual(calls.socket, [#"{"op":"slice.status"}"#])
    }

    func testARefusedConnectWithNoSocketIsNotRunningSoTheStarterCanStartIt() throws {
        let server = try LoopbackPSKServer(identity: identity, key: key, reply: #"{"ok":true}"#)
        let closedPort = server.port
        server.stopAndWaitUntilClosed()
        let calls = Calls()
        XCTAssertEqual(thrown { try self.link(pairs: .success([self.record()]), socketExists: false, port: closedPort,
                                              calls: calls).send(line: "x", timeout: 5) }, .notRunning)
        XCTAssertEqual(calls.socket, [])
    }

    func testARefusedHandshakeFailsClosedInWordsAndNeverUsesTheSocket() throws {
        // The peer knows a different identity: SpanDAC on this Mac forgot MusicTUI.
        let server = try LoopbackPSKServer(identity: String(repeating: "d1", count: 16), key: key, reply: #"{"ok":true}"#)
        defer { server.stop() }
        let calls = Calls()
        let started = Date()
        let error = thrown { try self.link(pairs: .success([self.record()]), socketExists: true, port: server.port,
                                           calls: calls).send(line: "x", timeout: 10) }
        guard case .macLink(.refused)? = error else { return XCTFail("expected a TLS refusal, got \(String(describing: error))") }
        XCTAssertEqual(error?.message, "SpanDAC on this Mac no longer knows MusicTUI; pair again from the Output tab")
        XCTAssertEqual(calls.socket, [], "an authentication failure never falls back to the socket")
        XCTAssertEqual(server.applicationBytes, 0)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "a refusal is final, not waited on")
    }

    // MARK: - Only a refused CONNECT falls back (Codex r1 B1)

    func testAPeerThatAcceptsTCPAndStallsTheHandshakeFailsClosedAndNeverUsesTheSocket() throws {
        let peer = try RawTCPPeer(behaviour: .stall)
        defer { peer.stop() }
        let calls = Calls()
        let error = thrown { try self.link(pairs: .success([self.record()]), socketExists: true, port: peer.port,
                                           calls: calls).send(line: "x", timeout: 1) }
        XCTAssertEqual(calls.socket, [], "a stalled handshake is not a refused connect; the socket is never used")
        XCTAssertEqual(calls.tls.count, 1)
        XCTAssertGreaterThanOrEqual(peer.accepted, 1, "the peer did accept the TCP connection")
        XCTAssertEqual(error, .macLink(.asleep))
        XCTAssertEqual(error?.message, SpanDACLinkFailure.asleep.macSentence)
        XCTAssertNotEqual(error, .notRunning, "a stalled peer is not 'not running', which would start SpanDAC")
    }

    func testAPeerThatClosesDuringTheHandshakeFailsClosedAndNeverUsesTheSocket() throws {
        for behaviour in [RawTCPPeer.Behaviour.closeAtOnce, .closeAfterFirstBytes, .resetAfterFirstBytes] {
            let peer = try RawTCPPeer(behaviour: behaviour)
            defer { peer.stop() }
            let calls = Calls()
            let error = thrown { try self.link(pairs: .success([self.record()]), socketExists: true, port: peer.port,
                                               calls: calls).send(line: "x", timeout: 3) }
            XCTAssertEqual(calls.socket, [], "\(behaviour): a closed handshake is not a refused connect")
            XCTAssertEqual(calls.tls.count, 1, "\(behaviour)")
            XCTAssertGreaterThanOrEqual(peer.accepted, 1, "\(behaviour): the peer did accept the TCP connection")
            XCTAssertNotNil(error, "\(behaviour)")
            XCTAssertNotEqual(error, .notRunning, "\(behaviour)")
            if case .macLink? = error {} else { XCTFail("\(behaviour): expected a Mac link failure, got \(String(describing: error))") }
        }
    }

    func testNoPairAndTheSocketGoesOverTheSocket() throws {
        let calls = Calls()
        XCTAssertEqual(try link(socketExists: true, calls: calls).send(line: "x", timeout: 1), #"{"ok":true,"via":"socket"}"#)
        XCTAssertEqual(calls.socket, ["x"])
        XCTAssertEqual(calls.tls.count, 0)
    }

    func testNoPairNoSocketButTheLoopbackPortAcceptingAsksForPairing() {
        let calls = Calls()
        let error = thrown { try self.link(socketExists: false, listening: true, calls: calls).send(line: "x", timeout: 1) }
        XCTAssertEqual(error, .macLink(.notPaired))
        XCTAssertEqual(error?.message, "SpanDAC on this Mac needs pairing; press Enter on its row in the Output tab")
        XCTAssertEqual(calls.socket, [])
        XCTAssertEqual(calls.tls.count, 0)
    }

    func testNothingListeningIsNotRunning() {
        let calls = Calls()
        XCTAssertEqual(thrown { try self.link(calls: calls).send(line: "x", timeout: 1) }, .notRunning)
        XCTAssertEqual(calls.listening, 1)
    }

    // MARK: - A dead socket file does not block pairing (live finding 2026-11-29)

    /// A link whose socket exchange throws `error` (what the live closure throws
    /// when the Unix connect is refused outright).
    private func linkWithSocketThrowing(_ error: Error, pairs: [SpanDACPairRecord] = [], listening: Bool,
                                        port: UInt16 = 1, calls: Calls) -> MacSpanDACLink {
        var link = MacSpanDACLink(
            loadPairs: { .success(pairs) },
            socketExists: { true },
            listening: { calls.listening += 1; return listening },
            socketExchange: { line, _ in calls.socket.append(line); throw error })
        link.endpoint = ("127.0.0.1", port)
        return link
    }

    func testNoPairARefusedSocketWithTheLoopbackListeningIsUnpairedAndOffersPairing() {
        let calls = Calls()
        let error = thrown { try self.linkWithSocketThrowing(SpanDACConnectRefused(), listening: true, calls: calls)
            .send(line: "x", timeout: 1) }
        XCTAssertEqual(error, .macLink(.notPaired))
        XCTAssertEqual(error?.message, "SpanDAC on this Mac needs pairing; press Enter on its row in the Output tab")
        XCTAssertEqual(calls.socket, ["x"], "the socket is tried once, and the request is never resent another way")
        XCTAssertEqual(calls.listening, 1)
        XCTAssertNotEqual(error, .notRunning, "not 'not running', which would start a second SpanDAC")
    }

    func testNoPairARefusedSocketAndNothingOnTheLoopbackIsStillNotRunning() {
        let calls = Calls()
        XCTAssertEqual(thrown { try self.linkWithSocketThrowing(SpanDACConnectRefused(), listening: false, calls: calls)
            .send(line: "x", timeout: 1) }, .notRunning)
        XCTAssertEqual(calls.listening, 1)
    }

    func testNoPairASocketThatAnswersAlwaysWinsAndTheLoopbackIsNotProbed() throws {
        let calls = Calls()
        XCTAssertEqual(try link(socketExists: true, listening: true, calls: calls).send(line: "x", timeout: 1),
                       #"{"ok":true,"via":"socket"}"#)
        XCTAssertEqual(calls.listening, 0)
    }

    func testNoPairAnyOtherSocketFailureKeepsItsOwnWordsAndNeverProbesOrResends() {
        let others: [SourceAppError] = [.timedOut, .socketUnavailable("permission denied"), .unreadable, .notRunning]
        for failure in others {
            let calls = Calls()
            XCTAssertEqual(thrown { try self.linkWithSocketThrowing(failure, listening: true, calls: calls)
                .send(line: "x", timeout: 1) }, failure, "\(failure)")
            XCTAssertEqual(calls.socket, ["x"], "\(failure): one attempt")
            XCTAssertEqual(calls.listening, 0, "\(failure): only an outright refusal asks the loopback port")
        }
    }

    func testWithAPairARefusedSocketAfterARefusedConnectStaysNotRunning() throws {
        let server = try LoopbackPSKServer(identity: identity, key: key, reply: #"{"ok":true}"#)
        let closedPort = server.port
        server.stopAndWaitUntilClosed()
        let calls = Calls()
        // TLS refused, the socket refused too: today's "not running", whatever the paired port does.
        XCTAssertEqual(thrown { try self.linkWithSocketThrowing(SpanDACConnectRefused(), pairs: [self.record()],
                                                                listening: true, port: closedPort, calls: calls)
            .send(line: "x", timeout: 5) }, .notRunning)
        XCTAssertEqual(calls.socket, ["x"])
        XCTAssertEqual(calls.listening, 0, "a pair never turns into 'unpaired'")
    }

    // MARK: - The socket connect says when it was refused outright

    /// A Unix socket file in a temporary directory with nobody listening: bind,
    /// then close, which leaves the file behind (what a quit SpanDAC left).
    private func staleSocket() throws -> String {
        let dir = NSTemporaryDirectory() + "mlk-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/c.sock"
        let fd = try bindUnix(path)
        close(fd)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        return path
    }

    private func bindUnix(_ path: String, listen: Bool = false) throws -> Int32 {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        try XCTUnwrap(bytes.count < capacity ? true : nil)
        withUnsafeMutablePointer(to: &addr.sun_path) { raw in
            raw.withMemoryRebound(to: CChar.self, capacity: capacity) { dst in
                for (i, b) in bytes.enumerated() { dst[i] = CChar(bitPattern: b) }
                dst[bytes.count] = 0
            }
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        if listen { XCTAssertEqual(Darwin.listen(fd, 4), 0) }
        return fd
    }

    func testAStaleSocketFileReportsARefusedConnectOnlyWhenAsked() throws {
        let path = try staleSocket()
        XCTAssertThrowsError(try SourceAppStationSearch.sendOverUnixPath(path, line: "x", timeout: 1,
                                                                         reportsRefusedConnect: true)) {
            XCTAssertTrue($0 is SpanDACConnectRefused, "\($0)")
        }
        // Today's words for every other caller.
        XCTAssertEqual(thrown { try SourceAppStationSearch.sendOverUnixPath(path, line: "x", timeout: 1) }, .notRunning)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path), "the client never removes the socket file")
    }

    func testAMissingSocketFileIsNotARefusedConnect() {
        let path = NSTemporaryDirectory() + "mlk-missing-\(UUID().uuidString.prefix(8)).sock"
        XCTAssertEqual(thrown { try SourceAppStationSearch.sendOverUnixPath(path, line: "x", timeout: 1,
                                                                            reportsRefusedConnect: true) }, .notRunning)
    }

    func testASocketThatAcceptsTheConnectAndNeverAnswersIsATimeoutNotARefusedConnect() throws {
        let dir = NSTemporaryDirectory() + "mlk-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        let fd = try bindUnix(dir + "/c.sock", listen: true)
        defer { close(fd) }
        XCTAssertEqual(thrown { try SourceAppStationSearch.sendOverUnixPath(dir + "/c.sock", line: "x", timeout: 0.3,
                                                                            reportsRefusedConnect: true) }, .timedOut)
    }

    func testUnusablePairingsAreRefusedInTheirOwnWordsAndTheSocketIsNotUsed() {
        let calls = Calls()
        let why = "SpanDAC pairings are unavailable: its folder /x is not private to you (it must be mode 0700)."
        let error = thrown { try self.link(pairs: .failure(.pairingsUnavailable(why)), socketExists: true,
                                           calls: calls).send(line: "x", timeout: 1) }
        XCTAssertEqual(error, .macLink(.pairingsUnavailable(why)))
        XCTAssertEqual(error?.message, why)
        XCTAssertEqual(calls.socket, [])
    }

    // MARK: - The pairs file

    func testThePairsComeFromMacPairedJSONBesidePairedJSON() {
        XCTAssertEqual(MacSpanDACLink.pairedStorePath,
                       NSString(string: "~/.config/music/spandac/mac-paired.json").expandingTildeInPath)
        XCTAssertEqual(MacSpanDACLink.serviceName, "loopback")
        XCTAssertEqual(MacSpanDACLink.pairedPort, 47321)
        XCTAssertEqual(MacSpanDACLink.pairingPort, 47322)
        XCTAssertEqual(MacSpanDACLink.host, "127.0.0.1")
    }

    func testAMissingPairsFileIsNoPairAndAnUnsafeOneIsUnavailable() throws {
        let dir = NSTemporaryDirectory() + "mac-link-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = SpanDACPairedStore(path: dir + "/spandac/mac-paired.json")
        XCTAssertEqual(try MacSpanDACLink.pairs(in: store).get(), [])

        try store.save(record())
        XCTAssertEqual(try MacSpanDACLink.pairs(in: store).get(), [record()])

        chmod(dir + "/spandac", 0o755)
        guard case .failure(.pairingsUnavailable(let why)) = MacSpanDACLink.pairs(in: store) else {
            return XCTFail("an unsafe folder must be refused")
        }
        XCTAssertTrue(why.contains("not private"), why)
    }

    // MARK: - The pairs file is read once, and a damaged one fails closed (Codex r1 B2)

    private func macStore(_ dir: String) -> SpanDACPairedStore {
        SpanDACPairedStore(path: dir + "/spandac/mac-paired.json", damagedRecords: .setAside)
    }

    private let damagedSentence = "MusicTUI's pair with SpanDAC on this Mac is damaged; pair again from the Output tab"

    /// Writes `pairs` (raw JSON objects) as a mode 0600 file in a 0700 folder.
    private func writePairsFile(_ dir: String, pairs: [String]) throws {
        let folder = dir + "/spandac"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        chmod(dir, 0o700); chmod(folder, 0o700)
        let json = #"{"version":1,"controller_id":"5B3C1E2A-0F4D-4C6B-9A8E-7D6C5B4A3F21","pairs":["#
            + pairs.joined(separator: ",") + "]}"
        let path = folder + "/mac-paired.json"
        XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: Data(json.utf8)))
        chmod(path, 0o600)
    }

    private func recordJSON(kPair: Data? = nil) -> String {
        #"{"sid":"\#(sourceID)","sname":"SpanDAC","psk_id":"\#(identity)","k_pair":"\#((kPair ?? key).base64EncodedString())","service":"loopback","paired_at":"2026-11-28T10:00:00Z"}"#
    }

    func testThePairsFileIsCheckedAndReadInOneRead() throws {
        let dir = NSTemporaryDirectory() + "mac-link-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = macStore(dir)
        try store.save(record())
        // The file turns unsafe after the first read: a second read (the old
        // check-then-read) would see it unreadable and report no pair.
        var reads = 0
        store.beforeEachRead = {
            reads += 1
            if reads >= 2 { chmod(dir + "/spandac/mac-paired.json", 0o644) }
        }
        let result = MacSpanDACLink.pairs(in: store)
        XCTAssertEqual(reads, 1, "one read decides both whether the file is safe and what it holds")
        XCTAssertEqual(result, .success([record()]))
    }

    func testAPairsFileThatFailsItsOneReadFailsClosedAndNeverReadsAsNoPair() throws {
        let dir = NSTemporaryDirectory() + "mac-link-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = macStore(dir)
        try store.save(record())
        store.beforeEachRead = { chmod(dir + "/spandac/mac-paired.json", 0o644) }
        guard case .failure(.pairingsUnavailable(let why)) = MacSpanDACLink.pairs(in: store) else {
            return XCTFail("a file that is unsafe at its read must be refused, never read as no pair")
        }
        XCTAssertTrue(why.contains("mode 0600"), why)
        // And so the router never falls back to the socket.
        let calls = Calls()
        var router = self.link(socketExists: true, calls: calls)
        router.loadPairs = { MacSpanDACLink.pairs(in: store) }
        XCTAssertEqual(thrown { try router.send(line: "x", timeout: 1) }, .macLink(.pairingsUnavailable(why)))
        XCTAssertEqual(calls.socket, [])
    }

    func testAMacPairThatIsNotWellFormedFailsClosedAndAsksToPairAgain() throws {
        let dir = NSTemporaryDirectory() + "mac-link-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try writePairsFile(dir, pairs: [recordJSON(kPair: Data(repeating: 9, count: 16))])
        XCTAssertEqual(MacSpanDACLink.pairs(in: macStore(dir)), .failure(.pairingsUnavailable(damagedSentence)))
        XCTAssertEqual(SourceAppError.macLink(.pairingsUnavailable(damagedSentence)).message, damagedSentence)
        let calls = Calls()
        var router = self.link(socketExists: true, calls: calls)
        let store = macStore(dir)
        router.loadPairs = { MacSpanDACLink.pairs(in: store) }
        XCTAssertEqual(thrown { try router.send(line: "x", timeout: 1) }, .macLink(.pairingsUnavailable(damagedSentence)))
        XCTAssertEqual(calls.socket, [], "a damaged sole pair is never read as no pair and routed to the socket")
        XCTAssertEqual(calls.tls.count, 0)
    }

    func testAMacPairThatDoesNotDecodeFailsClosedAndAsksToPairAgain() throws {
        let dir = NSTemporaryDirectory() + "mac-link-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        for damaged in [#"{"sid":"\#(sourceID)","sname":"SpanDAC"}"#,                  // fields missing
                        recordJSON().replacingOccurrences(of: key.base64EncodedString(), with: "!!not base64!!"),
                        #""a string, not a record""#] {
            try writePairsFile(dir, pairs: [damaged])
            XCTAssertEqual(MacSpanDACLink.pairs(in: macStore(dir)), .failure(.pairingsUnavailable(damagedSentence)),
                           damaged)
        }
    }

    func testADamagedRecordBesideAGoodOneStillFailsClosed() throws {
        let dir = NSTemporaryDirectory() + "mac-link-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try writePairsFile(dir, pairs: [recordJSON(), recordJSON(kPair: Data(repeating: 9, count: 16))])
        XCTAssertEqual(MacSpanDACLink.pairs(in: macStore(dir)), .failure(.pairingsUnavailable(damagedSentence)))
    }

    func testPairingAgainReplacesADamagedMacPair() throws {
        let dir = NSTemporaryDirectory() + "mac-link-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let fresh = SpanDACPairResult(sourceID: sourceID, sourceName: "SpanDAC", pskID: String(repeating: "ab", count: 16),
                                      pairKey: Data(repeating: 7, count: 32))
        for damaged in [recordJSON(kPair: Data(repeating: 9, count: 16)), #"{"sid":"x"}"#] {
            try writePairsFile(dir, pairs: [damaged])
            let store = macStore(dir)
            let at = Date(timeIntervalSince1970: 1_800_000_000)
            XCTAssertNil(MacSpanDACPairing.save(fresh, in: store, at: at), damaged)
            XCTAssertEqual(try MacSpanDACLink.pairs(in: macStore(dir)).get().map(\.pskID), [fresh.pskID], damaged)
        }
    }

    func testTheLiveMacStoreSetsDamagedRecordsAside() {
        XCTAssertEqual(MacSpanDACLink.pairedStore.damagedRecords, .setAside)
        XCTAssertEqual(MacSpanDACLink.pairedStore.path, MacSpanDACLink.pairedStorePath)
        XCTAssertEqual(SpanDACPairedStore(path: "/x").damagedRecords, .paired, "paired.json keeps its rule")
    }

    // MARK: - Sentences

    func testTheMacSentences() {
        XCTAssertEqual(SourceAppError.macLink(.notPaired).message,
                       "SpanDAC on this Mac needs pairing; press Enter on its row in the Output tab")
        XCTAssertEqual(SourceAppError.macLink(.refused(-9864)).message,
                       "SpanDAC on this Mac no longer knows MusicTUI; pair again from the Output tab")
        XCTAssertEqual(SourceAppError.macLink(.refused(-9820)).message,
                       "SpanDAC on this Mac no longer knows MusicTUI; pair again from the Output tab")
        XCTAssertEqual(SourceAppError.macLink(.unsafeCipher).message,
                       "SpanDAC on this Mac negotiated an unsafe cipher; update SpanDAC")
        XCTAssertEqual(SourceAppError.macLink(.pairingsUnavailable("why.")).message, "why.")
    }

    func testTheReadinessSentencesForTheMacLink() {
        XCTAssertEqual(SourceReadiness.from(SourceAppError.macLink(.notPaired)),
                       .unavailable("SpanDAC on this Mac needs pairing; press Enter on its row in the Output tab"))
        XCTAssertEqual(SourceReadiness.from(SourceAppError.macLink(.refused(-9846))),
                       .unavailable("SpanDAC on this Mac no longer knows MusicTUI; pair again from the Output tab"))
        XCTAssertEqual(SourceReadiness.from(SourceAppError.macLink(.unsafeCipher)),
                       .unavailable("SpanDAC on this Mac negotiated an unsafe cipher; update SpanDAC"))
    }

    func testTheIPhoneSentencesAreUnchanged() {
        XCTAssertEqual(SourceAppError.link(.notPaired).message,
                       "This Mac is not paired with that SpanDAC; pair it from the Output tab.")
        XCTAssertEqual(SourceAppError.link(.refused(-9864)).message, "SpanDAC no longer recognises this Mac; pair again")
        XCTAssertEqual(SourceAppError.link(.unsafeCipher).message, "SpanDAC negotiated an unsafe cipher; update it")
        XCTAssertEqual(SourceReadiness.from(SourceAppError.link(.notPaired)),
                       .unavailable("This Mac is not paired with that SpanDAC; pair it from the Output tab."))
    }

    // MARK: - Presence

    func testPresenceIsTheSocketFileOrAnAcceptedLoopbackConnect() {
        var probed = 0
        XCTAssertTrue(MacSpanDACLink.present(socketExists: { true }, listening: { probed += 1; return false }))
        XCTAssertEqual(probed, 0, "the socket file answers first; nothing is connected")
        XCTAssertTrue(MacSpanDACLink.present(socketExists: { false }, listening: { true }))
        XCTAssertFalse(MacSpanDACLink.present(socketExists: { false }, listening: { false }))
    }

    func testTheLoopbackProbeSeesAListenerAndNotAClosedPort() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(Darwin.listen(fd, 4), 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        let port = UInt16(bigEndian: addr.sin_port)
        XCTAssertNotEqual(port, 0)

        XCTAssertTrue(MacSpanDACLink.tcpAccepts(host: "127.0.0.1", port: port, timeout: 0.5))
        close(fd)
        let started = Date()
        XCTAssertFalse(MacSpanDACLink.tcpAccepts(host: "127.0.0.1", port: port, timeout: 0.5))
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0, "bounded by its timeout")
    }

    // MARK: - The XCTest guard

    func testTheLiveRouterAndProbeRefuseInsideTheTestProcess() {
        XCTAssertTrue(MacSpanDACLink.isUnderXCTest)
        var built = 0
        let error = thrown {
            try MacSpanDACLink.guarded(underTest: true, make: {
                built += 1
                return MacSpanDACLink(loadPairs: { XCTFail("read the pairs"); return .success([]) },
                                      socketExists: { XCTFail("checked the socket"); return true },
                                      listening: { XCTFail("connected"); return true },
                                      socketExchange: { _, _ in XCTFail("used the socket"); return "" })
            }).send(line: "x", timeout: 1)
        }
        XCTAssertEqual(error, .notRunning)
        XCTAssertEqual(built, 0, "under XCTest the live router is never built, so nothing is read or connected")
        XCTAssertFalse(MacSpanDACLink.present(), "the live probe is false under XCTest")
        XCTAssertEqual(thrown { try SourceAppStationSearch.sendOverUnixSocket(path: SourceAppStationSearch.socketPath,
                                                                             line: "x") }, .notRunning)
    }

    func testOutsideTheGuardTheLiveRouterIsBuilt() throws {
        var built = 0
        let reply = try MacSpanDACLink.guarded(underTest: false, make: {
            built += 1
            return MacSpanDACLink(loadPairs: { .success([]) }, socketExists: { true }, listening: { false },
                                  socketExchange: { _, _ in "socket" })
        }).send(line: "x", timeout: 1)
        XCTAssertEqual(reply, "socket")
        XCTAssertEqual(built, 1)
    }

    func testATemporarySocketPathIsStillPlainUnix() {
        // Every path but the live one keeps today's transport: a missing temp
        // socket is not running, with no router in the way.
        let path = NSTemporaryDirectory() + "mac-link-\(UUID().uuidString).sock"
        XCTAssertEqual(thrown { try SourceAppStationSearch.sendOverUnixSocket(path: path, line: "x") }, .notRunning)
    }
}

/// A plain TCP peer on 127.0.0.1 that accepts and never speaks TLS: it holds
/// each connection open without reading (`stall`), closes it at once, closes
/// after the first bytes (the ClientHello), or resets it after them. Stands in
/// for anything that occupies the paired port and is not SpanDAC.
final class RawTCPPeer {
    enum Behaviour { case stall, closeAtOnce, closeAfterFirstBytes, resetAfterFirstBytes }

    private let fd: Int32
    private let behaviour: Behaviour
    private let lock = NSLock()
    private var held: [Int32] = []
    private var _accepted = 0
    private var stopped = false
    private(set) var port: UInt16 = 0

    var accepted: Int { lock.lock(); defer { lock.unlock() }; return _accepted }

    init(behaviour: Behaviour) throws {
        self.behaviour = behaviour
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SourceAppError.notRunning }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, Darwin.listen(fd, 8) == 0 else { close(fd); throw SourceAppError.notRunning }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        port = UInt16(bigEndian: addr.sin_port)
        let listening = fd
        Thread.detachNewThread { [weak self] in
            while true {
                let client = accept(listening, nil, nil)
                guard client >= 0 else { return }
                guard let self else { close(client); return }
                self.handle(client)
            }
        }
    }

    private func handle(_ client: Int32) {
        lock.lock(); _accepted += 1; let isStopped = stopped; lock.unlock()
        if isStopped { close(client); return }
        switch behaviour {
        case .stall:
            lock.lock(); held.append(client); lock.unlock()
        case .closeAtOnce:
            close(client)
        case .closeAfterFirstBytes, .resetAfterFirstBytes:
            var buffer = [UInt8](repeating: 0, count: 4096)
            _ = read(client, &buffer, buffer.count)
            if behaviour == .resetAfterFirstBytes {
                var linger = Darwin.linger(l_onoff: 1, l_linger: 0)
                setsockopt(client, SOL_SOCKET, SO_LINGER, &linger, socklen_t(MemoryLayout<Darwin.linger>.size))
            }
            close(client)
        }
    }

    func stop() {
        lock.lock(); stopped = true; let toClose = held; held = []; lock.unlock()
        toClose.forEach { close($0) }
        shutdown(fd, SHUT_RDWR)
        close(fd)
    }
}
