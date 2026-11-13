import Foundation
import XCTest
@testable import HostKit
#if canImport(Glibc)
import Glibc
#endif

/// A real HTTP server on 127.0.0.1, standing in for a cloud's metadata server, so the poller is
/// tested through the same socket client the hostd uses rather than only through the seam.
final class FakeIMDS: @unchecked Sendable {
    struct Request: Equatable { let method: String; let path: String; let headers: [String: String] }
    typealias Handler = @Sendable (Request) -> (status: Int, headers: [String: String], body: String)

    let port: UInt16
    private let fd: Int32
    private let handler: Handler
    private let lock = NSLock()
    private var _requests: [Request] = []
    var requests: [Request] { lock.lock(); defer { lock.unlock() }; return _requests }

    init(_ handler: @escaping Handler) throws {
        self.handler = handler
        let fd = socket(AF_INET, sockStream, 0)
        self.fd = fd
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        #if !canImport(Glibc)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 16) == 0 else { throw POSIXError(.EADDRINUSE) }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        port = UInt16(bigEndian: addr.sin_port)
        Thread.detachNewThread { [self] in serve() }
    }

    deinit { close(fd) }

    var client: LinkLocalMetadataClient { LinkLocalMetadataClient(host: "127.0.0.1", port: port, timeout: 2) }

    private func serve() {
        while true {
            let conn = accept(fd, nil, nil)
            guard conn >= 0 else { return }
            var raw: [UInt8] = []
            var buf = [UInt8](repeating: 0, count: 4096)
            while raw.firstRange(of: [13, 10, 13, 10]) == nil {
                let n = buf.withUnsafeMutableBytes { recv(conn, $0.baseAddress, $0.count, 0) }
                guard n > 0 else { break }
                raw.append(contentsOf: buf[0..<n])
            }
            let lines = String(decoding: raw, as: UTF8.self).components(separatedBy: "\r\n")
            let first = lines[0].split(separator: " ")
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            let request = Request(method: first.count > 0 ? String(first[0]) : "",
                                  path: first.count > 1 ? String(first[1]) : "", headers: headers)
            lock.lock(); _requests.append(request); lock.unlock()
            let (status, extra, body) = handler(request)
            var reply = "HTTP/1.1 \(status) X\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n"
            for (k, v) in extra { reply += "\(k): \(v)\r\n" }
            reply += "\r\n" + body
            let bytes = Array(reply.utf8)
            _ = bytes.withUnsafeBytes { send(conn, $0.baseAddress, $0.count, 0) }
            close(conn)
        }
    }
}

/// EC2's IMDSv2 as the poller meets it: a token first, every read refused 401 without it.
final class FakeEC2: @unchecked Sendable {
    private let lock = NSLock()
    private var _action: String?
    private var _token = "tok-1"
    var action: String? {
        get { lock.lock(); defer { lock.unlock() }; return _action }
        set { lock.lock(); _action = newValue; lock.unlock() }
    }
    /// Rotating it makes every token handed out before invalid, as an IMDS restart does.
    func rotateToken(_ next: String) { lock.lock(); _token = next; lock.unlock() }

    func handle(_ r: FakeIMDS.Request) -> (status: Int, headers: [String: String], body: String) {
        lock.lock(); defer { lock.unlock() }
        if r.method == "PUT", r.path == "/latest/api/token" {
            return r.headers["x-aws-ec2-metadata-token-ttl-seconds"] == nil ? (400, [:], "") : (200, [:], _token)
        }
        guard r.headers["x-aws-ec2-metadata-token"] == _token else { return (401, [:], "") }
        if r.path == "/latest/meta-data/spot/instance-action" {
            return _action.map { (200, [:], $0) } ?? (404, [:], "")
        }
        return (404, [:], "")
    }
}

final class NoticeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _changes: [HostInterruption?] = []
    var changes: [HostInterruption?] { lock.lock(); defer { lock.unlock() }; return _changes }
    func record(_ n: HostInterruption?) { lock.lock(); _changes.append(n); lock.unlock() }
}

/// A seam fake that answers by path, for the cases a socket adds nothing to.
final class ScriptedMetadata: MetadataFetching, @unchecked Sendable {
    var answers: [String: MetadataResponse] = [:]
    var calls: [String] = []
    func fetch(method: String, path: String, headers: [(String, String)]) -> MetadataResponse? {
        calls.append("\(method) \(path)")
        return answers["\(method) \(path)"]
    }
}

