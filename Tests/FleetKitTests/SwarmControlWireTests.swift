import XCTest
@testable import FleetKit

/// `swarm.start`, `swarm.stop` and `swarm.options`: the exact keys on the wire, and that every
/// option the sheet defaults is absent rather than a number this build chose.
final class SwarmControlWireTests: XCTestCase {
    private let project = UUID(), token = UUID(), intake = UUID()

    private func object<T: Encodable>(_ value: T) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }

    func testStartWithEveryOptionRoundTrips() throws {
        let command = FleetCommand.swarmStart(project: project, token: token, intake: intake, cap: 4, poolCaps: ["pool-a": 2])
        let json = try object(command)
        XCTAssertEqual(json["op"] as? String, "swarm.start")
        XCTAssertEqual(Set(json.keys), ["op", "project", "token", "intake", "cap", "poolCaps"])
        XCTAssertEqual(try JSONDecoder().decode(FleetCommand.self, from: JSONEncoder().encode(command)), command)
    }

    func testAStartWithNoOptionsCarriesNone() throws {
        let command = FleetCommand.swarmStart(project: project, token: token, intake: nil, cap: nil, poolCaps: nil)
        XCTAssertEqual(Set(try object(command).keys), ["op", "project", "token"], "a defaulted option is never sent")
        XCTAssertEqual(try JSONDecoder().decode(FleetCommand.self, from: JSONEncoder().encode(command)), command)
    }

    func testAStartDecodesWithoutTheOptionalKeys() throws {
        let text = #"{"op":"swarm.start","project":"\#(project.uuidString)","token":"\#(token.uuidString)"}"#
        XCTAssertEqual(try JSONDecoder().decode(FleetCommand.self, from: Data(text.utf8)),
                       .swarmStart(project: project, token: token, intake: nil, cap: nil, poolCaps: nil))
    }

    func testAStartWithoutItsTokenDoesNotDecode() {
        let text = #"{"op":"swarm.start","project":"\#(project.uuidString)"}"#
        XCTAssertThrowsError(try JSONDecoder().decode(FleetCommand.self, from: Data(text.utf8)))
    }

    func testStopRoundTrips() throws {
        let command = FleetCommand.swarmStop(project: project)
        let json = try object(command)
        XCTAssertEqual(json["op"] as? String, "swarm.stop")
        XCTAssertEqual(Set(json.keys), ["op", "project"])
        XCTAssertEqual(try JSONDecoder().decode(FleetCommand.self, from: JSONEncoder().encode(command)), command)
    }

    func testOptionsRequestRoundTripsWithAndWithoutAnIntake() throws {
        for request in [FleetRequest.swarmOptions(project: project, intake: intake), .swarmOptions(project: project, intake: nil)] {
            let json = try object(request)
            XCTAssertEqual(json["op"] as? String, "swarm.options")
            XCTAssertEqual(json["intake"] != nil, request == .swarmOptions(project: project, intake: intake))
            XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self, from: JSONEncoder().encode(request)), request)
        }
    }

    func testTheOptionsReplyRoundTripsAndCarriesItsCid() throws {
        let options = WireSwarmOptions(
            defaultCap: 3, minCap: 1, maxCap: 16, poolCaps: ["pool-a": 2],
            agents: [WireLaunchAgent(agent: "claude", models: ["opus", "sonnet"], defaultModel: "opus")],
            pools: [WireLaunchPool(id: "pool-a", label: "Team", agent: "claude")],
            tasks: [WireLaunchTask(id: "fx-1", title: "One", routing: "claude · opus", unroutable: nil),
                    WireLaunchTask(id: "fx-2", title: "Two", routing: nil, unroutable: "no execution block")],
            existing: "paused", error: nil)
        let frame = ServerFrame.swarmOptions(cid: 7, options)
        XCTAssertEqual(frame.correlationID, 7)
        XCTAssertFalse(frame.continuesStream)
        XCTAssertEqual(try JSONDecoder().decode(ServerFrame.self, from: JSONEncoder().encode(frame)), frame)
    }

    func testOptionsWithoutTheNewestKeysStillDecode() throws {
        let text = #"{"defaultCap":3,"minCap":1,"maxCap":16,"poolCaps":{},"agents":[],"pools":[],"tasks":[]}"#
        let options = try JSONDecoder().decode(WireSwarmOptions.self, from: Data(text.utf8))
        XCTAssertNil(options.existing)
        XCTAssertNil(options.error)
        XCTAssertFalse(options.autoCap, "a Mac from before auto defaulted to a fixed number")
    }

    func testTheAutoDefaultRoundTripsAndKeepsTheResolvedNumberInDefaultCap() throws {
        let options = WireSwarmOptions(defaultCap: 9, minCap: 1, maxCap: 16, poolCaps: [:], agents: [], pools: [], tasks: [],
                                       autoCap: true)
        let json = try object(options)
        XCTAssertEqual(json["defaultCap"] as? Int, 9, "an old reader still gets a number")
        XCTAssertEqual(json["autoCap"] as? Bool, true)
        XCTAssertEqual(try JSONDecoder().decode(WireSwarmOptions.self, from: JSONEncoder().encode(options)), options)
    }

    func testSwarmWhyRoundTrips() throws {
        let request = FleetRequest.swarmWhy(project: project, task: "fd-1")
        let json = try object(request)
        XCTAssertEqual(json["op"] as? String, "swarm.why")
        XCTAssertEqual(Set(json.keys), ["op", "project", "task"])
        XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self, from: JSONEncoder().encode(request)), request)

        let swarm = UUID()
        for why in [WireSwarmWhy(task: "fd-1", reason: "running: claude is on it", intake: intake, swarm: swarm),
                    WireSwarmWhy(task: "fd-2", reason: "no live intake admits it", intake: nil, swarm: nil)] {
            let frame = ServerFrame.swarmWhy(cid: 4, why)
            XCTAssertEqual(frame.correlationID, 4)
            XCTAssertFalse(frame.continuesStream)
            XCTAssertEqual(try JSONDecoder().decode(ServerFrame.self, from: JSONEncoder().encode(frame)), frame)
        }
        XCTAssertEqual(Set(try object(WireSwarmWhy(task: "fd-2", reason: "r", intake: nil, swarm: nil)).keys), ["task", "reason"],
                       "an intake and swarm the task has none of are left out")
    }
}
