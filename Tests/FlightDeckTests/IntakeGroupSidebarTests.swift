import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// Agent sessions grouped under their intake in the sidebar: the rows, the reorder rule, and
/// what a closed group stands in for.
@MainActor
final class IntakeGroupSidebarTests: XCTestCase {
    private func repo(_ path: String, sessions: Int) -> Repo {
        Repo(url: URL(fileURLWithPath: path, isDirectory: true),
             sessions: (0..<sessions).map { Session(title: "s\($0)", workingDirectory: path) })
    }

    private let intake1 = UUID(), intake2 = UUID()

    /// [P, I1, s1, s3, I2, s2, s0, s4] — two intakes, then the loose sessions in project order.
    private func fixture() -> (Repo, (Repo) -> [IntakeSessionGrouping.Group]) {
        let a = repo("/w/a", sessions: 5)
        let ids = a.sessions.map(\.id)
        let groups = [IntakeSessionGrouping.Group(intake: intake1, sessions: [ids[1], ids[3]]),
                      IntakeSessionGrouping.Group(intake: intake2, sessions: [ids[2]])]
        return (a, { _ in groups })
    }

    func testAnIntakeRowLeadsItsSessionsAndLooseSessionsFollow() {
        let (a, groups) = fixture()
        let ids = a.sessions.map(\.id)
        XCTAssertEqual(SidebarRow.rows(for: [a], groups: groups), [
            .project(a.id),
            .intake(intake1, project: a.id), .session(ids[1], project: a.id), .session(ids[3], project: a.id),
            .intake(intake2, project: a.id), .session(ids[2], project: a.id),
            .session(ids[0], project: a.id), .session(ids[4], project: a.id),
        ])
    }

    func testACollapsedIntakeKeepsOnlyItsRow() {
        let (a, groups) = fixture()
        let ids = a.sessions.map(\.id)
        XCTAssertEqual(SidebarRow.rows(for: [a], groups: groups, collapsedIntakes: [intake1]), [
            .project(a.id),
            .intake(intake1, project: a.id),
            .intake(intake2, project: a.id), .session(ids[2], project: a.id),
            .session(ids[0], project: a.id), .session(ids[4], project: a.id),
        ])
    }

    func testACollapsedProjectHidesItsIntakesToo() {
        var (a, groups) = fixture()
        a.isCollapsed = true
        XCTAssertEqual(SidebarRow.rows(for: [a], groups: groups), [.project(a.id)])
    }

    func testIntakeRowsHaveTheirOwnIdentity() {
        let project = UUID()
        XCTAssertNotEqual(SidebarRow.intake(project, project: project).id, SidebarRow.project(project).id)
        XCTAssertEqual(SidebarRow.intake(intake1, project: project).projectID, project)
        XCTAssertEqual(SidebarRow.intake(intake1, project: project).identityString, "i:\(intake1.uuidString)")
    }

    // MARK: Reorder

    private func move(_ a: Repo, _ groups: @escaping (Repo) -> [IntakeSessionGrouping.Group],
                      collapsed: Set<UUID> = [], from: Int, to: Int) -> [UUID]? {
        let owner = Dictionary(uniqueKeysWithValues: groups(a).flatMap { g in g.sessions.map { ($0, g.intake) } })
        return SidebarReorder.apply(to: [a], rows: SidebarRow.rows(for: [a], groups: groups, collapsedIntakes: collapsed),
                                    from: IndexSet(integer: from), to: to, intakeOf: { owner[$0] })?.first?.sessions.map(\.id)
    }

    func testASessionReordersInsideItsIntakeAndOthersKeepTheirSlots() {
        let (a, groups) = fixture()
        let ids = a.sessions.map(\.id)
        // Row 3 is s3; row 2 is the first slot of intake1's run.
        XCTAssertEqual(move(a, groups, from: 3, to: 2), [ids[0], ids[3], ids[2], ids[1], ids[4]])
    }

    func testASessionCannotBeDraggedOutOfItsIntake() {
        let (a, groups) = fixture()
        // s1 (row 2) dropped among the loose sessions, or into intake2.
        XCTAssertNil(move(a, groups, from: 2, to: 7))
        XCTAssertNil(move(a, groups, from: 2, to: 6))
    }

