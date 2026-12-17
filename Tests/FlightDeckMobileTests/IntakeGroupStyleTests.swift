import FleetKit
import XCTest
@testable import FlightDeckMobile

final class IntakeGroupStyleTests: XCTestCase {
    private let intakeA = UUID(), intakeB = UUID()

    private func session(_ title: String, activity: String? = "idle") -> WireSession {
        WireSession(id: UUID(), title: title, agent: "claude", activity: activity)
    }

    private func agent(_ s: WireSession) -> WireSwarmAgent {
        WireSwarmAgent(session: s.id, task: "fd-1", kind: "claude", model: "opus", accountName: nil, state: "working",
                       marker: nil, contested: false, handoffPending: false)
    }

    private func summary(_ id: UUID) -> WireIntakeSummary {
        WireIntakeSummary(id: id, title: "t", state: "released", needsAttention: false, createdAt: Date())
    }

    func testSwarmAgentsGroupUnderTheirIntakeAndTheRestStayLoose() {
        let mine = session("mine"), a1 = session("a1"), a2 = session("a2"), ready = session("ready")
        let swarms = [
            WireSwarm(state: "running", summary: "", banner: nil, agents: [agent(a2), agent(a1)], meters: [], waiting: 0,
                      id: UUID(), intake: intakeA),
            // Run Ready Tasks: no intake, so its agents stay loose.
            WireSwarm(state: "running", summary: "", banner: nil, agents: [agent(ready)], meters: [], waiting: 0, id: UUID()),
        ]
        let project = WireProject(id: UUID(), name: "p", path: "/p", sessions: [mine, a1, ready, a2],
                                  intakes: [summary(intakeA), summary(intakeB)], swarms: swarms)
        let layout = IntakeGroupStyle.layout(project, intakeRows: project.intakes ?? [])
        // The project's order, not the swarm's.
        XCTAssertEqual(layout.byIntake, [intakeA: [a1, a2]])
        XCTAssertEqual(layout.loose, [mine, ready])
    }

    func testAnIntakeWithoutARowLeavesItsAgentsLoose() {
        let a1 = session("a1")
        let swarms = [WireSwarm(state: "running", summary: "", banner: nil, agents: [agent(a1)], meters: [], waiting: 0,
                                id: UUID(), intake: intakeA)]
        let project = WireProject(id: UUID(), name: "p", path: "/p", sessions: [a1], intakes: [], swarms: swarms)
        XCTAssertEqual(IntakeGroupStyle.layout(project, intakeRows: []), .init(byIntake: [:], loose: [a1]))
    }

    func testACollapsedProjectHasNoRows() {
        let project = WireProject(id: UUID(), name: "p", path: "/p", isCollapsed: true, sessions: [session("x")],
                                  intakes: [summary(intakeA)])
        XCTAssertEqual(IntakeGroupStyle.layout(project, intakeRows: [summary(intakeA)]), .init())
    }

    func testTheOldSummedSwarmStillGroups() {
        let a1 = session("a1")
        let legacy = WireSwarm(state: "running", summary: "", banner: nil, agents: [agent(a1)], meters: [], waiting: 0,
                               id: UUID(), intake: intakeA)
        let project = WireProject(id: UUID(), name: "p", path: "/p", sessions: [a1], intakes: [summary(intakeA)],
                                  swarm: legacy)
        XCTAssertEqual(IntakeGroupStyle.layout(project, intakeRows: [summary(intakeA)]).byIntake, [intakeA: [a1]])
    }

    func testWaitingBeatsBusyAndIdleSaysNothing() {
        XCTAssertEqual(IntakeGroupStyle.tally([session("a", activity: "busy"), session("b", activity: "waiting")]).words,
                       ["1 session waiting for you", "1 working"])
        XCTAssertEqual(IntakeGroupStyle.tally([session("a", activity: "idle"), session("b", activity: "busy")]).words, ["1 working"])
        XCTAssertTrue(IntakeGroupStyle.tally([session("a", activity: "idle"), session("b", activity: nil)]).isEmpty)
        var moving = session("m", activity: nil)
        moving.moving = WireSessionMove.account
        XCTAssertEqual(IntakeGroupStyle.tally([moving]).working, 1)
    }

    func testCollapsedIDsRoundTripAndPruneOnlyWhenTheListIsKnown() {
        let gone = UUID()
        let stored = IntakeGroupStyle.encode([intakeA, gone])
        XCTAssertEqual(IntakeGroupStyle.decode(stored), [intakeA, gone])
        XCTAssertEqual(IntakeGroupStyle.decode("junk,\(intakeB.uuidString)"), [intakeB])

        // Connected: closing B drops `gone`, which no project lists.
        XCTAssertEqual(IntakeGroupStyle.toggling(intakeB, in: [intakeA, gone], listed: [intakeA, intakeB]),
                       [intakeA, intakeB])
        // Opening A again.
        XCTAssertEqual(IntakeGroupStyle.toggling(intakeA, in: [intakeA], listed: [intakeA]), [])
        // Not connected: nothing is pruned.
        XCTAssertEqual(IntakeGroupStyle.toggling(intakeB, in: [gone], listed: nil), [gone, intakeB])
    }

    func testCollapsedLabelSaysWhatTheRowHides() {
        XCTAssertEqual(IntakeRow.collapsedLabel(.init(count: 3, tally: .init(tabs: [.init(activity: "waiting")]))),
                       "3 sessions hidden, 1 session waiting for you")
        XCTAssertEqual(IntakeRow.collapsedLabel(.init(count: 1, tally: .init())), "1 session hidden")
    }
}
