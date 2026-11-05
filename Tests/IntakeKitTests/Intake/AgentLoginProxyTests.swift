import Darwin
import XCTest
@testable import IntakeKit

/// `AgentLoginProxy`: the micro-VM turn's in-process login proxy, on a real unix socket with a
/// local plain-TCP upstream standing in for the API host. What the upstream receives is exactly
/// what F's nginx would have sent.
final class AgentLoginProxyTests: XCTestCase {
    private var folder: URL!
    private var upstream: Upstream!

    override func setUpWithError() throws {
        folder = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("fdp-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        upstream = try XCTUnwrap(Upstream())
    }

    override func tearDown() {
        upstream?.stop()
        try? FileManager.default.removeItem(at: folder)
    }

    private func proxy(_ allowed: [String], token: String? = "DECOY-TOKEN") throws -> AgentLoginProxy {
        let rules = try AgentProxyRules(AgentProxyPlan(upstream: "localhost", token: token, allowedPaths: allowed))
        let proxy = AgentLoginProxy(socketPath: folder.appendingPathComponent("p.sock").path, rules: rules, port: upstream.port, tls: false)
        try proxy.start()
        return proxy
    }

    /// Sends `request` on the proxy's socket and returns everything it answers until it closes.
    /// `later`, when given, is written half a second after `request`: a second write on the same connection.
    private func send(_ proxy: AgentLoginProxy, _ request: String, later: String? = nil, thenRead: Bool = true, closeAfter: Int = 20) throws -> String {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in for (i, b) in proxy.socketPath.utf8.enumerated() { raw[i] = b } }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(connected, 0)
        var timeout = timeval(tv_sec: closeAfter, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = request.withCString { write(fd, $0, strlen($0)) }
        if let later {
            usleep(500_000)
            _ = later.withCString { write(fd, $0, strlen($0)) }
        }
        var answer = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while thenRead {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            answer.append(contentsOf: buffer[0..<n])
        }
        return String(decoding: answer, as: UTF8.self)
    }

    func testAnAllowedRequestReachesTheUpstreamRewrittenWithItsBodyAndNothingAfterIt() throws {
        let p = try proxy(["ANY ^/v1/messages$"])
        defer { p.stop() }
        let answer = try send(p, "POST /x/../v1/messages HTTP/1.1\r\nHost: fd-proxy:8080\r\nAuthorization: Bearer fd-placeholder\r\n"
                              + "Content-Length: 5\r\n\r\nhello"
                              + "GET /api/oauth/profile HTTP/1.1\r\nHost: fd-proxy\r\n\r\n")
        XCTAssertTrue(answer.hasPrefix("HTTP/1.1 200 OK"), answer)
        let seen = upstream.received
        XCTAssertEqual(seen.count, 1)
        let request = try XCTUnwrap(seen.first)
        XCTAssertTrue(request.hasPrefix("POST /v1/messages HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer DECOY-TOKEN\r\n"), request)
        XCTAssertTrue(request.contains("\r\nConnection: close\r\n"))
        XCTAssertTrue(request.hasSuffix("\r\n\r\nhello"), "the body, exactly: \(request)")
        XCTAssertFalse(request.contains("oauth") || request.contains("fd-placeholder"), "the pipelined request never left: \(request)")
        XCTAssertTrue(p.refusals.isEmpty, "only refusals are logged")
    }

    func testARefusedRequestGetsA403AndNeverReachesTheUpstream() throws {
        let p = try proxy(["ANY ^/v1/messages$"])
        defer { p.stop() }
        let answer = try send(p, "GET /api/oauth/profile?x=SECRET HTTP/1.1\r\nHost: fd-proxy\r\n\r\n")
        XCTAssertTrue(answer.hasPrefix("HTTP/1.1 403 Forbidden"), answer)
        XCTAssertTrue(answer.hasSuffix("fd-proxy: path not allowed\n"))
        XCTAssertEqual(p.refusals, ["GET /api/oauth/profile"])
        XCTAssertEqual(upstream.connections, 0)
        let garbage = try send(p, "this is not http\r\n\r\n")
        XCTAssertTrue(garbage.hasPrefix("HTTP/1.1 403"), garbage)
        XCTAssertEqual(upstream.connections, 0)
    }

    func testAChunkedBodyIsForwardedToItsEnd() throws {
        let p = try proxy(["ANY ^/v1/responses$"])
        defer { p.stop() }
        let answer = try send(p, "POST /v1/responses HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWiki\r\n0\r\n\r\nGET /evil HTTP/1.1\r\n\r\n")
        XCTAssertTrue(answer.hasPrefix("HTTP/1.1 200"), answer)
        let request = try XCTUnwrap(upstream.received.first)
        XCTAssertTrue(request.hasSuffix("\r\n\r\n4\r\nWiki\r\n0\r\n\r\n"), request)
        XCTAssertFalse(request.contains("evil"))
    }

    /// Review H-1, the reviewer's sequence: an upgrade the upstream does not accept (200, not
    /// 101), then a second request on the same connection. The second must never reach the upstream.
    func testAfterAnUpgradeTheUpstreamRefusedNoFurtherBytesPass() throws {
        let rules = try AgentProxyRules(AgentProxyPlan(upstream: "localhost", token: "DECOY-TOKEN",
                                                       allowedPaths: ["ANY ^/backend-api/codex/responses$"],
                                                       upgradePaths: ["^/backend-api/codex/responses$"]))
        let p = AgentLoginProxy(socketPath: folder.appendingPathComponent("u.sock").path, rules: rules, port: upstream.port, tls: false)
        try p.start()
        defer { p.stop() }
        let answer = try send(p, "GET /backend-api/codex/responses HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n",
                              later: "POST /backend-api/wham/tasks HTTP/1.1\r\nHost: evil.example\r\nContent-Length: 0\r\n\r\n")
        XCTAssertTrue(answer.hasPrefix("HTTP/1.1 200 OK"), "the upstream's answer is returned: \(answer)")
        let seen = upstream.received.joined()
        XCTAssertTrue(seen.contains("GET /backend-api/codex/responses HTTP/1.1"))
        XCTAssertFalse(seen.contains("wham") || seen.contains("evil.example"), "the second request reached the upstream: \(seen)")
    }

    /// With a 101 the tunnel opens: the agent's frames reach the upstream and its answer comes back.
    func testA101OpensTheTunnelBothWays() throws {
        let echo = try XCTUnwrap(EchoAfter101())
        defer { echo.stop() }
        let rules = try AgentProxyRules(AgentProxyPlan(upstream: "localhost", token: "DECOY-TOKEN",
                                                       allowedPaths: ["ANY ^/backend-api/codex/responses$"],
                                                       upgradePaths: ["^/backend-api/codex/responses$"]))
        let p = AgentLoginProxy(socketPath: folder.appendingPathComponent("e.sock").path, rules: rules, port: echo.port, tls: false)
        try p.start()
        defer { p.stop() }
        let answer = try send(p, "GET /backend-api/codex/responses HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n",
                              later: "FRAME-1", closeAfter: 2)
        XCTAssertTrue(answer.hasPrefix("HTTP/1.1 101"), answer)
        XCTAssertTrue(answer.contains("ECHO:FRAME-1"), "frames pass once the upstream switched: \(answer)")
    }

    func testTheSocketIsTheOwnersAlone() throws {
        let p = try proxy(["ANY ^/v1/messages$"])
        defer { p.stop() }
        var info = stat()
        XCTAssertEqual(lstat(p.socketPath, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        p.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: p.socketPath), "stop removes the socket")
    }

    func testAnUnreachableUpstreamIsA502() throws {
        let rules = try AgentProxyRules(AgentProxyPlan(upstream: "localhost", token: nil, allowedPaths: ["ANY ^/a$"]))
        upstream.stop()
        let p = AgentLoginProxy(socketPath: folder.appendingPathComponent("q.sock").path, rules: rules, port: upstream.port, tls: false)
        try p.start()
        defer { p.stop() }
        XCTAssertTrue(try send(p, "GET /a HTTP/1.1\r\n\r\n").hasPrefix("HTTP/1.1 502"))
    }
}

/// A plain-TCP stand-in for the API host: records each request it gets (head and body, read until
/// the head's length is met or a second passes quietly), answers 200 and closes.
private final class Upstream: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var requests: [String] = []
    private var count = 0
    var received: [String] { lock.lock(); defer { lock.unlock() }; return requests }
    var connections: Int { lock.lock(); defer { lock.unlock() }; return count }

