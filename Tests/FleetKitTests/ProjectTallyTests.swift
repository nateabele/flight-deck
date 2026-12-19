import FleetKit
import XCTest

/// What a closed project says, for the Mac's sidebar and the phone's list alike.
final class ProjectTallyTests: XCTestCase {
    private func session(_ activity: String?, unread: Bool = false, id: UUID = UUID()) -> WireSession {
        WireSession(id: id, title: "t", agent: "claude", activity: activity, isUnread: unread)
    }
    private func intake(_ state: String, attention: Bool = false, threads: Int? = nil, id: UUID = UUID()) -> WireIntakeSummary {
        var s = WireIntakeSummary(id: id, title: "p", state: state, needsAttention: attention, createdAt: Date())
        s.threadsNeedingYou = threads
        return s
    }
    private func swarm(banner: String? = nil, intake: UUID? = nil, agents: [UUID] = [], id: UUID? = UUID()) -> WireSwarm {
        WireSwarm(state: "running", summary: "swarm 0/16 · 21 needs waiting", banner: banner,
                  agents: agents.map { WireSwarmAgent(session: $0, task: nil, kind: "ui", model: "m", accountName: nil,
                                                      state: "idle", marker: nil, contested: false, handoffPending: false) },
                  meters: [], waiting: 0, id: id, intake: intake)
    }
    private func project(_ sessions: [WireSession], intakes: [WireIntakeSummary]? = nil, swarms: [WireSwarm]? = nil) -> WireProject {
        WireProject(id: UUID(), name: "p", path: "/p", isCollapsed: true, sessions: sessions, intakes: intakes, swarms: swarms)
    }

    func testEachTabIsCountedOnceInItsLoudestBucket() {
        var answerless = session("waiting"); answerless.answerless = true
        var failed = session("idle", unread: true); failed.apiError = SessionAPIError(status: 529)
        var retrying = session("busy"); retrying.apiError = SessionAPIError(status: 529, nextRetryAt: Date())
        let tally = ProjectTally(project([session("waiting", unread: true), session("busy", unread: true), answerless,
                                          failed, retrying, session("idle", unread: true), session(nil, unread: true),
                                          session("idle"), session(nil)]))
        XCTAssertEqual(tally.waitingTabs, 1)
        XCTAssertEqual(tally.failedTabs, 1)
        XCTAssertEqual(tally.working, 3, "busy, retrying, and waiting on nothing you can answer")
        XCTAssertEqual(tally.unread, 2)
        XCTAssertEqual(tally.needsYou, 2)
    }

    func testAProjectOfReadIdleTabsSaysNothing() {
        let tally = ProjectTally(project((0..<19).map { _ in session("idle") }, swarms: [swarm()]))
        XCTAssertTrue(tally.isEmpty, "neither the tab count nor an idle swarm is a reason to open it")
        XCTAssertNil(tally.needsYouSymbol)
        XCTAssertEqual(tally.words, [])
    }

    func testASwarmsFinishedAgentsAreNotUnread() {
        let live = UUID(), stamped = UUID(), loose = UUID(), mine = UUID(), plan = UUID()
        var released = intake("released", id: plan); released.sessions = [stamped]
        let tally = ProjectTally(project([live, stamped, loose, mine].map { session("idle", unread: true, id: $0) },
                                         intakes: [released], swarms: [swarm(intake: plan, agents: [live]), swarm(agents: [loose])]))
        XCTAssertEqual(tally.unread, 1)
    }

    func testPlansCountByTheMacsRuleAndByAsksDue() {
        let tally = ProjectTally(project([], intakes: [intake("review", attention: true), intake("released", threads: 2),
                                                       intake("shaping"), intake("triaging"), intake("released")]))
        XCTAssertEqual(tally.plans, 2)
        XCTAssertEqual(tally.working, 2)
        XCTAssertEqual(tally.needsYouSymbol, "list.bullet.clipboard.fill")
    }

    func testAStoppedSwarmCountsOnceWithItsPlan() {
        let asking = UUID(), quiet = UUID(), refused = UUID()
        let p = project([], intakes: [intake("released", attention: true, id: asking), intake("released", id: quiet)],
                        swarms: [swarm(banner: "Paused: Work hit its limit", intake: asking),
                                 swarm(banner: "Paused: Work hit its limit", intake: quiet), swarm(id: refused)])
        XCTAssertEqual(ProjectTally(p).swarms, 1, "the first plan already says it needs you")
        XCTAssertEqual(ProjectTally(p, failed: [refused]).swarms, 2, "a refused pause must not vanish with the card")
    }

    func testAnOlderMacsOneSummedSwarmIsKeyedByItsProject() {
        var p = project([])
        p.swarm = swarm(id: nil)
        XCTAssertTrue(ProjectTally(p).isEmpty)
        XCTAssertEqual(ProjectTally(p, failed: [p.id]).swarms, 1)
    }

    func testAWaitingTabsMarkWinsTheBadge() {
        var tally = ProjectTally()
        tally.swarms = 1
        XCTAssertEqual(tally.needsYouSymbol, "exclamationmark")
        tally.plans = 3
        tally.waitingTabs = 1
        XCTAssertEqual(tally.needsYouSymbol, "questionmark")
        tally.working = 1
        tally.unread = 6
        XCTAssertEqual(tally.words, ["1 session waiting for you", "3 plans need you", "1 swarm needs you", "1 working", "6 unread"])
    }
}
