import Darwin
import Foundation
import Network
import os

/// The micro-VM turn's login proxy (planning v2 wave 2, stream H), in the Flight Deck process
/// that runs the VM. It serves one unix socket (0600), which Containerization relays into the
/// guest over vsock: the VM's only way out. Each connection carries one request, checked by
/// `AgentProxyRules` (F's nginx rules); an allowed one goes to the one upstream host over TLS
/// (Network.framework, the system's trust) with the real token set there, and its body is
/// forwarded exactly as framed, never a request pipelined after it. A WebSocket upgrade is
/// relayed both ways only on a planned path and after the upstream's 101 (review H-1). It holds
/// at most `Limits.connections` connections, waits for each send before the next read, and closes
/// a head that takes over 10 s or a side silent too long (review H-2). Refusals are logged by
/// method and path; nothing else is.
///
/// Stream I: with a local upstream in its rules (the user's model on this Mac's loopback) it
/// speaks plain HTTP, or TLS if the base URL says https, to that port, and it may instead listen on
/// one ephemeral loopback port (`startLoopback`, the sandbox's way in) or be handed connections
/// (`serve(connection:)`, Docker's relay). Responses are passed on as they arrive, never buffered.
public final class AgentLoginProxy: @unchecked Sendable {
    public let socketPath: String
    let rules: AgentProxyRules
    let port: UInt16
    let tls: Bool
    private let lock = NSLock()
    private var listener: Int32 = -1
    private var refused: [String] = []
    private var refusedCount = 0
    private var active = 0
    static let log = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "AgentLoginProxy")

    /// A hosted API over TLS on 443; a local upstream (stream I) on its own port, plain or TLS as its base URL says.
    public convenience init(socketPath: String, rules: AgentProxyRules) {
        self.init(socketPath: socketPath, rules: rules, port: rules.local?.port ?? 443, tls: rules.local?.tls ?? true)
    }

    /// Stream I: a proxy with no socket file, for `startLoopback` or `serve(connection:)`.
    public convenience init(loopbackRules rules: AgentProxyRules) {
        self.init(socketPath: "", rules: rules)
    }

    /// Review H-2: what one turn's proxy may hold at once, and for how long.
    struct Limits: Sendable {
        /// Connections served at once; more are answered 503 and closed.
        var connections = 16
        /// Seconds for a request head to arrive in full (slowloris).
        var headDeadline: TimeInterval = 10
        /// Seconds the agent's side may be silent once a request is under way.
        var idle: TimeInterval = 120
        /// Seconds the upstream may be silent (nginx's `proxy_read_timeout 3600s`, as F). It also
        /// covers a local model that is still loading (stream I: a cold `qwen3-coder:32k`, measured,
        /// is far inside it), so the local upstream needs no limit of its own.
        var upstreamIdle: TimeInterval = 3600
    }
    let limits: Limits

    /// Tests only: a plain-TCP upstream on `port`.
    init(socketPath: String, rules: AgentProxyRules, port: UInt16, tls: Bool, limits: Limits = Limits()) {
        self.socketPath = socketPath; self.rules = rules; self.port = port; self.tls = tls; self.limits = limits
    }

    var activeConnections: Int { lock.lock(); defer { lock.unlock() }; return active }
    /// Review I, L-3: on the loopback listener, the one `Host` a request may carry (its own
    /// address and port), so no other local client or rebound name is served.
    private var requiredHost: String?
    /// Re-review I, 2: local bodies are read whole to be checked, two at a time at most, so a
    /// turn's sixteen connections hold at most two bodies (each within the 32 MiB cap) at once.
    private let bodyChecks = DispatchSemaphore(value: 2)

    /// Each refusal so far, `<method> <path>`.
    public var refusals: [String] { lock.lock(); defer { lock.unlock() }; return refused }

    public enum ProxyError: Error, Equatable { case socket(Int32), pathTooLong }

    public func start() throws(ProxyError) {
        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw .socket(errno) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { close(fd); throw .pathTooLong }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in for (i, b) in bytes.enumerated() { raw[i] = b } }
        // 0600 from the start: the socket node is made under this umask, never briefly open.
        let old = umask(0o177)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        umask(old)
        guard bound == 0, listen(fd, 64) == 0 else { let e = errno; close(fd); throw .socket(e) }
        acceptLoop(fd)
    }

    /// Stream I, the sandbox's way in: listens on 127.0.0.1 at a port the system picks, and
    /// returns it. The turn's profile allows that one loopback port and no other.
    public func startLoopback() throws(ProxyError) -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw .socket(errno) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 64) == 0 else { let e = errno; close(fd); throw .socket(e) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        let port = UInt16(bigEndian: address.sin_port)
        requiredHost = "127.0.0.1:\(port)"
        acceptLoop(fd)
        return port
    }

    private func acceptLoop(_ fd: Int32) {
        lock.lock(); listener = fd; lock.unlock()
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { if errno == EINTR || errno == ECONNABORTED || errno == EMFILE { continue }; return }
                serve(connection: client)
            }
        }
    }

    /// One connection, already accepted (or a relay's end of a socket pair: Docker, stream I):
    /// served on its own thread, and closed when done.
    public func serve(connection client: Int32) {
        var one: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        // Review H-2: a fixed number of connections at once, each on its own thread (at most
        // two with a tunnel); over the cap, answered 503 here and closed, no thread made.
        lock.lock()
        let admitted = active < limits.connections
        if admitted { active += 1 }
        lock.unlock()
        guard admitted else {
            Self.reply(client, status: "503 Service Unavailable", body: "fd-proxy: too many connections\n")
            close(client)
            return
        }
        Thread.detachNewThread {
            self.serve(client)
            self.lock.lock(); self.active -= 1; self.lock.unlock()
        }
    }

    public func stop() {
        lock.lock()
        let fd = listener
        listener = -1
        lock.unlock()
        if fd >= 0 { shutdown(fd, SHUT_RDWR); close(fd) }
        if !socketPath.isEmpty { unlink(socketPath) }
    }

    /// Logs a refusal: the first 64 one by one, then one line per 1,000 (review H-2: a flood of
    /// refusals is not a flood of log lines). The list keeps the first 256 for tests and teardown.
    private func refuse(_ client: Int32, _ line: String, status: String = "403 Forbidden", body: String = "fd-proxy: path not allowed\n") {
        lock.lock()
        refusedCount += 1
        let n = refusedCount
        if refused.count < 256 { refused.append(line) }
        lock.unlock()
        if n <= 64 { Self.log.notice("fd-proxy refused \(line, privacy: .public)") }
        else if n % 1000 == 0 { Self.log.notice("fd-proxy refused \(n, privacy: .public) requests this turn") }
        Self.reply(client, status: status, body: body)
    }

    static func reply(_ client: Int32, status: String, body: String) {
        let text = "HTTP/1.1 \(status)\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        _ = writeAll(client, Data(text.utf8))
    }

    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
    }

    static func setReadTimeout(_ fd: Int32, _ seconds: TimeInterval) {
        let whole = max(0, seconds)
        var timeout = timeval(tv_sec: Int(whole), tv_usec: Int32((whole - Double(Int(whole))) * 1_000_000))
        if timeout.tv_sec == 0 && timeout.tv_usec == 0 { timeout.tv_usec = 1000 }
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Sends `data` upstream and waits until Network.framework has taken it (review H-2:
    /// backpressure, so the proxy never holds more than one read of the agent's body).
    static func sendWaiting(_ connection: NWConnection, _ data: Data?, final: Bool = false, timeout: TimeInterval) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let failed = Flag()
        connection.send(content: data, contentContext: final ? .finalMessage : .defaultMessage, isComplete: final,
                        completion: .contentProcessed { error in if error != nil { failed.set() }; done.signal() })
        return done.wait(timeout: .now() + timeout) == .success && !failed.isSet
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        // The head, within the head deadline as a whole (a trickled head is closed, not timed per read).
        var buffer = [UInt8](repeating: 0, count: 65536)
        var received = Data()
        var headEnd: Range<Data.Index>?
        let deadline = Date().addingTimeInterval(limits.headDeadline)
        while headEnd == nil {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { return }
            Self.setReadTimeout(client, left)
            let n = read(client, &buffer, buffer.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return }
            received.append(contentsOf: buffer[0..<n])
            headEnd = received.range(of: Data("\r\n\r\n".utf8))
            if headEnd == nil, received.count > AgentProxyRules.headLimit { return refuse(client, "(a request head over 64 KiB)") }
        }
        Self.setReadTimeout(client, limits.idle)
        let head = received[received.startIndex..<headEnd!.upperBound]
        let rest = Data(received[headEnd!.upperBound...])
        guard let request = AgentProxyRules.Request.parse(Data(head)) else {
            let text = String(decoding: head.prefix(4096), as: UTF8.self)
            let words = text.split(separator: " ", maxSplits: 2)
            let method = AgentProxyRules.printable(String(words.first ?? "?"))
            if let length = text.components(separatedBy: "\r\n").first(where: { $0.lowercased().hasPrefix("content-length:") })
                .flatMap({ Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) }), length > AgentProxyRules.bodyLimit {
                return refuse(client, "\(method) (a body over \(AgentProxyRules.bodyLimit / 1_048_576) MiB)", status: "413 Content Too Large",
                              body: "fd-proxy: request body too large\n")
            }
            return refuse(client, "\(method) (a malformed request)")
        }
        if let requiredHost, request.header("host") != requiredHost || request.headers.filter({ $0.name.lowercased() == "host" }).count != 1 {
            return refuse(client, "\(request.method) \(AgentProxyRules.printable(request.target.split(separator: "?").first.map(String.init) ?? "")) (Host \(AgentProxyRules.printable(request.header("host") ?? "none")))")
        }
        var decision = rules.decide(request)
        // Review I, L-4: a local chat body is read whole (within the cap) and must name a
        // configured model before anything goes upstream; it is then sent by length.
        var localBody: Data?
        var checking = false
        defer { if checking { bodyChecks.signal() } }
        if rules.local != nil, request.method == "POST", case .forward = decision {
            guard bodyChecks.wait(timeout: .now() + limits.idle) == .success else {
                return Self.reply(client, status: "503 Service Unavailable", body: "fd-proxy: busy checking other requests\n")
            }
            checking = true
            guard let body = readWhole(client, request.body, rest) else {
                return Self.reply(client, status: "400 Bad Request", body: "fd-proxy: bad body\n")
            }
            if let why = rules.localBodyRefusal(body) {
                let path = AgentProxyRules.normalise(String(request.target.split(separator: "?").first ?? "")) ?? "?"
                return refuse(client, "\(request.method) \(AgentProxyRules.printable(path)) (\(why))", status: "400 Bad Request", body: "fd-proxy: \(why)\n")
            }
            localBody = body
            decision = rules.decide(request, bodyLength: body.count)
        }
        guard case .forward(let upstreamHead, let upgrade) = decision else {
            if case .refuse(let line) = decision { refuse(client, line) }
            return
        }

        let connection = NWConnection(host: NWEndpoint.Host(rules.upstream), port: NWEndpoint.Port(rawValue: port)!,
                                      using: tls ? .tls : .tcp)
        let queue = DispatchQueue(label: "dev.flightdeck.agent-proxy.upstream")
        let ready = DispatchSemaphore(value: 0)
        let state = Flag()
        connection.stateUpdateHandler = { s in
            switch s {
            case .ready: ready.signal()
            case .failed, .cancelled, .waiting: state.set(); ready.signal()
            default: break
            }
        }
        connection.start(queue: queue)
        defer { connection.cancel() }
        guard ready.wait(timeout: .now() + 30) == .success, !state.isSet else {
            if let local = rules.local {
                Self.log.error("the login proxy could not reach the local model at \(local.url, privacy: .public)")
                return Self.reply(client, status: "502 Bad Gateway", body: "fd-proxy: the local model at \(local.url) is not answering\n")
            }
            Self.log.error("the login proxy could not reach \(self.rules.upstream, privacy: .public)")
            return Self.reply(client, status: "502 Bad Gateway", body: "fd-proxy: upstream unreachable\n")
        }
        let idle = limits.idle
        guard Self.sendWaiting(connection, upstreamHead, timeout: idle) else { return }

        // The body, exactly as framed, one read at a time with backpressure; anything after it on
        // this connection is never sent. A local chat body was read whole above.
        if let body = localBody {
            localBody = nil
            guard body.isEmpty || Self.sendWaiting(connection, body, timeout: idle) else { return }
            bodyChecks.signal(); checking = false
        } else {
        switch request.body {
        case .length(var remaining):
            let first = rest.prefix(remaining)
            if !first.isEmpty { guard Self.sendWaiting(connection, Data(first), timeout: idle) else { return } }
            remaining -= first.count
            while remaining > 0 {
                let n = read(client, &buffer, min(buffer.count, remaining))
                if n < 0, errno == EINTR { continue }
                guard n > 0, Self.sendWaiting(connection, Data(buffer[0..<n]), timeout: idle) else { return }
                remaining -= n
            }
        case .chunked:
            var reader = AgentProxyRules.ChunkReader()
            var finished = false
            // Review H-5: only chunk bytes go upstream; trailers are withheld and the body ends
            // with the proxy's own CRLF after the last-chunk line. Bad framing is a 400.
            enum Taken { case sent, invalid, failed }
            func take(_ bytes: Data) -> Taken {
                var out = Data()
                loop: for byte in bytes {
                    switch reader.feed(byte) {
                    case .more: out.append(byte)
                    case .withheld: continue
                    case .done: finished = true; out.append(contentsOf: [0x0d, 0x0a]); break loop
                    case .invalid: return .invalid
                    }
                }
                return out.isEmpty || Self.sendWaiting(connection, out, timeout: idle) ? .sent : .failed
            }
            var taken = take(rest)
            while taken == .sent, !finished {
                let n = read(client, &buffer, buffer.count)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { return }
                taken = take(Data(buffer[0..<n]))
            }
            switch taken {
            case .invalid: return Self.reply(client, status: "400 Bad Request", body: "fd-proxy: bad body\n")
            case .failed: return
            case .sent: break
            }
        }
        }
        // Re-review I, 3: a local request is read; whatever else the client sends is read and
        // dropped until the connection ends, so a relay's writes for it never wait (Darwin's
        // SHUT_RD alone leaves a writer already blocked on a full unix socket blocked: measured).
        // The drain is woken and joined before the descriptor closes.
        if rules.local != nil, !upgrade {
            let drained = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                var sink = [UInt8](repeating: 0, count: 65536)
                while true {
                    let n = read(client, &sink, sink.count)
                    if n < 0, errno == EINTR || errno == EAGAIN { continue }
                    if n <= 0 { break }
                }
                drained.signal()
            }
            pumpToClient(connection, client)
            shutdown(client, SHUT_RD)
            drained.wait()
            return
        }
        if upgrade {
            // Review H-1: the upstream's answer first. Only a 101 opens the tunnel; any other
            // answer is returned and the connection closes, the agent's later bytes never read.
            var answer = Data()
            while answer.range(of: Data("\r\n\r\n".utf8)) == nil {
                guard answer.count <= AgentProxyRules.headLimit, let chunk = Self.receive(connection, timeout: limits.upstreamIdle), !chunk.isEmpty else {
                    if !answer.isEmpty { _ = Self.writeAll(client, answer) }
                    return
                }
                answer.append(chunk)
            }
            guard Self.writeAll(client, answer) else { return }
            let status = String(decoding: answer.prefix(16), as: UTF8.self).split(separator: " ").dropFirst().first
            guard status == "101" else { return pumpToClient(connection, client) }
            // Upgraded (a WebSocket): from here the bytes are frames, relayed as they come, each
            // waited for. A silent agent side ends the tunnel after `idle`.
            Thread.detachNewThread {
                var buffer = [UInt8](repeating: 0, count: 65536)
                while true {
                    let n = read(client, &buffer, buffer.count)
                    if n < 0, errno == EINTR { continue }
                    if n <= 0 || !Self.sendWaiting(connection, Data(buffer[0..<n]), timeout: idle) { break }
                }
                _ = Self.sendWaiting(connection, nil, final: true, timeout: 5)
                shutdown(client, SHUT_RDWR)
            }
        }
        // Upstream → the agent, until the upstream closes or is silent for `upstreamIdle`.
        pumpToClient(connection, client)
    }

    /// A request body read whole, its chunks' framing removed; nil when it is malformed, cut
    /// short, or over the cap.
    private func readWhole(_ client: Int32, _ framing: AgentProxyRules.Body, _ rest: Data) -> Data? {
        var buffer = [UInt8](repeating: 0, count: 65536)
        switch framing {
        case .length(let length):
            // Exactly its length, reserved once: a growing buffer would briefly hold twice the body.
            var body = Data(capacity: length)
            body.append(rest.prefix(length))
            while body.count < length {
                let n = read(client, &buffer, min(buffer.count, length - body.count))
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { return nil }
                body.append(contentsOf: buffer[0..<n])
            }
            return body
        case .chunked:
            var reader = AgentProxyRules.ChunkReader()
            var body = Data()
            var pending = rest
            while true {
                for byte in pending {
                    let data = reader.atData
                    switch reader.feed(byte) {
                    case .more: if data { body.append(byte) }
                    case .withheld: continue
                    case .done: return body
                    case .invalid: return nil
                    }
                }
                let n = read(client, &buffer, buffer.count)
                if n < 0, errno == EINTR { pending = Data(); continue }
                guard n > 0 else { return nil }
                pending = Data(buffer[0..<n])
            }
        }
    }

    /// The upstream's bytes to the agent until the upstream closes, fails, or is silent for
    /// `upstreamIdle`; a blocked agent blocks the next read (backpressure the other way).
    private func pumpToClient(_ connection: NWConnection, _ client: Int32) {
        while let data = Self.receive(connection, timeout: limits.upstreamIdle), !data.isEmpty {
            guard Self.writeAll(client, data) else { return }
        }
    }

    /// One read from the upstream, waiting at most `timeout` seconds; nil when it failed or said
    /// nothing for that long, empty when it closed.
    static func receive(_ connection: NWConnection, timeout: TimeInterval) -> Data? {
        let done = DispatchSemaphore(value: 0)
        let box = Box()
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
            if error == nil { box.set(data ?? (complete ? Data() : nil)) }
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success else { return nil }
        return box.value
    }

    final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Data?
        func set(_ data: Data?) { lock.lock(); stored = data; lock.unlock() }
        var value: Data? { lock.lock(); defer { lock.unlock() }; return stored }
    }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.lock(); value = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }
}
