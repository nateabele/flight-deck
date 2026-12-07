import XCTest
@testable import FleetKit

/// `project.swarms` and the swarm id on `swarm.pause/resume/stop`: a project's swarms travel as a
/// list to peers that claim `swarms`, and an older peer's frames still mean what they meant.
final class SwarmsWireTests: XCTestCase {
    private let project = UUID(), swarm = UUID(), intake = UUID()

    private func wireSwarm(_ id: UUID?, summary: String = "swarm 1/2") -> WireSwarm {
        WireSwarm(state: "running", summary: summary, banner: nil, agents: [], meters: [], waiting: 0,
                  id: id, intake: id == nil ? nil : intake, lane: id == nil ? nil : "main")
    }

    func testProjectSwarmsRoundTrips() throws {
        let event = FleetEvent.projectSwarms(project: project, swarms: [wireSwarm(swarm), wireSwarm(UUID(), summary: "swarm paused · 0/3")])
        let data = try JSONEncoder().encode(event)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(#""t":"project.swarms""#))
        XCTAssertEqual(try JSONDecoder().decode(FleetEvent.self, from: data), event)
    }

    func testAWireSwarmFromAnOlderMacDecodes() throws {
        let text = #"{"state":"running","summary":"swarm 1/2","agents":[],"meters":[],"waiting":0}"#
        let decoded = try JSONDecoder().decode(WireSwarm.self, from: Data(text.utf8))
        XCTAssertNil(decoded.id)
        XCTAssertNil(decoded.intake)
        XCTAssertNil(decoded.lane)
    }

    func testASwarmPauseWithoutASwarmIdIsTheProjectForm() throws {
        let text = #"{"op":"swarm.pause","project":"\#(project.uuidString)"}"#
        XCTAssertEqual(try JSONDecoder().decode(FleetCommand.self, from: Data(text.utf8)),
                       .swarmPause(project: project, swarm: nil))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(FleetCommand.swarmPause(project: project))) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["op", "project"], "the project form sends no swarm key")
    }

    func testASwarmIdRoundTrips() throws {
        for command in [FleetCommand.swarmPause(project: project, swarm: swarm),
                        .swarmResume(project: project, swarm: swarm),
                        .swarmStop(project: project, swarm: swarm)] {
            let data = try JSONEncoder().encode(command)
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(json["swarm"] as? String, swarm.uuidString)
            XCTAssertEqual(try JSONDecoder().decode(FleetCommand.self, from: data), command)
        }
    }

    func testSnapshotFoldAppliesProjectSwarms() {
        let snapshot = FleetSnapshot(projects: [WireProject(id: project, name: "app", path: "/w/app")])
        let swarms = [wireSwarm(swarm), wireSwarm(UUID())]
        let after = snapshot.applying([.projectSwarms(project: project, swarms: swarms)])
        XCTAssertEqual(after.projects[0].swarms, swarms)
        XCTAssertEqual(after.applying([.projectSwarms(project: project, swarms: [])]).projects[0].swarms, [])
    }

    func testReplayKeepsOnlyTheLastProjectSwarms() {
        let first = FleetEvent.projectSwarms(project: project, swarms: [wireSwarm(swarm)])
        let legacy = FleetEvent.projectSwarm(project: project, swarm: wireSwarm(nil))
        let last = FleetEvent.projectSwarms(project: project, swarms: [])
        XCTAssertEqual(FleetReplay.fold([first, legacy, last]), [legacy, last])
    }

    func testSupportedCapabilitiesIncludeSwarms() {
        XCTAssertEqual(FleetCapability.swarms, "swarms")
        XCTAssertTrue(FleetCapability.supported.contains(FleetCapability.swarms))
        XCTAssertTrue(FleetCapability.supported.contains(FleetCapability.swarm), "an older Mac still sends project.swarm")
    }
}
