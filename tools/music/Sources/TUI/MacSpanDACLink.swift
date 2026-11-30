// SpanDAC on this Mac over the paired loopback link, with the Unix socket an
// older (or unsandboxed) SpanDAC still serves as the fallback.
//
// **One choke point.** `SourceAppStationSearch.send` hands every request for
// the live Mac path (`socketPath`) to this router; every other path (the
// tests' temporary sockets) is plain Unix as before. The router decides, per
// request, from three facts: is there a Mac pair in `mac-paired.json`, is the
// socket file there, and does 127.0.0.1:47321 accept a connection.
//
// **The rules (score section 2).** A pair goes over TLS 1.2 PSK 0xCCAC to
// 127.0.0.1:47321 with the existing `SpanDACTLSTransport`. A refused CONNECT
// (ECONNREFUSED, nothing listening) with the socket there goes over the
// socket (an older SpanDAC is running); a refused HANDSHAKE fails closed and
// says "pair again", and a peer that accepts and then stalls, closes or resets
// the handshake fails closed in its own words: never a quiet socket fallback
// after anything answered on the port. No pair and the socket:
// the socket, exactly as today. No pair, no socket and the port accepting:
// "needs pairing". Nothing: not running, so the starter's start-and-retry
// stays as it is.
//
// **A dead socket file is not an answer.** With no pair, a socket file that is
// there but REFUSES the connect (nothing listening: SpanDAC quit and left it)
// is tried once; on that refusal, and only that one, the paired port is asked,
// and if it listens the Mac is unpaired (pairing is offered, the request fails
// "needs pairing"), otherwise "not running". Timeouts, resets, bad replies and
// permission errors keep their own words, and nothing is ever resent another
// way. The client never touches the file. With a pair, a refused socket after
// a refused TLS connect stays "not running".
//
// **Fail closed.** A pairs file that cannot be used safely is refused in its
// own words, with or without a socket: a credential check that failed is
// never something to route around. The check and the read are one read, and
// a damaged record (one that does not decode, or is not well formed) is
// refused with "pair again", never read as no pair.
//
// Two literals in two repositories, as `socketPath` is: the ports must match
// SpanDAC's `SpanDACNetwork.macPairedPort` / `macPairingPort`. The drift risk
// is named rather than hidden: if SpanDAC moves a port, this reports "not
// running" (or the socket fallback) until it is updated too.
import Darwin
import Foundation

/// Which way one request to SpanDAC on this Mac goes, before any byte is sent.
enum MacSpanDACRoute: Equatable {
    /// The paired loopback TLS link, with this pair.
    case paired(SpanDACPairRecord)
    /// The Unix control socket, as before pairing existed.
    case socket
    /// SpanDAC on this Mac is listening and has no pair with this MusicTUI.
    case unpaired
    /// Nothing to talk to.
    case none
    /// The Mac pairs file cannot be used; refused in its words.
    case unavailable(SpanDACLinkFailure)
}

/// A router that sends one line to SpanDAC on this Mac.
protocol MacSpanDACRouting {
    func send(line: String, timeout: TimeInterval) throws -> String
}

/// What the router gives inside the test process: always "not running", and
/// nothing read, checked or connected.
private struct RefusingMacSpanDACRouter: MacSpanDACRouting {
    func send(line: String, timeout: TimeInterval) throws -> String { throw SourceAppError.notRunning }
}

struct MacSpanDACLink: MacSpanDACRouting {

    static let host = "127.0.0.1"
    /// SpanDAC's paired TLS listener (`SpanDACNetwork.macPairedPort`).
    static let pairedPort: UInt16 = 47321
    /// SpanDAC's pairing listener (`SpanDACNetwork.macPairingPort`).
    static let pairingPort: UInt16 = 47322
    /// The `serviceName` a Mac pair is saved under: there is no Bonjour
    /// service on the Mac, and the record requires a non-empty one.
    static let serviceName = "loopback"
    /// How long the presence probe waits for a loopback connect. On loopback
    /// an answer is immediate either way; this only bounds a wedged stack.
    static let probeTimeout: TimeInterval = 0.5

    /// `~/.config/music/spandac/mac-paired.json`: separate from `paired.json`,
    /// so the network rows and older MusicTUIs never see the Mac's pair.
    static var pairedStorePath: String {
        NSString(string: "~/.config/music/spandac/mac-paired.json").expandingTildeInPath
    }

    /// The Mac pairs file's store.
    /// Damaged records are set aside and counted, so a damaged pair fails
    /// closed instead of reading as no pair, and a re-pair rewrites the file
    /// with only good records.
    static var pairedStore: SpanDACPairedStore { SpanDACPairedStore(path: pairedStorePath, damagedRecords: .setAside) }

    /// What a person reads when the Mac pairs file holds a record that does
    /// not decode or is not well formed.
    static let damagedPairSentence = "MusicTUI's pair with SpanDAC on this Mac is damaged; pair again from the Output tab"