final class InterruptionPollerTests: XCTestCase {
    let action = #"{"action":"terminate","time":"2026-11-09T08:22:00Z"}"#

    func poller(_ fetch: MetadataFetching, _ log: NoticeLog, now: Date = Date(timeIntervalSince1970: 1_000)) -> InterruptionPoller {
        InterruptionPoller(fetch: fetch, now: { now }, onChange: { log.record($0) })
    }

    // MARK: EC2, through a real socket

    /// The whole EC2 path against an HTTP server: token, 404 while there is no notice, the
    /// notice the moment it appears (reported once, however many polls see it), and the token
    /// sent on every read.
    func testEC2NoticeThroughFakeIMDS() throws {
        let ec2 = FakeEC2()
        let imds = try FakeIMDS { ec2.handle($0) }
        let log = NoticeLog()
        let p = poller(imds.client, log)

        XCTAssertEqual(p.step(), InterruptionPoller.interval)
        XCTAssertEqual(p.cloud, .aws)
        XCTAssertEqual(log.changes, [])

        ec2.action = action
        p.step(); p.step()
        XCTAssertEqual(log.changes, [HostInterruption(action: "terminate", time: "2026-11-09T08:22:00Z", source: "aws")])

        let reads = imds.requests.filter { $0.path.hasPrefix("/latest/meta-data") }
        XCTAssertFalse(reads.isEmpty)
        XCTAssertTrue(reads.allSatisfy { $0.headers["x-aws-ec2-metadata-token"] == "tok-1" })
        // GCE was asked first, once, during detection, and never again.
        XCTAssertEqual(imds.requests.filter { $0.path.hasPrefix("/computeMetadata") }.count, 1)
        XCTAssertEqual(imds.requests.filter { $0.method == "PUT" }.count, 1)
    }

    /// A 401 mid-life (IMDS restarted and forgot the token) is answered by one fresh token and
    /// one retry, so the notice is not missed for a 6-hour token lifetime.
    func testEC2ExpiredTokenIsRefreshed() throws {
        let ec2 = FakeEC2()
        let imds = try FakeIMDS { ec2.handle($0) }
        let log = NoticeLog()
        let p = poller(imds.client, log)
        p.step()
        ec2.rotateToken("tok-2")
        ec2.action = action
        p.step()
        XCTAssertEqual(log.changes.count, 1)
        XCTAssertEqual(imds.requests.filter { $0.method == "PUT" }.count, 2)
    }

    /// EC2 withdraws a notice only for stop/hibernate rebalances, but if the 404 comes back the
    /// host must stop claiming it is being reclaimed.
    func testEC2NoticeThatGoesAwayIsCleared() throws {
        let ec2 = FakeEC2()
        let imds = try FakeIMDS { ec2.handle($0) }
        let log = NoticeLog()
        let p = poller(imds.client, log)
        ec2.action = action
        p.step()
        ec2.action = nil
        p.step()
        XCTAssertEqual(log.changes.count, 2)
        XCTAssertNil(log.changes[1] ?? nil)
    }

    // MARK: GCE

    func testGCPPreemptionThroughFakeIMDS() throws {
        let preempted = NoticeBox()
        let imds = try FakeIMDS { r in
            guard r.headers["metadata-flavor"] == "Google" else { return (403, [:], "") }
            if r.path == "/computeMetadata/v1/instance/preempted" {
                return (200, ["Metadata-Flavor": "Google"], preempted.value ? "TRUE" : "FALSE")
            }
            return (404, ["Metadata-Flavor": "Google"], "")
        }
        let log = NoticeLog()
        let seen = Date(timeIntervalSince1970: 1_000)
        let p = poller(imds.client, log, now: seen)
        p.step()
        XCTAssertEqual(p.cloud, .gcp)
        XCTAssertEqual(log.changes, [])
        preempted.value = true
        p.step(); p.step()
        XCTAssertEqual(log.changes, [HostInterruption(action: "preempt", time: "1970-01-01T00:17:10Z", source: "gcp")])
        XCTAssertEqual(imds.requests.first?.headers["host"], "metadata.google.internal")
        XCTAssertFalse(imds.requests.contains { $0.method == "PUT" }, "never asks a GCE server for an EC2 token")
    }

    // MARK: No cloud

