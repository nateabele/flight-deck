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
/// relayed both ways once allowed. Refusals are logged by method and path; nothing else is.
public final class AgentLoginProxy: @unchecked Sendable {
    public let socketPath: String
    let rules: AgentProxyRules
    let port: UInt16
    let tls: Bool
    private let lock = NSLock()
    private var listener: Int32 = -1
    private var refused: [String] = []
    static let log = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "AgentLoginProxy")

    public convenience init(socketPath: String, rules: AgentProxyRules) {
        self.init(socketPath: socketPath, rules: rules, port: 443, tls: true)
    }

    /// Tests only: a plain-TCP upstream on `port`.
    init(socketPath: String, rules: AgentProxyRules, port: UInt16, tls: Bool) {
        self.socketPath = socketPath; self.rules = rules; self.port = port; self.tls = tls
    }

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
        lock.lock(); listener = fd; lock.unlock()
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { if errno == EINTR { continue }; return }
                var one: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                Thread.detachNewThread { self.serve(client) }
            }
        }
    }

    public func stop() {
        lock.lock()
        let fd = listener
        listener = -1
        lock.unlock()
        if fd >= 0 { shutdown(fd, SHUT_RDWR); close(fd) }
        unlink(socketPath)
    }

    private func refuse(_ client: Int32, _ line: String) {
        lock.lock(); refused.append(line); lock.unlock()
        Self.log.notice("fd-proxy refused \(line, privacy: .public)")
        Self.reply(client, status: "403 Forbidden", body: "fd-proxy: path not allowed\n")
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

    private func serve(_ client: Int32) {
        defer { close(client) }
        // The head, and whatever of the body came with it.
        var buffer = [UInt8](repeating: 0, count: 65536)
        var received = Data()
        var headEnd: Range<Data.Index>?
        while headEnd == nil {
            let n = read(client, &buffer, buffer.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return }
            received.append(contentsOf: buffer[0..<n])
            headEnd = received.range(of: Data("\r\n\r\n".utf8))
            if headEnd == nil, received.count > AgentProxyRules.headLimit { return refuse(client, "(a request head over 64 KiB)") }
        }
        let head = received[received.startIndex..<headEnd!.upperBound]
        var rest = Data(received[headEnd!.upperBound...])
        guard let request = AgentProxyRules.Request.parse(Data(head)) else {
            let words = String(decoding: head.prefix(200), as: UTF8.self).split(separator: " ", maxSplits: 2)
            return refuse(client, "\(AgentProxyRules.printable(String(words.first ?? "?"))) (a malformed request)")
        }
        let decision = rules.decide(request)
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
            case .failed, .cancelled: state.set(); ready.signal()
            case .waiting: state.set(); ready.signal()
            default: break
            }
        }
        connection.start(queue: queue)
        guard ready.wait(timeout: .now() + 30) == .success, !state.isSet else {
            connection.cancel()
            Self.log.error("the login proxy could not reach \(self.rules.upstream, privacy: .public)")
            return Self.reply(client, status: "502 Bad Gateway", body: "fd-proxy: upstream unreachable\n")
        }
        connection.send(content: upstreamHead, completion: .contentProcessed { _ in })

        // The body, exactly as framed: anything after it on this connection is never sent.
        func send(_ data: Data) { if !data.isEmpty { connection.send(content: data, completion: .contentProcessed { _ in }) } }
        switch request.body {
        case .length(var remaining):
            let first = rest.prefix(remaining)
            send(Data(first)); remaining -= first.count
            while remaining > 0 {
                let n = read(client, &buffer, min(buffer.count, remaining))
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { connection.cancel(); return }
                send(Data(buffer[0..<n])); remaining -= n
            }
            rest = Data()
        case .chunked:
            var reader = AgentProxyRules.ChunkReader()
            var finished = false
            func take(_ bytes: Data) -> Bool {
                var count = 0
                loop: for byte in bytes {
                    count += 1
                    switch reader.feed(byte) {
                    case .more: continue
                    case .done: finished = true; break loop
                    case .invalid: return false
                    }
                }
                send(Data(bytes.prefix(count)))
                return true
            }
            guard take(rest) else { connection.cancel(); return Self.reply(client, status: "400 Bad Request", body: "fd-proxy: bad body\n") }
            while !finished {
                let n = read(client, &buffer, buffer.count)
                if n < 0, errno == EINTR { continue }
                guard n > 0, take(Data(buffer[0..<n])) else { connection.cancel(); return }
            }
            rest = Data()
        }
        if upgrade {
            // Review H-1: the upstream's answer first. Only a 101 opens the tunnel; any other
            // answer is returned and the connection closes, the agent's later bytes never read.
            var answer = Data()
            while answer.range(of: Data("\r\n\r\n".utf8)) == nil {
                guard answer.count <= AgentProxyRules.headLimit, let chunk = Self.receive(connection, timeout: 120), !chunk.isEmpty else {
                    if !answer.isEmpty { _ = Self.writeAll(client, answer) }
                    connection.cancel(); return
                }
                answer.append(chunk)
            }
            guard Self.writeAll(client, answer) else { connection.cancel(); return }
            let status = String(decoding: answer.prefix(16), as: UTF8.self).split(separator: " ").dropFirst().first
            guard status == "101" else {
                Self.pumpToClient(connection, client)
                connection.cancel()
                return
            }
            // Upgraded (a WebSocket): from here the bytes are frames, relayed as they come.
            Thread.detachNewThread {
                var buffer = [UInt8](repeating: 0, count: 65536)
                while true {
                    let n = read(client, &buffer, buffer.count)
                    if n < 0, errno == EINTR { continue }
                    if n <= 0 { break }
                    connection.send(content: Data(buffer[0..<n]), completion: .contentProcessed { _ in })
                }
                connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
            }
        }
        // Upstream → the agent, until the upstream closes.
        Self.pumpToClient(connection, client)
        connection.cancel()
    }

    /// The upstream's bytes to the agent until the upstream closes or the agent does.
    static func pumpToClient(_ connection: NWConnection, _ client: Int32) {
        let finished = DispatchSemaphore(value: 0)
        func pump() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
                if let data, !data.isEmpty, !writeAll(client, data) { finished.signal(); return }
                if complete || error != nil { finished.signal() } else { pump() }
            }
        }
        pump()
        finished.wait()
    }

    /// One read from the upstream, waiting at most `timeout` seconds; nil when it closed, failed or
    /// said nothing for that long.
    static func receive(_ connection: NWConnection, timeout: TimeInterval) -> Data? {
        let done = DispatchSemaphore(value: 0)
        let box = Box()
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
            box.set(error == nil ? (data ?? (complete ? Data() : nil)) : nil)
            done.signal()
        }
        return done.wait(timeout: .now() + timeout) == .success ? box.value : nil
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