    // MARK: - Seams

    var loadPairs: () -> Result<[SpanDACPairRecord], SpanDACLinkFailure>
    var socketExists: () -> Bool
    var listening: () -> Bool
    var socketExchange: (String, TimeInterval) throws -> String
    /// Where the paired TLS link connects. Tests inject an OS-assigned port.
    var endpoint: (host: String, port: UInt16) = (MacSpanDACLink.host, MacSpanDACLink.pairedPort)
    var tlsExchange: (SpanDACPairRecord, (host: String, port: UInt16), String, TimeInterval) throws -> String =
        MacSpanDACLink.exchangeOverTLS

    init(loadPairs: @escaping () -> Result<[SpanDACPairRecord], SpanDACLinkFailure>,
         socketExists: @escaping () -> Bool,
         listening: @escaping () -> Bool,
         socketExchange: @escaping (String, TimeInterval) throws -> String) {
        self.loadPairs = loadPairs
        self.socketExists = socketExists
        self.listening = listening
        self.socketExchange = socketExchange
    }

    // MARK: - The rules, pure

    /// Section 2, before anything is sent. `listening` is asked only when
    /// neither a pair nor the socket decides it.
    static func route(pairs: Result<[SpanDACPairRecord], SpanDACLinkFailure>,
                      socketExists: Bool,
                      listening: () -> Bool) -> MacSpanDACRoute {
        let list: [SpanDACPairRecord]
        switch pairs {
        case .failure(let why): return .unavailable(why)
        case .success(let found): list = found
        }
        // A re-pair with a different SpanDAC (sandboxed after unsandboxed)
        // adds a record beside the old one; the newest is the one that SpanDAC
        // now knows. Ties keep the later record in the file.
        if let newest = list.enumerated().max(by: { a, b in
            a.element.pairedAt != b.element.pairedAt ? a.element.pairedAt < b.element.pairedAt : a.offset < b.offset
        })?.element {
            return .paired(newest)
        }
        if socketExists { return .socket }
        return listening() ? .unpaired : .none
    }

    /// What follows a TLS request that failed.
    enum AfterTLS: Equatable {
        case socket
        case fail(SourceAppError)
    }

    /// How a TLS request failed: its TCP connect was refused outright
    /// (`SpanDACConnectRefused`: nothing listens on 47321), or anything else.
    enum TLSFailure: Equatable {
        case connectRefused
        case link(SpanDACLinkFailure)
    }

    /// Section 2, after a TLS failure. Only a refused CONNECT may use the
    /// socket, and only when it is there. A peer that accepted the connection
    /// and then stalled, closed or reset the handshake (`.asleep`) fails
    /// closed in words, as an authentication failure does: something answered
    /// on SpanDAC's port without being SpanDAC's paired link, and a request
    /// never quietly goes another way after that.
    static func afterTLS(_ failure: TLSFailure, socketExists: Bool) -> AfterTLS {
        let link: SpanDACLinkFailure
        switch failure {
        case .connectRefused: return socketExists ? .socket : .fail(.notRunning)
        case .link(let found): link = found
        }
        switch link {
        case .asleep:
            return .fail(.macLink(.asleep))
        case .noAnswer:
            return .fail(.timedOut)
        case .notFound:
            // Only an unusable port number reaches this with a fixed endpoint.
            return .fail(.notRunning)
        case .refused, .unsafeCipher, .notPaired, .pairingsUnavailable, .forgotten, .localNetworkDenied:
            return .fail(.macLink(link))
        }
    }

    // MARK: - One request

    func send(line: String, timeout: TimeInterval) throws -> String {
        let socketThere = socketExists()
        switch Self.route(pairs: loadPairs(), socketExists: socketThere, listening: listening) {
        case .unavailable(let why):
            throw SourceAppError.macLink(why)
        case .socket:
            do {
                return try socketExchange(line, timeout)
            } catch is SpanDACConnectRefused {
                // The socket file is there and nobody listens (a SpanDAC that
                // quit left it). Nothing was sent. With the paired port
                // listening, this Mac is simply not paired, exactly as when
                // there is no file; with nothing there, "not running". The
                // request is never resent another way.
                if listening() { throw SourceAppError.macLink(.notPaired) }
                throw SourceAppError.notRunning
            }
        case .unpaired:
            throw SourceAppError.macLink(.notPaired)
        case .none:
            throw SourceAppError.notRunning
        case .paired(let record):
            do {
                return try tlsExchange(record, endpoint, line, timeout)
            } catch is SpanDACConnectRefused {
                switch Self.afterTLS(.connectRefused, socketExists: socketThere) {
                case .socket: return try fallBackToSocket(line, timeout)
                case .fail(let error): throw error
                }
            } catch SourceAppError.link(let failure) {
                switch Self.afterTLS(.link(failure), socketExists: socketThere) {
                case .socket: return try fallBackToSocket(line, timeout)
                case .fail(let error): throw error
                }
            }
        }
    }