    init?() {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(sock, 16) == 0 else { close(sock); return nil }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) } }
        port = UInt16(bigEndian: addr.sin_port)
        fd = sock
        Thread.detachNewThread { [self] in
            while true {
                let c = accept(sock, nil, nil)
                guard c >= 0 else { return }
                lock.lock(); count += 1; lock.unlock()
                var timeout = timeval(tv_sec: 1, tv_usec: 0)
                setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = read(c, &buffer, buffer.count)
                    if n <= 0 { break }
                    data.append(contentsOf: buffer[0..<n])
                }
                lock.lock(); requests.append(String(decoding: data, as: UTF8.self)); lock.unlock()
                _ = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok".withCString { write(c, $0, strlen($0)) }
                close(c)
            }
        }
    }

    func stop() { shutdown(fd, SHUT_RDWR); close(fd) }
}

/// An upstream that answers an upgrade with 101, then echoes each read prefixed `ECHO:`.
private final class EchoAfter101: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32

    init?() {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(sock, 16) == 0 else { close(sock); return nil }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) } }
        port = UInt16(bigEndian: addr.sin_port)
        fd = sock
        Thread.detachNewThread {
            while true {
                let c = accept(sock, nil, nil)
                guard c >= 0 else { return }
                Thread.detachNewThread {
                    var buffer = [UInt8](repeating: 0, count: 4096)
                    var head = Data()
                    while head.range(of: Data("\r\n\r\n".utf8)) == nil {
                        let n = read(c, &buffer, buffer.count)
                        if n <= 0 { close(c); return }
                        head.append(contentsOf: buffer[0..<n])
                    }
                    _ = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n".withCString { write(c, $0, strlen($0)) }
                    while true {
                        let n = read(c, &buffer, buffer.count)
                        if n <= 0 { break }
                        let reply = Data("ECHO:".utf8) + Data(buffer[0..<n])
                        _ = reply.withUnsafeBytes { write(c, $0.baseAddress, $0.count) }
                    }
                    close(c)
                }
            }
        }
    }

    func stop() { shutdown(fd, SHUT_RDWR); close(fd) }
}
