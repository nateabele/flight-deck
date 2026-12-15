import XCTest
@testable import FleetKit

@MainActor
final class FleetLocalClientTests: XCTestCase {
    func testALocalClientAttachesWithItsCallerAndGetsAnswers() async throws {
        let path = "/tmp/fdlc-\(UUID().uuidString.prefix(8)).sock"
        let server = FleetSocketServer()
        defer { server.stop() }
        var caller: String?
        server.onHello = { attachment, _ in
            caller = attachment.caller
            return [.snapshot(seq: 1, fleet: FleetSnapshot(), reason: .initial)]
        }
        server.onRequest = { _, cid, _, reply in reply(.recentlyClosed(cid: cid, [])) }
        try await server.startLocal(path: path)

        let client = FleetClient(localCaller: "tok")
        defer { client.disconnect() }
        let answered = expectation(description: "reply")
        var cid = 0
        client.onFrame = { frame in
            if case .snapshot = frame { cid = client.send(FleetRequest.recentlyClosed) }
            if case .recentlyClosed(let got, _) = frame, got == cid { answered.fulfill() }
        }
        client.connect(toLocal: path, lastSeq: 0)
        await fulfillment(of: [answered], timeout: 5)
        XCTAssertEqual(caller, "tok")
    }

    /// `flightdeck tail` and `lock wait` dial again on one client while the app restarts. A dial that
    /// found no app is cancelled by the next one, and its late callbacks must not end that.
    func testADialThatFoundNoAppDoesNotEndTheNextOne() async throws {
        let path = "/tmp/fdlc-\(UUID().uuidString.prefix(8)).sock"
        defer { unlink(path) }
        func app() async throws -> FleetSocketServer {
            let server = FleetSocketServer()
            server.onHello = { _, _ in [.snapshot(seq: 1, fleet: FleetSnapshot(), reason: .initial)] }
            server.onRequest = { _, cid, _, reply in reply(.recentlyClosed(cid: cid, [])) }
            try await server.startLocal(path: path)
            return server
        }
        let first = try await app()
        let client = FleetClient(localCaller: nil)
        defer { client.onDisconnect = nil; client.disconnect() }
        var drops = 0, attached = expectation(description: "attached"), answered: XCTestExpectation?
        client.onFrame = { frame in
            if case .snapshot = frame { attached.fulfill() }
            if case .recentlyClosed = frame { answered?.fulfill() }
        }
        client.onDisconnect = { _ in
            drops += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { client.connect(toLocal: path, lastSeq: 0) }
        }
        client.connect(toLocal: path, lastSeq: 0)
        await fulfillment(of: [attached], timeout: 5)

        first.stop()
        unlink(path)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertGreaterThan(drops, 2, "it dialled while there was no app")
        attached = expectation(description: "attached again")
        let second = try await app()
        defer { second.stop() }
        await fulfillment(of: [attached], timeout: 5)

        let settled = drops
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(drops, settled, "and stayed")
        answered = expectation(description: "answered")
        client.send(FleetRequest.recentlyClosed)
        await fulfillment(of: [answered!], timeout: 5)
    }

    func testConnectingToNothingDisconnectsRatherThanHanging() async {
        // What `flightdeck` turns into exit 69: the app is not running.
        let client = FleetClient(localCaller: nil)
        let ended = expectation(description: "disconnect")
        client.onDisconnect = { _ in ended.fulfill() }
        client.connect(toLocal: "/tmp/fd-nothing-\(UUID().uuidString.prefix(8)).sock", lastSeq: 0)
        await fulfillment(of: [ended], timeout: 5)
    }

    func testAPathLongerThanSunPathIsRefusedRatherThanTrapping() async {
        // Network.framework traps on a unix path over 103 bytes; the client must report a
        // disconnect, which `flightdeck` turns into exit 69.
        let path = "/tmp/" + String(repeating: "x", count: 115)
        XCTAssertEqual(path.utf8.count, 120)
        let client = FleetClient(localCaller: nil)
        var reason: Error?
        let ended = expectation(description: "disconnect")
        client.onDisconnect = { reason = $0; ended.fulfill() }
        client.connect(toLocal: path, lastSeq: 0)
        await fulfillment(of: [ended], timeout: 5)
        guard case .pathTooLong(let count)? = reason as? FleetSocketError else {
            return XCTFail("expected pathTooLong, got \(String(describing: reason))")
        }
        XCTAssertEqual(count, 120)
    }
}
