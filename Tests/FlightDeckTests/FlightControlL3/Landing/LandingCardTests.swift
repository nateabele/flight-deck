import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// What an intake's card shows, from the real landing service, the real swarm and the card's own model.
@MainActor
final class LandingCardTests: XCTestCase {
    private var r: LandingServiceRig!

    override func setUp() async throws {
        r = try LandingServiceRig()
        try await r.start()
    }
    override func tearDown() async throws { await r.remove() }

    private func status(_ ref: ReleasedIntakeRef) -> IntakeDisplayStatus {
        var intake = Intake(projectPath: r.project, intent: "History")
        intake.state = .released
        intake.release = ReleaseRecord(releasedAt: ref.releasedAt, appliedSteps: 1, idMap: ref.idMap)
        return .derive(intake, taskStatuses: r.lane.graph.beads.mapValues(\.status), swarm: r.lane.reconciler.view(intake: ref.id),
                       landing: r.lane.service.landing(project: r.project, intake: ref.id), now: r.lane.rig.now)
    }

    private func card(_ ref: ReleasedIntakeRef) throws -> LaneCard.Line? {
        let record = try XCTUnwrap(r.lane.service.cardRecord(project: r.project, intake: ref.id))
        return LaneCard(.init(record: record, landing: r.landing.view(record.id), hasLog: r.landing.log(record.id) != nil, allTasksClosed: true), now: r.lane.rig.now).lines.first
    }

    func testAFinishedBranchThatMayNotLandSaysSoAndThenCompletes() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        r.lane.readiness = .needsApproval(r.settings)
        try await r.finish("b1", in: b)
        for _ in 0..<3 { await r.pass() }

        let held = status(b)
        XCTAssertEqual(held.execution, .landing)
        XCTAssertEqual(held.execution?.word, "Landing")
        XCTAssertEqual(IntakeStatePill.tint(for: held), .orange)
        let line = try XCTUnwrap(try card(b))
        XCTAssertEqual(line.subject, .landing)
        XCTAssertEqual(line.text, "Landing stopped: the setup, the test command, the failure pattern or the branch that Landing updates changed and wait for your approval")
        XCTAssertTrue(line.needsYou)
        XCTAssertNil(r.read("b1.swift"))

        r.lane.readiness = .ready(r.settings)
        try await r.landed(b, "b1.swift")
        for _ in 0..<3 { await r.pass(); await r.lane.tick() }
        XCTAssertEqual(try r.lane.swarm(b).stopCause, .finished)
        XCTAssertEqual(status(b).execution, .completed)
        XCTAssertEqual(IntakeStatePill.tint(for: status(b)), .green)
    }

    /// Both what the landing says and the button that the card puts next to it.
    func testABranchWhoseAgentsWereStoppedOffersToLand() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        try await r.lane.commit("more", in: try r.lane.swarm(b).checkout)
        r.lane.service.stop(swarm: try r.lane.swarm(b).id)
        r.lane.close("b1")
        for _ in 0..<2 { await r.pass() }
        XCTAssertEqual(status(b).execution, .landing)
        XCTAssertEqual(IntakeStatePill.tint(for: status(b)), .orange)
        let line = try XCTUnwrap(try card(b))
        XCTAssertEqual(line.text, "Landing waits for you: its agents were stopped. Retry lands what they finished")
        XCTAssertEqual(line.actions, [.retry])
    }
}
