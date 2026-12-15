import FleetKit
import XCTest
@testable import FlightDeckMobile

/// The phone draws a swarm agent's chips on its existing row and a card per project (spec §8);
/// every string the views show comes from here.
final class SwarmStyleTests: XCTestCase {
    private let session = UUID()
    private var swarm: WireSwarm {
        WireSwarm(state: "paused", summary: "swarm paused · 1/3", banner: "Swarm paused after restart · Resume",
                  agents: [WireSwarmAgent(session: session, task: "fx-1", kind: "tests", model: "opus", accountName: "Work",
                                          state: "working", marker: nil, contested: true, handoffPending: false)],
                  meters: [WireSwarmMeter(pool: "claude-subs", accountName: "Work", utilization: 0.835, state: "overSoft"),
                           WireSwarmMeter(pool: "local", accountName: "slot 1", utilization: nil, state: "unknown")],
                  waiting: 0)
    }

    func testAProjectionFrameDecodesAndFolds() throws {
        let project = UUID()
        let frame = try JSONEncoder().encode(ServerFrame.event(seq: 4, .projectSwarm(project: project, swarm: swarm)))
        guard case .event(_, let event) = try JSONDecoder().decode(ServerFrame.self, from: frame) else { return XCTFail() }
        var fleet = FleetSnapshot(projects: [WireProject(id: project, name: "p", path: "/p")])
        fleet.apply(event)
        XCTAssertEqual(SwarmStyle.agent(for: session, in: fleet.projects[0])?.task, "fx-1")
        XCTAssertNil(SwarmStyle.agent(for: UUID(), in: fleet.projects[0]))
    }

    func testChipsAndCard() throws {
        let agent = try XCTUnwrap(swarm.agents.first)
        XCTAssertEqual(SwarmStyle.chip(agent), "fx-1 · tests")
        XCTAssertEqual(SwarmStyle.detail(agent), "opus · Work")
        XCTAssertEqual(SwarmStyle.cardTitle(swarm), "Swarm paused after restart · Resume")
        XCTAssertTrue(SwarmStyle.canResume(swarm))
        XCTAssertFalse(SwarmStyle.canPause(swarm))
        XCTAssertEqual(swarm.meters.map(SwarmStyle.meterText), ["claude-subs · Work · 84%", "local · slot 1 · no reading"])
    }

    // MARK: Landing

    private let going = WireLanding(stage: "testing", line: "Landing wave 2 · running tests", wave: 2,
                                    since: Date(timeIntervalSinceReferenceDate: 0), needsYou: false)
    private var stopped: WireLanding {
        WireLanding(stage: "halted", line: "Landing stopped: main changed the same files 3 times", wave: 2,
                    since: Date(timeIntervalSinceReferenceDate: 0), needsYou: true)
    }

    func testALandingIsTheMacsLineAndTheTimeTheRowsClockShows() {
        // No-break spaces hold the clock to the last word: alone on a second line it read as a fact of its own.
        XCTAssertEqual(LandingStyle.text(going, clock: ClockPolicy.text(252)), "Landing wave 2 · running tests\u{A0}·\u{A0}4:12")
        XCTAssertEqual(LandingStyle.text(going, clock: nil), "Landing wave 2 · running tests")
    }

    func testOnlyALandingThatGoesOnTicksEverySecond() {
        XCTAssertFalse(LandingStyle.clockIsIdle(going))
        XCTAssertTrue(LandingStyle.clockIsIdle(stopped))
    }

    /// The phone has no Retry, so a landing that needs you has to say where to go.
    func testOnlyAStoppedLandingSendsYouToTheMac() {
        XCTAssertNil(LandingStyle.onTheMac(going))
        XCTAssertEqual(LandingStyle.onTheMac(stopped), "Handle this on your Mac for now.")
    }

    func testTheBranchIsShownButMainIsNot() {
        var s = swarm
        XCTAssertNil(SwarmStyle.branch(s), "a Mac that sends no lane")
        s.lane = "main"
        XCTAssertNil(SwarmStyle.branch(s))
        s.lane = "fc/history-1a2b3c4d"
        XCTAssertEqual(SwarmStyle.branch(s), "fc/history-1a2b3c4d")
    }

    func testAnIntakesSwarmIsFoundInAnyProject() {
        let intake = UUID()
        var mine = swarm, other = swarm
        mine.intake = intake; other.intake = UUID()
        let fleet = FleetSnapshot(projects: [WireProject(id: UUID(), name: "a", path: "/a"),
                                             WireProject(id: UUID(), name: "b", path: "/b", swarms: [swarm, other, mine])])
        XCTAssertEqual(SwarmStyle.swarm(for: intake, in: fleet), mine)
        XCTAssertNil(SwarmStyle.swarm(for: UUID(), in: fleet))
    }
}
