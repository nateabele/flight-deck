import XCTest
@testable import FleetKit

/// `lock.request`: the exact keys on the wire, and that an op this build does not know still decodes.
final class LockWireTests: XCTestCase {
    private func object<T: Encodable>(_ value: T) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }

    func testTheRequestAndReplyRoundTrip() throws {
        let request = FleetRequest.lock(WireLockRequest(op: "check", paths: ["Sources/A.swift"], checkout: "/tmp/co", shared: true, all: false))
        let json = try object(request)
        XCTAssertEqual(json["op"] as? String, "lock.request")
        XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self, from: JSONEncoder().encode(request)), request)

        let lock = WireLock(path: "Sources/A.swift", agent: "claude", task: "fd-1", session: UUID(),
                            mode: "edit", since: Date(timeIntervalSince1970: 1_800_000_000), project: "/tmp/co")
        let frame = ServerFrame.lock(cid: 7, WireLockReply(status: "held", text: "held by claude", locks: [lock]))
        XCTAssertEqual(try object(frame)["t"] as? String, "lock")
        XCTAssertEqual(frame.correlationID, 7)
        XCTAssertFalse(frame.continuesStream)
        XCTAssertEqual(try JSONDecoder().decode(ServerFrame.self, from: JSONEncoder().encode(frame)), frame)
    }

    func testAnUnknownLockOpStillDecodes() throws {
        let text = #"{"op":"lock.request","lock":{"op":"teleport","paths":[]}}"#
        XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self, from: Data(text.utf8)),
                       .lock(WireLockRequest(op: "teleport", paths: [])))
        let reply = #"{"t":"lock","cid":1,"lock":{"status":"from-the-future","locks":[]}}"#
        XCTAssertEqual(try JSONDecoder().decode(ServerFrame.self, from: Data(reply.utf8)),
                       .lock(cid: 1, WireLockReply(status: "from-the-future")))
    }
}
