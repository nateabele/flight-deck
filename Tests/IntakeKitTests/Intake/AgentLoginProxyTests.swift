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

    // MARK: - Review H-2: bounded connections, memory and time

    private func limitedProxy(_ sock: String, upstreamPort: UInt16) throws -> AgentLoginProxy {
        let rules = try AgentProxyRules(AgentProxyPlan(upstream: "localhost", token: "DECOY-TOKEN", allowedPaths: ["ANY ^/v1/messages$"]))
        let p = AgentLoginProxy(socketPath: folder.appendingPathComponent(sock).path, rules: rules, port: upstreamPort, tls: false,
                                limits: .init(connections: 16, headDeadline: 1, idle: 3, upstreamIdle: 30))
        try p.start()
        return p
    }

    private func connectUnix(_ path: String) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in for (i, b) in path.utf8.enumerated() { raw[i] = b } }
        let ok = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        if ok != 0 { close(fd); return -1 }
        return fd
    }

    /// The reviewer's first load: many connections each streaming a large body to an upstream
    /// that accepts and never reads. Measured as this process's footprint and threads (the proxy
    /// runs in it, as it does in the helper): bounded by the connection cap and backpressure.
    /// The threads counted are those the test did not start: its 64 clients and its sampler are
    /// left out, because how many of them are alive at a sample depends on how busy the Mac is (up
    /// to all 64: +65 and +81 in loaded runs, with the proxy at its cap of 16), not on the proxy.
    func testManyLargeBodiesToAStalledUpstreamStayBounded() throws {
        Self.raiseFileLimit()
        let hole = try XCTUnwrap(BlackHole())
        defer { hole.stop() }
        let p = try limitedProxy("b.sock", upstreamPort: hole.port)
        defer { p.stop() }
        let own = OwnThreads()
        let before = (Self.footprint(), Self.threads(notStartedBy: own))
        let body = 32 * 1024 * 1024
        let chunk = [UInt8](repeating: 0, count: 1 << 20)
        let group = DispatchGroup()
        let busy = Counter()
        // The peak while the load runs, sampled every 100 ms.
        let peak = Peak()
        let sampling = Flag()
        own.start {
            while !sampling.isSet { peak.see(footprint: Self.footprint(), threads: Self.threads(notStartedBy: own)); usleep(100_000) }
        }
        for _ in 0..<64 {
            group.enter()
            own.start { [self] in
                defer { group.leave() }
                let fd = connectUnix(p.socketPath)
                guard fd >= 0 else { return }
                defer { close(fd) }
                var timeout = timeval(tv_sec: 2, tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                _ = "POST /v1/messages HTTP/1.1\r\nContent-Length: \(body)\r\n\r\n".withCString { write(fd, $0, strlen($0)) }
                var sent = 0
                while sent < body {
                    let n = chunk.withUnsafeBytes { write(fd, $0.baseAddress, min($0.count, body - sent)) }
                    if n <= 0 { break }
                    sent += n
                }
                if sent >= body { busy.add() }
            }
        }
        _ = group.wait(timeout: .now() + 60)
        sampling.set()
        let during = peak.value
        print("FD-MEASURE H-2 large bodies: footprint \(before.0 / 1_048_576) -> \(during.0 / 1_048_576) MiB, threads \(before.1) -> \(during.1), bodies fully sent \(busy.value)")
        XCTAssertLessThan(during.0 - before.0, 200 * 1_048_576, "the proxy buffers no body it can't pass on")
        XCTAssertLessThan(during.1 - before.1, 40, "threads stay bounded")
        XCTAssertLessThanOrEqual(hole.accepted, 16, "at most the cap reaches the upstream at once")
    }

    /// The reviewer's second load: thousands of connections that never send a head. Over the
    /// cap they are turned away at once; under it they close at the head deadline.
    func testThousandsOfIdleConnectionsAreTurnedAwayOrClosedAtTheHeadDeadline() throws {
        Self.raiseFileLimit()
        let p = try limitedProxy("i.sock", upstreamPort: upstream.port)
        defer { p.stop() }
        let before = Self.threads()
        var fds: [Int32] = []
        for _ in 0..<3000 { let fd = connectUnix(p.socketPath); if fd >= 0 { fds.append(fd) } }
        defer { fds.forEach { close($0) } }
        usleep(300_000)
        let during = Self.threads()
        print("FD-MEASURE H-2 idle connections: \(fds.count) open, threads \(before) -> \(during)")
        XCTAssertLessThan(during - before, 40, "no thread per idle connection")
        usleep(1_800_000)
        var closed = 0
        var turnedAway = 0
        for fd in fds {
            var flags = fcntl(fd, F_GETFL); flags |= O_NONBLOCK; _ = fcntl(fd, F_SETFL, flags)
            var buffer = [UInt8](repeating: 0, count: 64)
            let n = read(fd, &buffer, buffer.count)
            if n == 0 { closed += 1 } else if n > 0, String(decoding: buffer[0..<n], as: UTF8.self).hasPrefix("HTTP/1.1 503") { turnedAway += 1 }
        }
        print("FD-MEASURE H-2 idle connections: \(turnedAway) answered 503, \(closed) closed at the head deadline")
        XCTAssertGreaterThanOrEqual(turnedAway, fds.count - 16, "over the cap: refused at once")
        XCTAssertGreaterThan(fds.count, 2000)
        XCTAssertEqual(closed + turnedAway, fds.count, "every one turned away or closed after the head deadline")
        XCTAssertEqual(upstream.connections, 0)
    }

    /// Slowloris: a head trickled in a byte at a time is closed at the deadline, not per read.
    func testAHeadTrickledInSlowlyIsClosedAtTheDeadline() throws {
        let p = try limitedProxy("s.sock", upstreamPort: upstream.port)
        defer { p.stop() }
        let fd = connectUnix(p.socketPath)
        defer { close(fd) }
        let started = Date()
        var closedAt: TimeInterval?
        for byte in "POST /v1/messages HTTP/1.1\r\nX: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".utf8 {
            var b = byte
            if write(fd, &b, 1) <= 0 { closedAt = Date().timeIntervalSince(started); break }
            usleep(200_000)
        }
        if closedAt == nil { closedAt = Date().timeIntervalSince(started) }
        XCTAssertLessThan(try XCTUnwrap(closedAt), 3, "closed at the 1 s head deadline")
        XCTAssertEqual(upstream.connections, 0)
    }

    /// A body over the cap is refused with a 413 before any of it goes upstream.
    func testABodyOverTheCapIsRefusedBeforeItGoesUpstream() throws {
        let p = try limitedProxy("o.sock", upstreamPort: upstream.port)
        defer { p.stop() }
        let answer = try send(p, "POST /v1/messages HTTP/1.1\r\nContent-Length: \(AgentProxyRules.bodyLimit + 1)\r\n\r\nxx")
        XCTAssertTrue(answer.hasPrefix("HTTP/1.1 413"), answer)
        XCTAssertEqual(upstream.connections, 0)
        XCTAssertEqual(AgentProxyRules.bodyLimit, 32 * 1024 * 1024)
    }

    static func raiseFileLimit() {
        var limit = rlimit()
        getrlimit(RLIMIT_NOFILE, &limit)
        limit.rlim_cur = min(limit.rlim_max, 12_000)
        setrlimit(RLIMIT_NOFILE, &limit)
    }

    static func threads() -> Int {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return -1 }
        for i in 0..<Int(count) { mach_port_deallocate(mach_task_self_, list[i]) }
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        return Int(count)
    }

    /// This process's threads, less those `own` started that are still alive.
    private static func threads(notStartedBy own: OwnThreads) -> Int {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return -1 }
        var others = 0
        for i in 0..<Int(count) {
            var info = thread_identifier_info_data_t()
            var size = mach_msg_type_number_t(MemoryLayout<thread_identifier_info_data_t>.size / MemoryLayout<natural_t>.size)
            let kr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { thread_info(list[i], thread_flavor_t(THREAD_IDENTIFIER_INFO), $0, &size) }
            }
            if kr != KERN_SUCCESS || !own.contains(info.thread_id) { others += 1 }
            mach_port_deallocate(mach_task_self_, list[i])
        }
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        return others
    }

    static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
        return kr == KERN_SUCCESS ? Int(info.phys_footprint) : -1
    }

    /// Review H-5, the reviewer's case: a request smuggled behind a trailer with a bare LF never
    /// reaches the upstream (400); a chunked body with trailers still passes, its trailers dropped.
    func testASmuggledRequestBehindATrailerNeverReachesTheUpstream() throws {
        let p = try proxy(["ANY ^/v1/responses$"])
        defer { p.stop() }
        let smuggled = try send(p, "POST /v1/responses HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n"
                                + "0\r\nX-T: a\n\nPOST /backend-api/wham/tasks HTTP/1.1\nHost: evil.example\nContent-Length: 0\n\r\n\r\n")
        XCTAssertTrue(smuggled.hasPrefix("HTTP/1.1 400"), smuggled)
        XCTAssertFalse(upstream.received.joined().contains("wham") || upstream.received.joined().contains("evil"), upstream.received.joined())

        let normal = try send(p, "POST /v1/responses HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWiki\r\n0\r\nX-T: a\r\n\r\n")
        XCTAssertTrue(normal.hasPrefix("HTTP/1.1 200"), normal)
        let forwarded = try XCTUnwrap(upstream.received.last)
        XCTAssertTrue(forwarded.hasSuffix("\r\n\r\n4\r\nWiki\r\n0\r\n\r\n"), forwarded)
        XCTAssertFalse(forwarded.contains("X-T"), "trailers are not forwarded")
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
        let p = AgentLoginProxy(socketPath: folder.appendingPathComponent("q.sock").path, rules: rules, port: closedLoopbackPort(), tls: false)
        try p.start()
        defer { p.stop() }
        XCTAssertTrue(try send(p, "GET /a HTTP/1.1\r\n\r\n").hasPrefix("HTTP/1.1 502"))
    }
    // MARK: - Stream I: the local model

    private func localProxy(port: UInt16) throws -> AgentLoginProxy {
        var local = try AgentLocalUpstream.parse("http://localhost:\(port)/v1")
        local.models = ["llama3.2:latest"]
        let rules = try AgentProxyRules(AgentProxyPlan(upstream: local.host, token: nil, allowedPaths: local.allowedPaths, local: local))
        // The public init: the port and plain HTTP come from the plan's local upstream.
        let proxy = AgentLoginProxy(socketPath: folder.appendingPathComponent("l.sock").path, rules: rules)
        try proxy.start()
        return proxy
    }

    /// Decision 5: a streamed answer reaches the agent as it is made, not when it ends.
    func testALocalStreamedAnswerIsPassedOnAsItArrives() throws {
        let streaming = try XCTUnwrap(Streaming(gap: 2))
        defer { streaming.stop() }
        let p = try localProxy(port: streaming.port)
        defer { p.stop() }
        let fd = connectUnix(p.socketPath)
        defer { close(fd) }
        let body = #"{"model":"llama3.2:latest","stream":true}"#
        let request = "POST /v1/chat/completions HTTP/1.1\r\nHost: fd-proxy:8080\r\nAuthorization: Bearer DECOY\r\nCookie: c=DECOY\r\n"
            + "Content-Length: \(body.utf8.count)\r\n\r\n" + body
        let start = Date()
        _ = request.withCString { write(fd, $0, strlen($0)) }
        var seen = Data(), firstAt: TimeInterval?
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            seen.append(contentsOf: buffer[0..<n])
            if firstAt == nil, String(decoding: seen, as: UTF8.self).contains("FIRST-TOKEN") { firstAt = Date().timeIntervalSince(start) }
        }
        let total = Date().timeIntervalSince(start)
        let text = String(decoding: seen, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 200"), text)
        XCTAssertTrue(text.contains("FIRST-TOKEN") && text.contains("LAST-TOKEN") && text.hasSuffix("0\r\n\r\n"), text)
        let first = try XCTUnwrap(firstAt)
        XCTAssertLessThan(first, 1.0, "the first chunk came through before the upstream finished")
        XCTAssertGreaterThan(total, 1.9, "the upstream paused \(2) s between its chunks")
        let got = try XCTUnwrap(streaming.request)
        XCTAssertTrue(got.hasPrefix("POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1:\(streaming.port)\r\n"), got)
        XCTAssertFalse(got.contains("DECOY") || got.lowercased().contains("authorization") || got.lowercased().contains("cookie"), got)
        XCTAssertTrue(got.hasSuffix(body), got)
    }

    func testALocalPullIsRefusedAndNeverReachesTheModel() throws {
        let p = try localProxy(port: upstream.port)
        defer { p.stop() }
        for request in ["POST /api/pull HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}", "GET /api/tags HTTP/1.1\r\n\r\n",
                        "POST /v1/../api/pull HTTP/1.1\r\nContent-Length: 0\r\n\r\n", "POST /v1/embeddings HTTP/1.1\r\nContent-Length: 0\r\n\r\n"] {
            XCTAssertTrue(try send(p, request).hasPrefix("HTTP/1.1 403"), request)
        }
        XCTAssertEqual(upstream.connections, 0)
        XCTAssertEqual(p.refusals, ["POST /api/pull", "GET /api/tags", "POST /api/pull", "POST /v1/embeddings"])
    }

    /// Decision 8: a local model that is down fails the request with a reason naming its URL.
    func testALocalModelThatIsDownIsA502NamingItsURL() throws {
        let down = closedLoopbackPort()
        let p = try localProxy(port: down)
        defer { p.stop() }
        let body = #"{"model":"llama3.2:latest"}"#
        let answer = try send(p, "POST /v1/chat/completions HTTP/1.1\r\nContent-Length: \(body.utf8.count)\r\n\r\n" + body)
        XCTAssertTrue(answer.hasPrefix("HTTP/1.1 502"), answer)
        XCTAssertTrue(answer.hasSuffix("fd-proxy: the local model at http://localhost:\(down)/v1 is not answering\n"), answer)
    }

    /// Review I, L-4 end to end: a chat body naming an unconfigured model gets a 400 and never
    /// reaches the model; a configured one goes upstream whole, a chunked one re-framed by length.
    func testALocalChatBodyNamingAnUnconfiguredModelIsA400() throws {
        var local = try AgentLocalUpstream.parse("http://localhost:\(upstream.port)/v1")
        local.models = ["llama3.2:latest"]
        let rules = try AgentProxyRules(AgentProxyPlan(upstream: local.host, token: nil, allowedPaths: local.allowedPaths, local: local))
        let p = AgentLoginProxy(socketPath: folder.appendingPathComponent("m.sock").path, rules: rules)
        try p.start()
        defer { p.stop() }
        let big = #"{"model":"qwen3.6:35b"}"#
        let refused = try send(p, "POST /v1/chat/completions HTTP/1.1\r\nContent-Length: \(big.utf8.count)\r\n\r\n" + big)
        XCTAssertTrue(refused.hasPrefix("HTTP/1.1 400"), refused)
        XCTAssertEqual(upstream.connections, 0)
        XCTAssertEqual(p.refusals.last, "POST /v1/chat/completions (model qwen3.6:35b not configured)")
        let ok = #"{"model":"llama3.2:latest","stream":true}"#
        let half = ok.utf8.count / 2
        let chunked = String(half, radix: 16) + "\r\n" + String(ok.prefix(half)) + "\r\n" + String(ok.utf8.count - half, radix: 16) + "\r\n"
            + String(ok.dropFirst(half)) + "\r\n0\r\n\r\n"
        XCTAssertTrue(try send(p, "POST /v1/chat/completions HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n" + chunked).hasPrefix("HTTP/1.1 200"))
        let got = try XCTUnwrap(upstream.received.first)
        XCTAssertTrue(got.contains("\r\nContent-Length: \(ok.utf8.count)\r\n") && !got.lowercased().contains("transfer-encoding"), got)
        XCTAssertTrue(got.hasSuffix("\r\n\r\n" + ok), got)
    }

    /// Re-review I, 2: at most two local bodies are read and checked at once, so sixteen
    /// concurrent 32 MiB bodies stay far below sixteen bodies' worth of memory.
    func testConcurrentLocalBodiesAreCheckedTwoAtATime() throws {
        Self.raiseFileLimit()
        let sink = try XCTUnwrap(Sink())
        defer { sink.stop() }
        var local = try AgentLocalUpstream.parse("http://localhost:\(sink.port)/v1")
        local.models = ["m"]
        let rules = try AgentProxyRules(AgentProxyPlan(upstream: local.host, token: nil, allowedPaths: local.allowedPaths, local: local))
        let p = AgentLoginProxy(socketPath: folder.appendingPathComponent("c.sock").path, rules: rules)
        try p.start()
        defer { p.stop() }
        var body = Data(#"{"model":"m","x":["#.utf8)
        while body.count < AgentProxyRules.bodyLimit - 8 { body.append(contentsOf: Array("1.5,".utf8)) }
        body.removeLast(); body.append(contentsOf: Array("]}".utf8))
        let request = Data("POST /v1/chat/completions HTTP/1.1\r\nContent-Length: \(body.count)\r\n\r\n".utf8) + body
        let before = Self.footprint()
        let peak = Peak(), sampling = Flag(), group = DispatchGroup(), answered = Counter()
        Thread.detachNewThread { while !sampling.isSet { peak.see(footprint: Self.footprint(), threads: 0); usleep(50_000) } }
        for _ in 0..<16 {
            group.enter()
            Thread.detachNewThread { [self] in
                defer { group.leave() }
                let fd = connectUnix(p.socketPath)
                defer { close(fd) }
                _ = AgentLoginProxy.writeAll(fd, request)
                var buffer = [UInt8](repeating: 0, count: 64)
                if read(fd, &buffer, 64) > 0, String(decoding: buffer.prefix(12), as: UTF8.self) == "HTTP/1.1 200" { answered.add() }
            }
        }
        _ = group.wait(timeout: .now() + 240)
        sampling.set()
        let grew = (peak.value.0 - before) / 1_048_576
        print("FD-MEASURE re-review I-2: 16 x 32 MiB local bodies, footprint \(before / 1_048_576) -> \(peak.value.0 / 1_048_576) MiB (+\(grew)), answered \(answered.value)")
        XCTAssertEqual(answered.value, 16)
        XCTAssertLessThan(grew, 16 * 32 / 2, "far below sixteen bodies held at once")
    }

    /// Re-review I, 3: once a request is read, the proxy reads nothing more from that client, so
    /// bytes an agent pushes after it are dropped at once rather than wait in a relay.
    func testAfterARequestTheClientsFurtherBytesAreRefused() throws {
        let hold = try XCTUnwrap(HoldingListener())
        defer { hold.stop() }
        var local = try AgentLocalUpstream.parse("http://localhost:\(hold.port)/v1")
        local.models = ["m"]
        let rules = try AgentProxyRules(AgentProxyPlan(upstream: local.host, token: nil, allowedPaths: local.allowedPaths, local: local))
        let p = AgentLoginProxy(loopbackRules: rules)
        var pair: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        var one: Int32 = 1
        setsockopt(pair[1], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        defer { close(pair[1]) }
        p.serve(connection: pair[0])
        let body = #"{"model":"m"}"#
        XCTAssertTrue(AgentLoginProxy.writeAll(pair[1], Data("POST /v1/chat/completions HTTP/1.1\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8)))
        usleep(500_000)
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(pair[1], SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let junk = [UInt8](repeating: 0x78, count: 65536)
        let start = Date()
        var failure: Int32 = 0
        for _ in 0..<64 {
            let n = write(pair[1], junk, junk.count)
            if n < 0 { failure = errno; break }
        }
        // Darwin discards what arrives after SHUT_RD on a unix socket (measured: 4 MiB accepted at
        // once); a stalled read side made the same writes wait out SO_SNDTIMEO (EAGAIN, 10 s).
        XCTAssertTrue(failure == 0 || failure == EPIPE, "never left waiting (errno \(failure))")
        XCTAssertLessThan(Date().timeIntervalSince(start), 1, "4 MiB after the request go at once, holding nothing")
    }

    /// Review I, L-3: the loopback listener serves only a request addressed to it by its own
    /// address and port (no DNS-rebound name, no `localhost` from another client).
    func testTheLoopbackListenerRequiresItsOwnHost() throws {
        var local = try AgentLocalUpstream.parse("http://127.0.0.1:\(upstream.port)/v1")
        local.models = ["m"]
        let rules = try AgentProxyRules(AgentProxyPlan(upstream: local.host, token: nil, allowedPaths: local.allowedPaths, local: local))
        let p = AgentLoginProxy(loopbackRules: rules)
        let port = try p.startLoopback()
        defer { p.stop() }
        func get(_ host: String) -> String {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            defer { close(fd) }
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET); addr.sin_port = port.bigEndian; addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            _ = "GET /v1/models HTTP/1.1\r\nHost: \(host)\r\n\r\n".withCString { write(fd, $0, strlen($0)) }
            var answer = Data(), buffer = [UInt8](repeating: 0, count: 4096)
            while true { let n = read(fd, &buffer, buffer.count); if n <= 0 { break }; answer.append(contentsOf: buffer[0..<n]) }
            return String(decoding: answer, as: UTF8.self)
        }
        for host in ["evil.example:\(port)", "localhost:\(port)", "127.0.0.1", "127.0.0.1:1", "127.0.0.1:\(port)\r\nHost: evil.example"] {
            XCTAssertTrue(get(host).hasPrefix("HTTP/1.1 403"), host)
        }
        XCTAssertEqual(upstream.connections, 0)
        XCTAssertTrue(get("127.0.0.1:\(port)").hasPrefix("HTTP/1.1 200"))
    }

    /// The sandbox's way in: the same proxy on one ephemeral loopback port.
    func testTheProxyCanListenOnOneEphemeralLoopbackPort() throws {
        let local = try AgentLocalUpstream.parse("http://127.0.0.1:\(upstream.port)/v1")
        let rules = try AgentProxyRules(AgentProxyPlan(upstream: local.host, token: nil, allowedPaths: local.allowedPaths, local: local))
        let p = AgentLoginProxy(loopbackRules: rules)
        let port = try p.startLoopback()
        defer { p.stop() }
        XCTAssertGreaterThan(port, 1023)
        XCTAssertNotEqual(port, upstream.port)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        XCTAssertEqual(withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }, 0)
        _ = "GET /v1/models HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nCookie: DECOY\r\n\r\n".withCString { write(fd, $0, strlen($0)) }
        var answer = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while true { let n = read(fd, &buffer, buffer.count); if n <= 0 { break }; answer.append(contentsOf: buffer[0..<n]) }
        XCTAssertTrue(String(decoding: answer, as: UTF8.self).hasPrefix("HTTP/1.1 200"))
        XCTAssertTrue(try XCTUnwrap(upstream.received.first).hasPrefix("GET /v1/models HTTP/1.1\r\nHost: 127.0.0.1:\(upstream.port)\r\n"))
        XCTAssertFalse(try XCTUnwrap(upstream.received.first).contains("DECOY"))
    }
}

/// A local model's stand-in: reads one request, answers with a chunked SSE stream whose two
/// chunks are `gap` seconds apart, and records the request.
private final class Streaming: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var got: String?
    var request: String? { lock.lock(); defer { lock.unlock() }; return got }

    init?(gap: UInt32) {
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
        Thread.detachNewThread { [self] in
            let c = accept(sock, nil, nil)
            guard c >= 0 else { return }
            var timeout = timeval(tv_sec: 1, tv_usec: 0)
            setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = read(c, &buffer, buffer.count)
                if n <= 0 { break }
                data.append(contentsOf: buffer[0..<n])
                if let end = data.range(of: Data("\r\n\r\n".utf8)), data.count - end.upperBound >= 15 { break }
            }
            lock.lock(); got = String(decoding: data, as: UTF8.self); lock.unlock()
            func put(_ s: String) { _ = s.withCString { write(c, $0, strlen($0)) } }
            put("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
            let first = "data: {\"choices\":[{\"delta\":{\"content\":\"FIRST-TOKEN\"}}]}\n\n"
            put(String(first.utf8.count, radix: 16) + "\r\n" + first + "\r\n")
            sleep(gap)
            let last = "data: {\"choices\":[{\"delta\":{\"content\":\"LAST-TOKEN\"}}]}\n\ndata: [DONE]\n\n"
            put(String(last.utf8.count, radix: 16) + "\r\n" + last + "\r\n0\r\n\r\n")
            close(c)
        }
    }

    func stop() { shutdown(fd, SHUT_RDWR); close(fd) }
}

/// An upstream that reads each request's head and its Content-Length body, keeps none of it,
/// and answers 200: what a model does with a big body, without the test holding it.
private final class Sink: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    init?() {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(sock, 64) == 0 else { close(sock); return nil }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) } }
        port = UInt16(bigEndian: addr.sin_port)
        fd = sock
        Thread.detachNewThread {
            while true {
                let c = accept(sock, nil, nil)
                guard c >= 0 else { return }
                Thread.detachNewThread {
                    defer { close(c) }
                    var head = Data(), buffer = [UInt8](repeating: 0, count: 65536), left = -1
                    while left != 0 {
                        let n = read(c, &buffer, buffer.count)
                        if n <= 0 { return }
                        if left < 0 {
                            head.append(contentsOf: buffer[0..<n])
                            guard let end = head.range(of: Data("\r\n\r\n".utf8)) else { continue }
                            let text = String(decoding: head[..<end.lowerBound], as: UTF8.self)
                            let length = text.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                                .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
                            left = length - (head.count - end.upperBound)
                            head = Data()
                        } else {
                            left -= n
                        }
                    }
                    _ = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok".withCString { write(c, $0, strlen($0)) }
                }
            }
        }
    }
    func stop() { shutdown(fd, SHUT_RDWR); close(fd) }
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

