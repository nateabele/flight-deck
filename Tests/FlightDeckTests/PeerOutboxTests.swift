import Darwin
import FleetKit
import XCTest
@testable import FlightDeck

/// What a sender reports for each thing a receiver can do with its connection. The receivers here are
/// scripted: an older helper and Claude's inbox cannot be made from this build's helper.
@MainActor
final class PeerOutboxTests: XCTestCase {
    private var root: URL!
    private var listeners: [Int32] = []

    override func setUp() async throws {
        root = URL(fileURLWithPath: "/tmp/fd-peer-out-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    override func tearDown() async throws {
        for fd in listeners { close(fd) }
        listeners = []
        try? FileManager.default.removeItem(at: root)
    }
    /// A receiver that runs `script` on each connection, off the main thread.
    private func receiver(_ script: @escaping @Sendable (Int32) -> Void) throws -> String {
        let path = root.appendingPathComponent("\(listeners.count + 1).sock").path
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        listeners.append(fd)
        XCTAssertEqual(try PeerSocket.withAddress(path) { Darwin.bind(fd, $0, $1) }, 0)
        XCTAssertEqual(chmod(path, 0o600), 0)
        XCTAssertEqual(listen(fd, 16), 0)
        Thread.detachNewThread {
            while case let client = accept(fd, nil, nil), client >= 0 {
                var noSignal: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
                script(client)
            }
        }
        return "uds:" + path
    }
    private nonisolated static func readAll(_ fd: Int32) -> Data {
        var all = Data(), bytes = [UInt8](repeating: 0, count: 4096)
        while case let count = read(fd, &bytes, bytes.count), count > 0 { all.append(contentsOf: bytes.prefix(count)) }
        return all
    }
    private nonisolated static func say(_ frame: [String: Any], on fd: Int32) {
        guard let line = try? PeerJSON.line(frame) else { return }
        _ = line.withUnsafeBytes { write(fd, $0.baseAddress!, line.count) }
    }
    private func outbox(limit: TimeInterval = 30, helper: Bool = true) -> PeerOutbox {
        PeerOutbox(configs: [], limit: limit, confirms: { _ in helper })
    }
    private func post(_ outbox: PeerOutbox, to address: String, id: String = "m1") async -> Result<Void, PeerFailure> {
        await withCheckedContinuation { done in
            outbox.post(to: address, frames: [["msg_id": id, "type": "user"]]) { done.resume(returning: $0) }
        }
    }
    private func assertUnknown(_ result: Result<Void, PeerFailure>, _ message: String, line: UInt = #line) {
        guard case .failure(.unknown) = result else { return XCTFail("\(message): \(result)", line: line) }
    }
    private func assertFailed(_ result: Result<Void, PeerFailure>, _ part: String, line: UInt = #line) {
        guard case .failure(.invalid(let text)) = result, text.contains(part) else { return XCTFail("\(result)", line: line) }
    }

    func testAConfirmedMessageIsSent() async throws {
        let address = try receiver { fd in
            _ = Self.readAll(fd)
            Self.say(["type": PeerSocket.taken, "msg_ids": ["m1"]], on: fd)
            close(fd)
        }
        let outbox = outbox()
        guard case .success = await post(outbox, to: address) else { return XCTFail("it was confirmed") }
    }

    /// An older helper reads to the end and closes. It looks the same when it drops the message, so
    /// nothing is claimed; but the answer is there at once and not after the limit.
    func testAReceiverThatClosesWithoutAWordIsUnknown() async throws {
        let older = try receiver { fd in _ = Self.readAll(fd); close(fd) }
        let dropped = try receiver { fd in close(fd) }
        let outbox = outbox(limit: 300)
        assertUnknown(await post(outbox, to: older), "an older helper")
        assertUnknown(await post(outbox, to: dropped), "accepted, never read")
    }

    func testARefusalIsAFailureWithItsReason() async throws {
        let early = try receiver { fd in Self.say(["type": PeerSocket.refused, "reason": "no room"], on: fd); close(fd) }
        let other = try receiver { fd in
            _ = Self.readAll(fd)
            Self.say(["type": PeerSocket.taken, "msg_ids": ["another"]], on: fd)
            close(fd)
        }
        let outbox = outbox()
        assertFailed(await post(outbox, to: early), "no room")
        assertFailed(await post(outbox, to: other), "not delivered")
        assertFailed(await post(outbox, to: "uds:" + root.path + "/none.sock"), "unsafe peer socket")
    }

    /// Claude's inbox says nothing about a message, so nothing waits for it: the send has ended when
    /// `post` returns, and what it reads is what was sent.
    func testAProgramThatIsNoHelperIsNotWaitedFor() async throws {
        let read = expectation(description: "read to the end")
        nonisolated(unsafe) var bytes = Data()
        let address = try receiver { fd in
            usleep(300_000)
            bytes = Self.readAll(fd)
            read.fulfill()
            usleep(2_000_000)
            close(fd)
        }
        var result: Result<Void, PeerFailure>?
        let outbox = outbox(helper: false)
        outbox.post(to: address, frames: [["msg_id": "m1", "type": "user"]]) { result = $0 }
        guard case .success? = result else { return XCTFail("it waited: \(String(describing: result))") }
        await fulfillment(of: [read], timeout: 60)
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "{\"msg_id\":\"m1\",\"type\":\"user\"}\n")
    }

    /// The first one may arrive. The one behind it was never written, and that is certain.
    func testMessagesBehindOneThatIsStuckAreNotSent() async throws {
        let address = try receiver { _ in sleep(600) }
        let outbox = outbox(limit: 1)
        async let first = post(outbox, to: address, id: "m1")
        async let second = post(outbox, to: address, id: "m2")
        let results = await [first, second]
        XCTAssertEqual(results.filter { if case .failure(.unknown) = $0 { return true } else { return false } }.count, 1)
        XCTAssertEqual(results.filter { if case .failure(.invalid(let t)) = $0 { return t.contains("not sent") } else { return false } }.count, 1)
    }

    func testTheSenderAnswersBeforeTheAppGivesUp() {
        XCTAssertLessThan(PeerOutbox.limit, PeerHelperProcess.callLimit)
        XCTAssertLessThan(PeerOutbox.limit + PeerOutbox.afterlife, PeerSendDeduper.window,
                          "a late arrival must still find the ids of the message that was sent again")
    }
}
