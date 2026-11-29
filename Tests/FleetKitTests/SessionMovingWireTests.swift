import XCTest
import FleetKit

/// `WireSession.moving` and the `session.moving` event: a tab whose conversation is moving to
/// another account (or project) is unavailable for a few seconds, and the phone says so.
final class SessionMovingWireTests: XCTestCase {
    func testASessionThatIsNotMovingWritesNoKey() throws {
        let data = try JSONEncoder().encode(WireSession(id: UUID(), title: "t", agent: "claude"))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(object["moving"], "absent, not null: an older phone sees the bytes it always saw")
        XCTAssertNil(try JSONDecoder().decode(WireSession.self, from: data).moving)
    }

    func testAMovingSessionRoundTrips() throws {
        let s = WireSession(id: UUID(), title: "t", agent: "claude", moving: WireSessionMove.account)
        let back = try JSONDecoder().decode(WireSession.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back.moving, "account")
        XCTAssertEqual(back, s)
    }

    func testTheEventRoundTripsAndNilIsAbsent() throws {
        let id = UUID()
        for event in [FleetEvent.sessionMovingChanged(id: id, moving: WireSessionMove.project),
                      .sessionMovingChanged(id: id, moving: nil)] {
            XCTAssertEqual(try JSONDecoder().decode(FleetEvent.self, from: JSONEncoder().encode(event)), event)
        }
        let cleared = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(FleetEvent.sessionMovingChanged(id: id, moving: nil))) as? [String: Any]
        XCTAssertEqual(cleared?["t"] as? String, "session.moving")
        XCTAssertNil(cleared?["moving"])
    }

    func testTheEventFoldsIntoTheSnapshot() {
        let id = UUID()
        let project = WireProject(id: UUID(), name: "p", path: "/p", isCollapsed: false,
                                  sessions: [WireSession(id: id, title: "t", agent: "claude")])
        let start = FleetSnapshot(projects: [project])
        let moving = start.applying([.sessionMovingChanged(id: id, moving: WireSessionMove.account)])
        XCTAssertEqual(moving.projects[0].sessions[0].moving, "account")
        let done = moving.applying([.sessionMovingChanged(id: id, moving: nil)])
        XCTAssertNil(done.projects[0].sessions[0].moving)
    }

    func testOnlyPeersThatDecodeItClaimIt() {
        XCTAssertTrue(FleetCapability.supported.contains(FleetCapability.moving))
    }
}
