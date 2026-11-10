import FleetKit
import XCTest
@testable import FlightDeck

/// A cold helper on one tab must not slow a send to another, or a `peer list`. The real service
/// and real helper processes run; `beforeHelperStart` makes one tab's start-up slow on demand,
/// standing in for a loaded machine. `peer send` gave up after 15 s while the app still delivered
/// later, and the agent's retry then duplicated the message.
@MainActor
final class PeerHelperStartTests: XCTestCase {
    private var root: URL!
    private var store: SessionStore!
    private var harness: FleetTestHarness!
    private var peers: PeerMessagingService!
    private var sender: Session!, fast: Session!, slow: Session!

    override func setUp() async throws {
        root = URL(fileURLWithPath: "/tmp/fd-peer-start-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = SessionStore(provider: StubProvider(), persistence: nil)
        store.transcriptsRootOverride = root.appendingPathComponent("transcripts")
        store.promptLifecycleSink = { _ in }
        let spy = SpyInjector(); store.injectorOverride = spy; store.injectionSettle = { $0() }
        sender = store.newSession(in: root)
        fast = store.newSession(in: root, agent: .grok)
        slow = store.newSession(in: root, agent: .grok)
        harness = FleetTestHarness(store: store)
        let checkout = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let helper = checkout.appendingPathComponent("DerivedData/Build/Products/Debug/flightdeck-peer")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: helper.path))
        peers = PeerMessagingService(store: store, preferences: harness.preferences, executable: helper,
            stateDirectory: root.appendingPathComponent("peers"))
        let slowID = slow.id
        // Far longer than any assertion below; `stop()` cancels the sleep at teardown.
        peers.beforeHelperStart = { tab in if tab.id == slowID { try await Task.sleep(for: .seconds(30)) } }
    }
    override func tearDown() async throws {
        peers?.stop(); harness?.service.stop()
        peers = nil; harness = nil; store = nil
        try? FileManager.default.removeItem(at: root)
    }
    private func waitFor(_ predicate: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !predicate(), Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(predicate(), "condition never held")
    }

    func testSendDoesNotWaitOnAnotherTabsHelperStart() async throws {
        let started = Date()
        let sent = try await peers.request(.init(operation: "send", target: fast.id.uuidString, message: "HELLO_FAST"),
                                           caller: .session(sender.id))
        XCTAssertTrue(sent.contains("sent"))
        XCTAssertLessThan(Date().timeIntervalSince(started), 10, "a send waited on another tab's helper")
        XCTAssertNil(peers.endpointAddress(for: slow.id), "the slow tab was never the target")
    }

    func testListReturnsWithinItsBoundAndShowsAStartingTab() async throws {
        peers.listStartTimeout = .seconds(1)
        peers.synchronize()
        try await waitFor { self.peers.endpointAddress(for: self.fast.id) != nil }
        let started = Date()
        let json = try await peers.request(.init(operation: "list"), caller: .session(sender.id))
        XCTAssertLessThan(Date().timeIntervalSince(started), 10, "list waited on the slowest helper")
        let listed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
        let starting = try XCTUnwrap(listed.first { $0["tabId"] as? String == slow.id.uuidString.lowercased() })
        XCTAssertEqual(starting["status"] as? String, "starting")
        XCTAssertNil(starting["address"])
        let ready = try XCTUnwrap(listed.first { $0["tabId"] as? String == fast.id.uuidString.lowercased() })
        XCTAssertNotNil(ready["address"])
    }
}
