import Darwin
import XCTest
@testable import IntakeKit

/// `AgentStdioRelay` (stream I, Docker's way to the local model), without Docker: a scripted
/// Perl process stands in for the sidecar and speaks the frames, so each review I finding on the
/// Mac side is driven directly; the real relay script runs under the Mac's own Perl.
final class AgentStdioRelayTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("fdr-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func proxy(port: UInt16) throws -> AgentLoginProxy {
        var local = try AgentLocalUpstream.parse("http://127.0.0.1:\(port)/v1")
        local.models = ["m"]
        return AgentLoginProxy(loopbackRules: try AgentProxyRules(AgentProxyPlan(upstream: local.host, token: nil, allowedPaths: local.allowedPaths, local: local)))
    }

    /// A fake sidecar: prints the ready line, then runs `script` (Perl with `frame(type, id, payload)`),
    /// while every frame the Mac sends back is logged to `log` as `type id length`.
    private func fake(_ script: String, log: URL) -> [String] {
        let program = #"""
            use strict; use warnings; $| = 1; binmode STDIN; binmode STDOUT;
            my $log = shift;
            sub frame { my ($t, $i, $p) = @_; $p = '' unless defined $p; print pack('CNN', $t, $i, length $p) . $p }
            if (my $pid = fork) { } else {
              open my $l, '>', $log or die; select((select($l), $| = 1)[0]);
              my $in = '';
              while (sysread(STDIN, $in, 65536, length $in)) {
                while (length($in) >= 9) { my ($t, $i, $n) = unpack('CNN', $in); last if length($in) < 9 + $n; substr($in, 0, 9 + $n, ''); print $l "$t $i $n\n" }
              }
              exit 0;
            }
            print "FDRELAY1\n";
            """# + script + "\nsleep 600;\n"
        return ["-e", program, log.path]
    }

    private func frames(_ log: URL) -> [(type: Int, id: Int, length: Int)] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { line in
            let f = line.split(separator: " ").compactMap { Int($0) }
            return f.count == 3 ? (f[0], f[1], f[2]) : nil
        }
    }

    /// Review I, M-1: over the proxy's connection limit an `open` is refused with an end frame
    /// at once, never given a socket pair, a thread or a 503 to relay.
    func testOpensBeyondTheProxysLimitAreRefusedWithoutASocketPair() throws {
        let hold = try XCTUnwrap(HoldingListener())
        defer { hold.stop() }
        let p = try proxy(port: hold.port)
        let relay = AgentStdioRelay(proxy: p)
        let log = folder.appendingPathComponent("frames")
        try relay.start(docker: "/usr/bin/perl", arguments: fake("frame(1, $_) for 1..200;", log: log), environment: [:])
        defer { relay.stop() }
        let deadline = Date().addingTimeInterval(5)
        while frames(log).filter({ $0.type == 3 }).count < 184, Date() < deadline { usleep(50_000) }
        let seen = frames(log)
        XCTAssertGreaterThanOrEqual(seen.filter { $0.type == 3 }.count, 184, "every open over the limit is ended")
        XCTAssertEqual(seen.filter { $0.type == 2 }.count, 0, "no 503 is relayed: the refused ones never reached the proxy")
        XCTAssertLessThanOrEqual(relay.liveStreams, 16)
        XCTAssertLessThanOrEqual(p.activeConnections, 16)
    }

    /// Review I hardening: an `open` for an id already used (or not above the last) is ignored.
    func testADuplicateOrOldOpenIsIgnored() throws {
        let hold = try XCTUnwrap(HoldingListener())
        defer { hold.stop() }
        let p = try proxy(port: hold.port)
        let relay = AgentStdioRelay(proxy: p)
        try relay.start(docker: "/usr/bin/perl", arguments: fake("frame(1, 5); frame(1, 5); frame(1, 3); frame(1, 5);", log: folder.appendingPathComponent("f")),
                        environment: [:])
        defer { relay.stop() }
        usleep(800_000)
        XCTAssertEqual(relay.liveStreams, 1)
        XCTAssertEqual(p.activeConnections, 1, "one connection reached the proxy, not four")
    }

    /// Review I, M-1: bytes the proxy doesn't read yet (here: a request waiting for one of the
    /// two body-check slots, both held by bodies that never finish) are held back, not queued:
    /// the relay's backlog stays near 1 MiB, and a stream stalled past its limit is cut.
    func testUnreadBytesAreHeldBackAndAStalledStreamIsCut() throws {
        let hold = try XCTUnwrap(HoldingListener())
        defer { hold.stop() }
        let p = try proxy(port: hold.port)
        let relay = AgentStdioRelay(proxy: p)
        relay.stallLimit = 2
        let log = folder.appendingPathComponent("frames")
        let body = #"{"model":"m"}"#
        let script = """
            frame(1, 1); frame(2, 1, "POST /v1/chat/completions HTTP/1.1\\r\\nContent-Length: 1000\\r\\n\\r\\n{");
            frame(1, 2); frame(2, 2, "POST /v1/chat/completions HTTP/1.1\\r\\nContent-Length: 1000\\r\\n\\r\\n{");
            select(undef, undef, undef, 0.5);
            frame(1, 3);
            frame(2, 3, "POST /v1/chat/completions HTTP/1.1\\r\\nContent-Length: \(body.utf8.count)\\r\\n\\r\\n" . '\(body)');
            my $mib = 'x' x 1048576; frame(2, 3, $mib) for 1..40;
            frame(1, 4);
            """
        try relay.start(docker: "/usr/bin/perl", arguments: fake(script, log: log), environment: [:])
        defer { relay.stop() }
        let deadline = Date().addingTimeInterval(15)
        while !frames(log).contains(where: { $0.type == 3 && $0.id == 3 }), Date() < deadline { usleep(100_000) }
        XCTAssertTrue(frames(log).contains { $0.type == 3 && $0.id == 3 }, "the stalled stream was cut")
        XCTAssertLessThanOrEqual(relay.peakBacklog, 2 * 1_048_576, "at most about 1 MiB held for the proxy")
        while !relay.hasStream(4), Date() < deadline { usleep(100_000) }
        XCTAssertTrue(relay.hasStream(4), "the relay goes on after the cut")
    }

    /// Review I hardening, the real relay script under the Mac's Perl: connections that come and
    /// go leave no warning (it closed a socket before reading its descriptor), and bytes cross.
    func testTheRealRelayScriptCarriesBytesAndWarnsNothing() throws {
        let port = closedLoopbackPort()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", AgentStdioRelay.script]
        process.environment = ["FD_RELAY_ADDR": "127.0.0.1", "FD_RELAY_PORT": "\(port)"]
        let toRelay = Pipe(), fromRelay = Pipe(), errors = Pipe()
        process.standardInput = toRelay; process.standardOutput = fromRelay; process.standardError = errors
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let out = fromRelay.fileHandleForReading
        XCTAssertEqual(out.readData(ofLength: 9), Data("FDRELAY1\n".utf8))
        for _ in 0..<20 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET); addr.sin_port = port.bigEndian; addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            XCTAssertEqual(withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }, 0)
            _ = "hi".withCString { write(fd, $0, 2) }
            close(fd)
        }
        // Each connection: open, data "hi", end. Then the Mac's end for each, so the relay drops them.
        var got = Data()
        while got.count < 20 * (9 + 9 + 2 + 9) { got.append(out.availableData) }
        for id in 1...20 {
            var frame = Data([3]); withUnsafeBytes(of: UInt32(id).bigEndian) { frame.append(contentsOf: $0) }; frame.append(contentsOf: [0, 0, 0, 0])
            toRelay.fileHandleForWriting.write(frame)
        }
        usleep(500_000)
        try toRelay.fileHandleForWriting.close()
        process.waitUntilExit()
        let stderr = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(stderr, "", "no warnings")
        XCTAssertTrue(String(decoding: got, as: UTF8.self).components(separatedBy: "hi").count - 1 == 20, "every connection's bytes crossed")
    }
}

/// A loopback listener that accepts and holds each connection open, reading nothing: a model
/// that is loading.
final class HoldingListener: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var held: [Int32] = []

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
        lock.lock(); for c in held { close(c) }; held = []; lock.unlock()
    }
}
