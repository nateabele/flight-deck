import Darwin
import FleetKit
import XCTest
@testable import FlightDeck

/// "sent" means that the receiver has the whole message. Real helper processes and real sockets in a
/// temporary folder; a busy receiver is made with SIGSTOP. `Tests/peer-send-loss.mjs` runs the same
/// scenes against any two builds of the helper.
@MainActor
final class PeerSendConfirmationTests: XCTestCase {
    @MainActor private final class Helper {
        let process: PeerHelperProcess
        private(set) var events: [[String: Any]] = []
        init(_ process: PeerHelperProcess) {
            self.process = process
            process.onEvent = { [weak self] in self?.events.append($0) }
        }
        var address: String { process.address ?? "" }
        var pid: pid_t { process.process.processIdentifier }
        var arrived: [String] {
            events.filter { $0["type"] as? String == "message" }
                .compactMap { ($0["frame"] as? [String: Any])?["msg_id"] as? String }
        }
        var drops: [String] { events.filter { $0["type"] as? String == "error" }.compactMap { $0["message"] as? String } }
    }
    private var root: URL!
    private var helpers: [Helper] = []
    private var sockets: [Int32] = []

    override func setUp() async throws {
        root = URL(fileURLWithPath: "/tmp/fd-peer-sure-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    override func tearDown() async throws {
        for fd in sockets { close(fd) }
        for helper in helpers { kill(helper.pid, SIGCONT); helper.process.stop() }
        sockets = []; helpers = []
        try? FileManager.default.removeItem(at: root)
    }
    private func helper(_ name: String) async throws -> Helper {
        let checkout = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let process = PeerHelperProcess(executable: checkout.appendingPathComponent("DerivedData/Build/Products/Debug/flightdeck-peer"),
            arguments: ["serve", "--session", UUID().uuidString, "--name", name, "--agent", "codex", "--mode", "prompting",
                        "--state-dir", root.appendingPathComponent(name).path, "--config", root.appendingPathComponent("config").path,
                        "--socket-dir", root.appendingPathComponent("s").path], directory: root.path)
        let helper = Helper(process)
        try await process.start()
        helpers.append(helper)
        return helper
    }
    /// The message id of a confirmed send, or the error's text.
    private func send(_ text: String, from: Helper, to: Helper) async -> Result<String, PeerFailure> {
        do {
            let result = try await from.process.call("send", ["to": to.address, "message": text]) as? [String: Any]
            return .success(result?["msg_id"] as? String ?? "")
        } catch { return .failure(.invalid(String(describing: error))) }
    }
    private func waitFor(_ what: String, _ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(60)
        while !predicate(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(predicate(), what)
    }
    /// Every one of `ids` arrives, once.
    private func assertArrivedOnce(_ ids: [String], at receivers: [Helper], file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(20)
        while receivers.flatMap(\.arrived).count < ids.count, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(200))
        let arrived = receivers.flatMap(\.arrived)
        XCTAssertEqual(arrived.count, ids.count, "reported as sent: \(ids.count)", file: file, line: line)
        XCTAssertEqual(Set(arrived), Set(ids), file: file, line: line)
    }

    // MARK: - Nothing is lost

    private func twoAtOnce(rounds: Int) async throws {
        let a = try await helper("a"), b = try await helper("b")
        var sent: [String] = []
        for round in 0..<rounds {
            async let one = send("one \(round)", from: a, to: b)
            async let two = send("two \(round)", from: a, to: b)
            for result in await [one, two] { sent.append(try result.get()) }
        }
        try await assertArrivedOnce(sent, at: [b])
    }
    private func fourToOne(rounds: Int) async throws {
        let b = try await helper("b")
        var senders: [Helper] = []
        for index in 0..<4 { senders.append(try await helper("a\(index)")) }
        var sent: [String] = []
        for round in 0..<rounds {
            async let one = send("\(round)", from: senders[0], to: b)
            async let two = send("\(round)", from: senders[1], to: b)
            async let three = send("\(round)", from: senders[2], to: b)
            async let four = send("\(round)", from: senders[3], to: b)
            for result in await [one, two, three, four] { sent.append(try result.get()) }
        }
        try await assertArrivedOnce(sent, at: [b])
    }

    func testTwoMessagesAtOnceBothArrive() async throws { try await twoAtOnce(rounds: 5) }

    /// Each helper is busy with its own send when the other's arrives: the surest way to lose one.
    func testTwoTabsThatWriteToEachOtherBothArrive() async throws {
        let a = try await helper("a"), b = try await helper("b")
        var sent: [String] = []
        for round in 0..<5 {
            async let there = send("there \(round)", from: a, to: b)
            async let back = send("back \(round)", from: b, to: a)
            for result in await [there, back] { sent.append(try result.get()) }
        }
        try await assertArrivedOnce(sent, at: [a, b])
    }

    func testFourSendersToOneReceiver() async throws { try await fourToOne(rounds: 3) }

    /// The long runs. `PEER_LOSS_LONG=1 FD_TEST_LOCAL=1 FD_TEST_FILTER=PeerSendConfirmationTests ./scripts/test-unit.sh`
    /// (on the UI-test Mac, `TEST_RUNNER_PEER_LOSS_LONG=1`).
    func testLongRunsLoseNothing() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["PEER_LOSS_LONG"] == "1" || env["TEST_RUNNER_PEER_LOSS_LONG"] == "1" else { throw XCTSkip("set PEER_LOSS_LONG=1") }
        try await twoAtOnce(rounds: 30)
        for helper in helpers { helper.process.stop() }
        helpers = []
        try FileManager.default.removeItem(at: root)
        try await setUp()
        try await fourToOne(rounds: 100)
    }