    /// The socket after a refused TLS connect. A pair exists here, so a socket
    /// that is refused too is "not running" (never "unpaired").
    private func fallBackToSocket(_ line: String, _ timeout: TimeInterval) throws -> String {
        do {
            return try socketExchange(line, timeout)
        } catch is SpanDACConnectRefused {
            throw SourceAppError.notRunning
        }
    }

    static func exchangeOverTLS(_ record: SpanDACPairRecord, _ endpoint: (host: String, port: UInt16),
                                _ line: String, _ timeout: TimeInterval) throws -> String {
        var transport = SpanDACTLSTransport(record: record)
        transport.fixedEndpoint = endpoint
        transport.reportsRefusedConnect = true
        return try transport.exchange(line, timeout: timeout)
    }

    /// Every usable pair in `store`, or why none can be used, from ONE read
    /// of the file (a check and a second read could disagree, and the second
    /// failing would read as no pair). A missing file is no pair; a file
    /// that cannot be used, or that holds any damaged record, fails closed:
    /// a damaged pair is never read as no pair and routed to the socket.
    static func pairs(in store: SpanDACPairedStore) -> Result<[SpanDACPairRecord], SpanDACLinkFailure> {
        switch store.read() {
        case .failure(let error): return .failure(.pairingsUnavailable(error.message))
        case .success(let contents):
            guard contents.damaged == 0 else { return .failure(.pairingsUnavailable(damagedPairSentence)) }
            return .success(contents.pairs)
        }
    }

    // MARK: - Live

    /// Whether this process is a test run: `XCTestConfigurationFilePath` is
    /// set, or XCTest is loaded (the repo's own rule, `AppleScriptBackend`,
    /// because the variable depends on which runner set the environment).
    static var isUnderXCTest: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    /// The router for the live path; under XCTest one that says "not running"
    /// without building the live one, so nothing is read or connected.
    static func guarded(underTest: Bool = isUnderXCTest,
                        make: () -> MacSpanDACRouting = { MacSpanDACLink.live }) -> MacSpanDACRouting {
        underTest ? RefusingMacSpanDACRouter() : make()
    }

    /// The real files, the real socket and the real port.
    static var live: MacSpanDACLink {
        MacSpanDACLink(
            loadPairs: { pairs(in: pairedStore) },
            socketExists: { FileManager.default.fileExists(atPath: SourceAppStationSearch.socketPath) },
            listening: { tcpAccepts(host: host, port: pairedPort, timeout: probeTimeout) },
            socketExchange: { line, timeout in
                try SourceAppStationSearch.sendOverUnixPath(SourceAppStationSearch.socketPath, line: line,
                                                            timeout: timeout, reportsRefusedConnect: true)
            })
    }

    // MARK: - Presence

    /// SpanDAC on this Mac is there: its socket file exists, or a loopback
    /// connect to 47321 is accepted (nothing is sent). Replaces the four
    /// `fileExists(socketPath)` checks. False inside the test process, with
    /// nothing checked or connected.
    static func present() -> Bool {
        guard !isUnderXCTest else { return false }
        return present(socketExists: { FileManager.default.fileExists(atPath: SourceAppStationSearch.socketPath) },
                       listening: { tcpAccepts(host: host, port: pairedPort, timeout: probeTimeout) })
    }

    static func present(socketExists: () -> Bool, listening: () -> Bool) -> Bool {
        socketExists() || listening()
    }

    /// Whether a TCP connect to `host:port` (numeric IPv4) is accepted within
    /// `timeout`. Non-blocking connect, then poll; closed at once, nothing sent.
    static func tcpAccepts(host: String, port: UInt16, timeout: TimeInterval) -> Bool {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return false }

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return false }

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var pollFD = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return false }
            let ready = poll(&pollFD, 1, Int32(max(1, (remaining * 1000).rounded(.up))))
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { return false }
            break
        }
        var soError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length) == 0 else { return false }
        return soError == 0
    }
}

extension SpanDACLinkFailure {
    /// What a person reads when the failure is the link to SpanDAC on THIS
    /// Mac. The iPhone/iPad sentences (`sentence`) are unchanged.
    var macSentence: String {
        switch self {
        case .notPaired: return "SpanDAC on this Mac needs pairing; press Enter on its row in the Output tab"
        case .refused: return "SpanDAC on this Mac no longer knows MusicTUI; pair again from the Output tab"
        case .unsafeCipher: return "SpanDAC on this Mac negotiated an unsafe cipher; update SpanDAC"
        case .pairingsUnavailable(let why): return why
        case .asleep:
            return "Something on this Mac answered SpanDAC's port without finishing a secure connection; "
                + "nothing was sent. Quit and reopen SpanDAC"
        case .noAnswer: return "SpanDAC did not answer in time"
        case .forgotten: return "SpanDAC on this Mac was forgotten while the request was open"
        case .notFound: return "SpanDAC is not running"
        case .localNetworkDenied: return sentence
        }
    }
}
