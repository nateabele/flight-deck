import FleetKit
import XCTest

final class IntakeSessionGroupingTests: XCTestCase {
    private let a = UUID(), b = UUID(), c = UUID(), d = UUID(), e = UUID()
    private let intake1 = UUID(), intake2 = UUID(), hidden = UUID()

    func testGroupsFollowIntakeOrderAndKeepSessionOrder() {
        let owner: [UUID: UUID] = [b: intake2, c: intake1, d: intake2, e: hidden]
        let result = IntakeSessionGrouping.group(sessions: [a, b, c, d, e], intakes: [intake1, intake2],
                                                 intakeOf: { owner[$0] })
        XCTAssertEqual(result.groups, [.init(intake: intake1, sessions: [c]), .init(intake: intake2, sessions: [b, d])])
        // An intake with no row (archived, not listed) leaves its sessions loose, in order.
        XCTAssertEqual(result.loose, [a, e])
    }

    func testAnIntakeWithNoSessionsGetsNoGroup() {
        let result = IntakeSessionGrouping.group(sessions: [a], intakes: [intake1], intakeOf: { _ in nil })
        XCTAssertEqual(result.groups, [])
        XCTAssertEqual(result.loose, [a])
    }

    func testIntakeBySessionSkipsReadyTaskSwarmsAndKeepsTheFirstClaim() {
        func agent(_ s: UUID) -> WireSwarmAgent {
            WireSwarmAgent(session: s, task: "fd-1", kind: "claude", model: "opus", accountName: nil, state: "working",
                           marker: nil, contested: false, handoffPending: false)
        }
        let ready = WireSwarm(state: "running", summary: "", banner: nil, agents: [agent(a)], meters: [], waiting: 0)
        let first = WireSwarm(state: "running", summary: "", banner: nil, agents: [agent(b)], meters: [], waiting: 0,
                              id: UUID(), intake: intake1)
        let second = WireSwarm(state: "running", summary: "", banner: nil, agents: [agent(b), agent(c)], meters: [],
                               waiting: 0, id: UUID(), intake: intake2)
        XCTAssertEqual(IntakeSessionGrouping.intakeBySession([ready, first, second]), [b: intake1, c: intake2])
    }

    func testGlyphIsSharedWithThePhone() {
        var s = WireIntakeSummary(id: UUID(), title: "t", state: "released", needsAttention: false, preset: nil,
                                  createdAt: Date())
        s.execution = "executing"
        XCTAssertEqual(s.glyph, IntakeGlyph(symbol: "bolt.fill", tone: .live))
        s.execution = "blocked"
        XCTAssertEqual(s.glyph, IntakeGlyph(symbol: "hand.raised.fill", tone: .attention))
    }

    /// Orange means the person is needed, so a landing that goes on by itself is neutral.
    func testALandingHasItsOwnGlyphAndIsOrangeOnlyWhenItNeedsYou() {
        var s = WireIntakeSummary(id: UUID(), title: "t", state: "released", needsAttention: false, createdAt: Date(),
                                  execution: "landing")
        XCTAssertEqual(s.glyph, IntakeGlyph(symbol: "airplane.arrival", tone: .quiet))
        s.landingNeedsYou = false
        XCTAssertEqual(s.glyph, IntakeGlyph(symbol: "airplane.arrival", tone: .quiet))
        s.landingNeedsYou = true
        XCTAssertEqual(s.glyph, IntakeGlyph(symbol: "airplane.arrival", tone: .attention))
    }

    /// The checkmark says finished, and a value from a newer Mac does not: only `completed` does.
    func testAnExecutionThisBuildDoesNotKnowDrawsAsRunning() {
        var s = WireIntakeSummary(id: UUID(), title: "t", state: "released", needsAttention: false, createdAt: Date(),
                                  execution: "from a newer Mac")
        XCTAssertEqual(s.glyph, IntakeGlyph(symbol: "bolt.fill", tone: .live))
        s.execution = "completed"
        XCTAssertEqual(s.glyph, IntakeGlyph(symbol: "checkmark", tone: .quiet))
        s.execution = nil
        XCTAssertEqual(s.glyph, IntakeGlyph(symbol: "checkmark", tone: .quiet), "no tasks to follow, or an older Mac")
    }

    func testTheMacsStampsWinOverTheLiveSwarm() {
        var summary = WireIntakeSummary(id: intake2, title: "t", state: "released", needsAttention: false, createdAt: Date())
        summary.sessions = [a, c]
        let live = WireSwarm(state: "running", summary: "", banner: nil,
                             agents: [WireSwarmAgent(session: b, task: nil, kind: "k", model: "m", accountName: nil,
                                                     state: "working", marker: nil, contested: false, handoffPending: false),
                                      WireSwarmAgent(session: c, task: nil, kind: "k", model: "m", accountName: nil,
                                                     state: "working", marker: nil, contested: false, handoffPending: false)],
                             meters: [], waiting: 0, id: UUID(), intake: intake1)
        XCTAssertEqual(IntakeSessionGrouping.intakeBySession([live], intakes: [summary]), [a: intake2, b: intake1, c: intake2])
    }

    func testAnOlderMacsSummaryWithoutSessionsStillDecodes() throws {
        let summary = WireIntakeSummary(id: intake1, title: "t", state: "released", needsAttention: false, createdAt: Date())
        let decoded = try JSONDecoder().decode(WireIntakeSummary.self, from: JSONEncoder().encode(summary))
        XCTAssertNil(decoded.sessions)
    }
}