    func testTheLastIntakesSessionAndTheLooseOnesAreSeparateRuns() {
        let (a, groups) = fixture()
        // s2 (row 5) is intake2's; s0 (row 6) is loose, with no row between them.
        XCTAssertNil(move(a, groups, from: 5, to: 7))
        XCTAssertNil(move(a, groups, from: 6, to: 5))
    }

    func testALooseSessionCannotBeDraggedIntoAnIntake() {
        let (a, groups) = fixture()
        XCTAssertNil(move(a, groups, from: 6, to: 2))
    }

    func testLooseSessionsReorderAroundGroupedOnes() {
        let (a, groups) = fixture()
        let ids = a.sessions.map(\.id)
        // s4 (row 7) to the top of the loose run (row 6): s0 and s4 trade slots 0 and 4.
        XCTAssertEqual(move(a, groups, from: 7, to: 6), [ids[4], ids[1], ids[2], ids[3], ids[0]])
        // And to the end of the run, the slot one past its last row.
        XCTAssertEqual(move(a, groups, from: 6, to: 8), [ids[4], ids[1], ids[2], ids[3], ids[0]])
    }

    func testAnIntakeRowDoesNotMove() {
        let (a, groups) = fixture()
        XCTAssertNil(move(a, groups, from: 1, to: 7))
    }

    func testLooseSessionsReorderPastACollapsedIntake() {
        let (a, groups) = fixture()
        let ids = a.sessions.map(\.id)
        // [P, I1, I2, s2, s0, s4]: s4 (row 5) to the top of the loose run (row 4).
        XCTAssertEqual(move(a, groups, collapsed: [intake1], from: 5, to: 4), [ids[4], ids[1], ids[2], ids[3], ids[0]])
    }

    func testWithoutIntakesASessionStillMovesAnywhereInItsProject() {
        let a = repo("/w/a", sessions: 3)
        let ids = a.sessions.map(\.id)
        XCTAssertEqual(move(a, { _ in [] }, from: 3, to: 1), [ids[2], ids[0], ids[1]])
    }

    // MARK: Selection

    func testAClosedGroupStandsInForItsSelectedSession() {
        let s = UUID()
        XCTAssertTrue(IntakeGroupRow.standsInForSelection(isCollapsed: true, sessions: [s], selectedSession: s,
                                                          selectedProject: nil))
        XCTAssertFalse(IntakeGroupRow.standsInForSelection(isCollapsed: false, sessions: [s], selectedSession: s,
                                                           selectedProject: nil))
        XCTAssertFalse(IntakeGroupRow.standsInForSelection(isCollapsed: true, sessions: [s], selectedSession: s,
                                                           selectedProject: UUID()))
        XCTAssertFalse(IntakeGroupRow.standsInForSelection(isCollapsed: true, sessions: [s], selectedSession: UUID(),
                                                           selectedProject: nil))
    }

    func testCollapsedStateIsSavedAndForgottenWhenNoLongerNeeded() {
        let defaults = UserDefaults(suiteName: "IntakeGroupSidebarTests-\(UUID().uuidString)")!
        let store = SessionStore(provider: nil, persistence: nil)
        store.intakeCollapseDefaults = defaults
        store.storeCollapsedIntakes([intake1])
        XCTAssertTrue(store.isIntakeCollapsed(intake1))
        XCTAssertEqual(SessionStore.loadCollapsedIntakes(defaults), [intake1])
        store.storeCollapsedIntakes([])
        XCTAssertEqual(SessionStore.loadCollapsedIntakes(defaults), [])
    }

    // MARK: Stamps

    private func agent(_ session: UUID, _ state: SwarmAgentState) -> SwarmAgentRecord {
        SwarmAgentRecord(session: session, agentName: "A", block: SwarmFixtures.block(), lease: nil, task: "t",
                         state: state, stateSince: Date())
    }