    /// Nothing listening at all: three tries, `interval` apart, then silence for good.
    func testNoMetadataServerStopsQuietly() throws {
        // A port bound and released, so nothing listens: the connect is refused at once.
        let dead = LinkLocalMetadataClient(host: "127.0.0.1", port: closedLoopbackPort(), timeout: 0.5)
        let log = NoticeLog()
        let p = poller(dead, log)
        XCTAssertEqual(p.step(), InterruptionPoller.interval)
        XCTAssertEqual(p.step(), InterruptionPoller.interval)
        XCTAssertNil(p.step())
        XCTAssertEqual(p.phase, .stopped)
        XCTAssertNil(p.step())
        XCTAssertEqual(log.changes, [])
    }

    /// Something answers at the address but is neither cloud (no Google header, no token).
    func testAServerThatIsNeitherCloudStopsToo() {
        let fake = ScriptedMetadata()
        fake.answers["GET /computeMetadata/v1/instance/preempted"] = MetadataResponse(status: 200, body: "FALSE")
        fake.answers["PUT /latest/api/token"] = MetadataResponse(status: 404)
        let p = poller(fake, NoticeLog())
        for _ in 0..<InterruptionPoller.detectionAttempts { p.step() }
        XCTAssertEqual(p.phase, .stopped)
        let calls = fake.calls.count
        p.step()
        XCTAssertEqual(fake.calls.count, calls, "a stopped poller makes no requests")
    }

    /// A cloud found late (the network came up on the second try) is still found.
    func testDetectionRetriesBeforeGivingUp() {
        let fake = ScriptedMetadata()
        let p = poller(fake, NoticeLog())
        p.step()
        fake.answers["PUT /latest/api/token"] = MetadataResponse(status: 200, body: "tok")
        fake.answers["GET /latest/meta-data/spot/instance-action"] = MetadataResponse(status: 404)
        p.step()
        XCTAssertEqual(p.cloud, .aws)
    }

    /// Once on a cloud, a metadata server that stops answering is a blip: polling goes on and
    /// the notice already reported stands.
    func testUnansweredPollKeepsTheNotice() {
        let fake = ScriptedMetadata()
        fake.answers["PUT /latest/api/token"] = MetadataResponse(status: 200, body: "tok")
        fake.answers["GET /latest/meta-data/spot/instance-action"] = MetadataResponse(status: 200, body: action)
        let log = NoticeLog()
        let p = poller(fake, log)
        p.step()
        fake.answers = [:]
        XCTAssertEqual(p.step(), InterruptionPoller.interval)
        XCTAssertEqual(p.cloud, .aws)
        XCTAssertEqual(log.changes.count, 1)
    }

    func testUnreadableActionIsIgnored() {
        XCTAssertNil(InterruptionPoller.awsNotice("not json"))
        XCTAssertNil(InterruptionPoller.awsNotice(#"{"action":"terminate","time":"soon"}"#))
        XCTAssertEqual(InterruptionPoller.awsNotice(#"{"action":"stop","time":"2026-11-09T08:22:00Z"}"#)?.action, "stop")
    }

    /// `start()` runs on its own queue; the notice arrives without anyone calling `step()`.
    func testStartPollsOnItsOwnQueue() throws {
        let ec2 = FakeEC2()
        ec2.action = action
        let imds = try FakeIMDS { ec2.handle($0) }
        let got = expectation(description: "notice")
        let p = InterruptionPoller(fetch: imds.client, onChange: { if $0 != nil { got.fulfill() } })
        p.start()
        wait(for: [got], timeout: 5)
        p.stop()
    }

    // MARK: Client parsing

    func testParsesChunkedReplies() {
        let raw = Array("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nTRUE\r\n0\r\n\r\n".utf8)
        XCTAssertEqual(LinkLocalMetadataClient.parse(raw), MetadataResponse(status: 200, headers: ["transfer-encoding": "chunked"], body: "TRUE"))
        XCTAssertNil(LinkLocalMetadataClient.parse(Array("garbage".utf8)))
    }
}

/// A port bound then released: nothing listens on it afterwards.
private func closedLoopbackPort() -> UInt16 {
    let fd = socket(AF_INET, sockStream, 0)
    defer { close(fd) }
    var addr = sockaddr_in()
    #if !canImport(Glibc)
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    #endif
    addr.sin_family = sa_family_t(AF_INET)
    inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
    _ = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
    }
    return UInt16(bigEndian: addr.sin_port)
}

final class NoticeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
}
