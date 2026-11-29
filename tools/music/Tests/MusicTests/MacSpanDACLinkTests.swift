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
        XCTAssertEqual(MacSpanDACLink.afterTLS(.asleep, socketExists: true), .socket)
        XCTAssertEqual(MacSpanDACLink.afterTLS(.asleep, socketExists: false), .fail(.notRunning))
    }

    func testAHandshakeRefusalNeverFallsBackToTheSocket() {
        for status: OSStatus in [-9864, -9820, -9846, -9858] {
            XCTAssertEqual(MacSpanDACLink.afterTLS(.refused(status), socketExists: true),
                           .fail(.macLink(.refused(status))), "TLS \(status)")
        }
        XCTAssertEqual(MacSpanDACLink.afterTLS(.unsafeCipher, socketExists: true), .fail(.macLink(.unsafeCipher)))
        XCTAssertEqual(MacSpanDACLink.afterTLS(.notPaired, socketExists: true), .fail(.macLink(.notPaired)))
        let why = SpanDACLinkFailure.pairingsUnavailable("x")
        XCTAssertEqual(MacSpanDACLink.afterTLS(why, socketExists: true), .fail(.macLink(why)))
    }

    func testNoAnswerIsATimeoutAndNeverASocketRetry() {
        XCTAssertEqual(MacSpanDACLink.afterTLS(.noAnswer, socketExists: true), .fail(.timedOut))
        XCTAssertEqual(MacSpanDACLink.afterTLS(.noAnswer, socketExists: false), .fail(.timedOut))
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