    func testEveryAgentOfAnIntakeSwarmIsStampedEvenWhenDoneOrStopped() {
        let working = UUID(), done = UUID(), ready = UUID()
        let stopped = SwarmRecord(id: UUID(), project: "/p", cap: 3, poolCaps: [:], filter: .intake(id: intake1, tasks: []),
                                  state: .stopped, agents: [agent(working, .working), agent(done, .done)], createdAt: Date())
        let readyTasks = SwarmRecord(id: UUID(), project: "/p", cap: 3, poolCaps: [:], filter: .allReady,
                                     state: .running, agents: [agent(ready, .working)], createdAt: Date())
        XCTAssertEqual(SessionStore.intakeStamps(records: [stopped, readyTasks], logs: [:], taskIntakes: [:]),
                       [working: intake1, done: intake1])
    }

    /// A swarm whose record a newer one replaced still has its log: its spawns are placed by the
    /// task each agent claimed, through the intakes' releases.
    func testALogWithoutARecordIsPlacedByItsTasks() {
        let orphan = UUID(), other = UUID(), unknown = UUID()
        let log = [SwarmLogEntry(at: Date(), kind: .launch, detail: "cap 9"),
                   SwarmLogEntry(at: Date(), kind: .spawn, task: "ar-87h", session: orphan),
                   SwarmLogEntry(at: Date(), kind: .claim, task: "ar-b6x", session: other),
                   SwarmLogEntry(at: Date(), kind: .spawn, task: "ar-zzz", session: unknown)]
        XCTAssertEqual(SessionStore.intakeStamps(records: [], logs: [UUID(): log],
                                                 taskIntakes: ["ar-87h": intake2, "ar-b6x": intake1]),
                       [orphan: intake2, other: intake1])
    }

    func testALogWithARecordUsesTheRecordsIntake() {
        let swarm = UUID(), session = UUID()
        let record = SwarmRecord(id: swarm, project: "/p", cap: 3, poolCaps: [:], filter: .intake(id: intake1, tasks: []),
                                 state: .stopped, agents: [], createdAt: Date())
        let log = [SwarmLogEntry(at: Date(), kind: .spawn, task: "ar-87h", session: session)]
        XCTAssertEqual(SessionStore.intakeStamps(records: [record], logs: [swarm: log], taskIntakes: ["ar-87h": intake2]),
                       [session: intake1])
    }

    func testAStampNeverOverwritesOne() {
        let store = SessionStore(provider: nil, persistence: SessionPersistenceTests.FakePersistence())
        let tab = store.newSession(in: URL(fileURLWithPath: "/w/a", isDirectory: true))
        store.setSessionIntakes([tab.id: intake1])
        store.setSessionIntakes([tab.id: intake2])
        XCTAssertEqual(store.repos.first?.sessions.first?.intake, intake1)
    }

    // MARK: The Intakes list's selection

    func testTheSelectionMovesToTheIntakesRowWhenItHasOne() {
        XCTAssertEqual(SessionStore.selectedIntakeRow(projectCollapsed: false, rows: [intake1, intake2],
                                                      listSelection: intake2), intake2)
    }

    func testTheHeaderKeepsTheSelectionWhenTheIntakeHasNoRow() {
        // No sessions here, so no row: nothing selected, the project's header is.
        XCTAssertNil(SessionStore.selectedIntakeRow(projectCollapsed: false, rows: [intake1], listSelection: intake2))
        XCTAssertNil(SessionStore.selectedIntakeRow(projectCollapsed: false, rows: [intake1], listSelection: nil))
        // A collapsed project draws no intake rows.
        XCTAssertNil(SessionStore.selectedIntakeRow(projectCollapsed: true, rows: [intake1], listSelection: intake1))
    }

    func testWithNoIntakeGroupsNothingMovesOffTheHeader() {
        let store = SessionStore(provider: nil, persistence: SessionPersistenceTests.FakePersistence())
        store.newSession(in: URL(fileURLWithPath: "/w/a", isDirectory: true))
        let repo = try! XCTUnwrap(store.repos.first)
        store.selectProject(repo.id)
        XCTAssertNil(store.selectedIntakeRow(in: repo))
        XCTAssertNil(store.selectedIntakeRow())
    }
}
