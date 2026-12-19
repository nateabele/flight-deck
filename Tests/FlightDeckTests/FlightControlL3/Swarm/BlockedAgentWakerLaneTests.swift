import IntakeKit
import XCTest
@testable import FlightDeck

/// A stopped agent in a branch lane is woken when the code it waits for is in its own checkout, not when
/// br first calls the task closed: an agent on another branch closes its task there, and its code reaches
/// this lane only when that branch is merged into it.
@MainActor
final class BlockedAgentWakerLaneTests: XCTestCase {
    private final class Sent { var all: [String] = [] }
    private var r: LaneRig!
    private let sent = Sent()

    override func setUp() async throws {
        r = try LaneRig()
        try await r.start()
        r.service.sendText = { [sent] text, _ in sent.all.append(text); return nil }
    }
    override func tearDown() async throws {
        await r.settle()
        r.remove()
    }

    /// Ends a task as its agent does: it commits, then closes, and Observe sees it.
    @discardableResult
    private func finish(_ task: String, in swarm: SwarmRecord) async throws -> String {
        let commit = try await r.commit(task, in: swarm.checkout)
        r.close(task)
        await r.observe()
        return commit
    }

    private func wake() async {
        await r.service.waker.pass()
        await r.settle()
    }

    func testALaneAgentIsWokenOnlyOnceTheCodeItWaitsForIsInItsBranch() async throws {
        let (a, b) = try await r.two(["a1"], ["b1"])
        let lane = try r.swarm(b)
        XCTAssertNotNil(lane.laneRef, "b works on a branch of its own")
        let agent = try XCTUnwrap(lane.agents.first { $0.task == "b1" })
        XCTAssertEqual(agent.state, .working)
        r.rig.backend.dependsOn["b1"] = ["a1"]
        r.service.recordSignals([.blocked("needs what a1 builds")], session: agent.session)
        await wake()
        XCTAssertEqual(sent.all, [], "a1 is still open")

        // Closed for br in the main checkout, and not in the branch.
        let commit = try await finish("a1", in: r.swarm(a))
        await wake()
        XCTAssertEqual(sent.all, [], "a1 is closed, but its code is on main only")
        await wake()
        XCTAssertEqual(sent.all, [], "asked again, the same")

        try await r.git("merge", "-q", commit, in: lane.checkout)
        await wake()
        XCTAssertEqual(sent.all, [WorkWait.text(.landed(["a1"]), task: "b1", isForWork: false)])
    }

    /// A task it names in its own line is held back the same way as one br lists as a dependency.
    func testAWaitingAgentIsNotWokenForANamedTaskThatIsOnAnotherBranch() async throws {
        let (a, b) = try await r.two(["a1"], ["b1"])
        let lane = try r.swarm(b)
        let agent = try XCTUnwrap(lane.agents.first { $0.task == "b1" })
        r.service.recordSignals([.waiting("a1: its merge")], session: agent.session)
        await wake()
        let commit = try await finish("a1", in: r.swarm(a))
        await wake()
        XCTAssertEqual(sent.all, [])

        try await r.git("merge", "-q", commit, in: lane.checkout)
        await wake()
        XCTAssertEqual(sent.all, [WorkWait.text(.landed(["a1"]), task: "b1", isForWork: true)])
    }
}