/// An upstream that accepts and never reads: what a slow vendor looks like to a flood.
private final class BlackHole: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var held: [Int32] = []
    var accepted: Int { lock.lock(); defer { lock.unlock() }; return held.count }

    init?() {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(sock, 256) == 0 else { close(sock); return nil }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) } }
        port = UInt16(bigEndian: addr.sin_port)
        fd = sock
        Thread.detachNewThread { [self] in
            while true {
                let c = accept(sock, nil, nil)
                guard c >= 0 else { return }
                lock.lock(); held.append(c); lock.unlock()
            }
        }
    }

    func stop() {
        shutdown(fd, SHUT_RDWR); close(fd)
        lock.lock(); held.forEach { close($0) }; held = []; lock.unlock()
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

private final class Peak: @unchecked Sendable {
    private let lock = NSLock()
    private var f = 0, t = 0
    func see(footprint: Int, threads: Int) { lock.lock(); f = max(f, footprint); t = max(t, threads); lock.unlock() }
    var value: (Int, Int) { lock.lock(); defer { lock.unlock() }; return (f, t) }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    func set() { lock.lock(); on = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return on }
}

/// The threads a test starts for its own load, by kernel thread id. The id is taken by the
/// starting thread as soon as the thread exists, not by the new thread once it runs: on a loaded
/// Mac a thread can exist a long while before it runs, and would be counted as the proxy's.
private final class OwnThreads: @unchecked Sendable {
    private let lock = NSLock()
    private var ids = Set<UInt64>()

    private final class Body {
        let run: () -> Void
        init(_ run: @escaping () -> Void) { self.run = run }
    }

    func start(_ body: @escaping () -> Void) {
        var thread: pthread_t?
        let context = Unmanaged.passRetained(Body(body)).toOpaque()
        let made = pthread_create(&thread, nil, { context in
            Unmanaged<Body>.fromOpaque(context).takeRetainedValue().run()
            return nil
        }, context)
        guard made == 0, let thread else { Unmanaged<Body>.fromOpaque(context).release(); return }
        var id: UInt64 = 0
        pthread_threadid_np(thread, &id)
        lock.lock(); ids.insert(id); lock.unlock()
        pthread_detach(thread)
    }

    func contains(_ id: UInt64) -> Bool { lock.lock(); defer { lock.unlock() }; return ids.contains(id) }
}