    /// A caller can tell a message that an inbox confirmed from one that was only written.
    func testTheAnswerSaysThatTheInboxConfirmed() async throws {
        let a = try await helper("a"), b = try await helper("b")
        let result = try await a.process.call("send", ["to": b.address, "message": "hello"]) as? [String: Any]
        XCTAssertEqual(result?["status"] as? String, "sent")
        XCTAssertEqual(result?["confirmed"] as? Bool, true)
        XCTAssertNil(result?["note"])
    }

    func testALongMessageArrivesWhole() async throws {
        let a = try await helper("a"), b = try await helper("b")
        let text = String(repeating: "0123456789abcdef", count: 4096)
        let id = try await send(text, from: a, to: b).get()
        try await assertArrivedOnce([id], at: [b])
        let frame = b.events.first { $0["type"] as? String == "message" }?["frame"] as? [String: Any]
        XCTAssertEqual(PeerMessagingService.body(of: (frame?["message"] as? [String: Any])?["content"] as? String ?? ""), text)
    }

    // MARK: - A receiver that is late, gone or full

    func testAReceiverThatIsBusyForASecondStillGetsTheMessage() async throws {
        let a = try await helper("a"), b = try await helper("b")
        kill(b.pid, SIGSTOP)
        async let sending = send("wait for me", from: a, to: b)
        try await Task.sleep(for: .seconds(1))
        kill(b.pid, SIGCONT)
        let id = try await sending.get()
        try await assertArrivedOnce([id], at: [b])
    }

    func testAReceiverThatStaysBusyIsNotReportedAsSent() async throws {
        let a = try await helper("a"), b = try await helper("b")
        kill(b.pid, SIGSTOP)
        let result = await send("are you there", from: a, to: b)
        guard case .failure(let error) = result else { return XCTFail("a stopped receiver has nothing, and the sender was told \"sent\"") }
        XCTAssertTrue(error.description.contains("outcome unknown"), error.description)
        // The sender stays, so that the receiver can still take it.
        kill(b.pid, SIGCONT)
        try await waitFor("\"unknown\" says it may still arrive") { b.arrived.count == 1 }
    }

    func testAReceiverThatQuitsWithoutReadingIsNotReportedAsSent() async throws {
        let a = try await helper("a"), b = try await helper("b")
        kill(b.pid, SIGSTOP)
        async let sending = send("goodbye", from: a, to: b)
        try await Task.sleep(for: .milliseconds(500))
        kill(b.pid, SIGKILL)
        guard case .failure(let error) = await sending else { return XCTFail("nobody read it, and the sender was told \"sent\"") }
        XCTAssertTrue(error.description.contains("outcome unknown"), error.description)
    }

    private func connect(to helper: Helper) async throws -> Int32 {
        let path = try PeerJSON.path(helper.address)
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            if try PeerSocket.withAddress(path, { Darwin.connect(fd, $0, $1) }) == 0 { sockets.append(fd); return fd }
            close(fd)  // its queue of connections to accept is full
            try await Task.sleep(for: .milliseconds(20))
        }
        throw PeerFailure.invalid("could not connect to the helper")
    }
    private func isClosed(_ fd: Int32, within milliseconds: Int32) -> Bool {
        var waiting = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var byte: UInt8 = 0
        return poll(&waiting, 1, milliseconds) > 0 && read(fd, &byte, 1) == 0
    }

    func testAConnectionOverTheLimitIsLoggedAndNotReportedAsSent() async throws {
        let a = try await helper("a"), b = try await helper("b")
        for _ in 0..<32 { _ = try await connect(to: b) }
        // Full once a further connection is turned away.
        let held = sockets
        var full = false
        for _ in 0..<50 where !full { full = isClosed(try await connect(to: b), within: 200) }
        XCTAssertTrue(full)
        let logged = b.drops.count
        let result = await send("no room", from: a, to: b)
        guard case .failure(let error) = result else { return XCTFail("it was turned away, and the sender was told \"sent\"") }
        XCTAssertTrue(error.description.contains("32"), error.description)
        XCTAssertFalse(error.description.contains("unknown"), "a refusal is certain: \(error)")
        try await waitFor("each drop is logged") { b.drops.count > logged }
        XCTAssertTrue(b.drops.allSatisfy { $0.contains("32") && !$0.contains("no room") }, "\(b.drops)")
        for fd in held { shutdown(fd, SHUT_RDWR) }
        var id: String?
        for _ in 0..<50 where id == nil {
            id = try? await send("room again", from: a, to: b).get()
            if id == nil { try await Task.sleep(for: .milliseconds(100)) }
        }
        try await assertArrivedOnce([XCTUnwrap(id)], at: [b])
    }

    /// What an older helper does: it writes and closes at once. It cannot be told, so the log has it.
    func testASenderThatClosedTooEarlyIsLogged() async throws {
        let b = try await helper("b")
        kill(b.pid, SIGSTOP)
        let fd = try await connect(to: b)
        let secret = Data("{\"text\":\"SECRET_BODY\"}\n".utf8)
        _ = secret.withUnsafeBytes { write(fd, $0.baseAddress!, secret.count) }
        sockets.removeAll { $0 == fd }
        close(fd)
        kill(b.pid, SIGCONT)
        try await waitFor("the drop is logged") { !b.drops.isEmpty }
        XCTAssertEqual(b.drops.count, 1)
        let line = b.drops.first ?? ""
        XCTAssertTrue(line.contains("closed") && line.contains("\(secret.count) bytes"), line)
        XCTAssertFalse(line.contains("SECRET_BODY"))
    }
}
