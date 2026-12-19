import AppKit
import XCTest
@testable import FlightDeck

@MainActor
final class ProjectCollapseTests: XCTestCase {
    private func makeStore() -> (SessionStore, SessionPersistenceTests.FakePersistence) {
        let persistence = SessionPersistenceTests.FakePersistence()
        return (SessionStore(provider: nil, persistence: persistence), persistence)
    }

    func testTheTallyCountsTabsByWhatTheyAreDoing() {
        let (store, _) = makeStore()
        let url = URL(fileURLWithPath: "/w/a", isDirectory: true)
        let ids = (0..<4).map { _ in store.newSession(in: url).id }
        store.applyRegistryForTesting([
            ids[0]: .init(activity: .busy, subagentCount: 4), ids[1]: .init(activity: .waiting),
            ids[2]: .init(activity: .idle),
        ])

        let tally = store.tally(for: store.repos[0])
        XCTAssertEqual(tally.waitingTabs, 1)
        XCTAssertEqual(tally.working, 1, "a tab counts once, whatever its subagents")
        XCTAssertEqual(tally.unread, 0)
    }

    func testAnIdleOrEmptyProjectSaysNothing() {
        let (store, _) = makeStore()
        let session = store.newSession(in: URL(fileURLWithPath: "/w/a", isDirectory: true))
        store.applyRegistryForTesting([session.id: .init(activity: .idle)])
        XCTAssertTrue(store.tally(for: store.repos[0]).isEmpty)
        store.closeSession(session.id)
        XCTAssertTrue(store.tally(for: store.repos[0]).isEmpty)
    }

    func testUnreadTabsCountExceptASwarmsAgents() {
        let persistence = SessionPersistenceTests.FakePersistence()
        let store = SessionStore(provider: nil, persistence: persistence)
        let url = URL(fileURLWithPath: "/w/a", isDirectory: true)
        let mine = store.newSession(in: url).id, agent = store.newSession(in: url).id
        store.newSession(in: url)
        store.applyRegistryForTesting([mine: .init(activity: .idle), agent: .init(activity: .idle)])
        store.markUnread(mine)
        store.markUnread(agent)
        XCTAssertEqual(store.tally(for: store.repos[0]).unread, 2)

        store.setSessionIntakes([agent: UUID()])
        XCTAssertEqual(store.tally(for: store.repos[0]).unread, 1, "an agent's work is read through its intake")
    }

    func testOpeningTheNeedsYouBadgeShowsTheTabThatWaits() {
        let (store, _) = makeStore()
        let url = URL(fileURLWithPath: "/w/a", isDirectory: true)
        store.newSession(in: url)
        let waiting = store.newSession(in: url).id
        store.newSession(in: url)
        let project = store.repos[0].id
        store.setCollapsed(true, forProjectAt: project)
        XCTAssertFalse(store.openWaitingSession(in: store.repos[0]), "no tab waits: the badge is a plan's")
        XCTAssertTrue(store.repos[0].isCollapsed)

        store.applyRegistryForTesting([waiting: .init(activity: .waiting)])
        store.selectProject(project)
        XCTAssertTrue(store.openWaitingSession(in: store.repos[0]))
        XCTAssertEqual(store.selectedSessionID, waiting)
        XCTAssertNil(store.selectedProjectID)
        XCTAssertFalse(store.repos[0].isCollapsed)
    }

    /// A background command is not in the tally, but hover and VoiceOver still say it, so the flag
    /// must survive every tab going idle.
    func testCollapsedProjectWithOnlyIdleBackgroundWorkStillSurfacesTheFlag() {
        let persistence = SessionPersistenceTests.FakePersistence()
        let id = UUID()
        persistence.stored = SessionSnapshot(
            sessions: [.init(
                id: id, title: "a", workingDirectory: "/w/a",
                activity: "idle", hasBackgroundWork: true
            )],
            projects: [.init(path: "/w/a", isCollapsed: true)],
            sessionCounter: 1
        )
        let store = SessionStore(provider: nil, persistence: persistence)

        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        let project = store.repos[0].id

        XCTAssertTrue(store.tally(for: store.repos[0]).isEmpty)
        XCTAssertTrue(store.projectHasBackgroundWork(forProjectAt: project))
    }

    func testProjectHasBackgroundWorkIsFalseWithNoBackgroundSessions() {
        let (store, _) = makeStore()
        let a = store.newSession(in: URL(fileURLWithPath: "/w/a", isDirectory: true))
        let project = store.repos[0].id
        store.applyRegistryForTesting([a.id: .init(activity: .busy)])

        XCTAssertFalse(store.projectHasBackgroundWork(forProjectAt: project))
    }

    func testSetCollapsedTogglesAndPersists() {
        let (store, persistence) = makeStore()
        store.newSession(in: URL(fileURLWithPath: "/w/a", isDirectory: true))
        let project = store.repos[0].id
        let before = persistence.saveCount

        store.setCollapsed(true, forProjectAt: project)

        XCTAssertTrue(store.repos[0].isCollapsed)
        XCTAssertGreaterThan(persistence.saveCount, before)
    }

    func testCollapsedProjectContributesOnlyItsHeaderRow() {
        let (store, _) = makeStore()
        store.newSession(in: URL(fileURLWithPath: "/w/a", isDirectory: true))
        store.newSession(in: URL(fileURLWithPath: "/w/a", isDirectory: true))
        let project = store.repos[0].id

        XCTAssertEqual(store.sidebarRows.count, 3)
        store.setCollapsed(true, forProjectAt: project)
        XCTAssertEqual(store.sidebarRows, [.project(project)])
    }

    func testACollapsedEmptyProjectHasNoPlaceholder() {
        let (store, _) = makeStore()
        let session = store.newSession(in: URL(fileURLWithPath: "/w/a", isDirectory: true))
        let project = store.repos[0].id
        store.closeSession(session.id)
        store.setCollapsed(true, forProjectAt: project)

        XCTAssertEqual(store.sidebarRows, [.project(project)])
    }

    // MARK: - Un-collapsing when a session lands (merge-gating fix)

    /// `newSession` is the only place a session can land in an already-collapsed project
    /// (⌘N, a context-menu "New Session", a folder drop onto a known project, or
    /// `moveSession`/registry-driven moves — all funnel through here or through
    /// `moveSession`). Without this, the sidebar shows nothing for the new row.
    func testNewSessionInACollapsedProjectExpandsItAndTheNewRowIsVisible() {
        let (store, _) = makeStore()
        let url = URL(fileURLWithPath: "/w/a", isDirectory: true)
        let first = store.newSession(in: url)
        let project = store.repos[0].id
        store.setCollapsed(true, forProjectAt: project)
        XCTAssertTrue(store.repos[0].isCollapsed)

        let created = store.newSession(in: url)

        XCTAssertFalse(store.repos[0].isCollapsed)
        XCTAssertTrue(store.sidebarRows.contains(.session(created.id, project: project)))
        _ = first
    }

    func testMoveSessionIntoACollapsedDestinationExpandsIt() {
        let (store, _) = makeStore()
        store.titleResolver = { _, _, done in done(nil) }
        let a = store.newSession(in: URL(fileURLWithPath: "/w/a", isDirectory: true))
        store.newSession(in: URL(fileURLWithPath: "/w/b", isDirectory: true))
        let destination = store.repos.first { $0.url.lastPathComponent == "b" }!.id
        store.setCollapsed(true, forProjectAt: destination)
        XCTAssertTrue(store.repos.first { $0.id == destination }!.isCollapsed)

        store.moveSession(a.id, toProjectAt: URL(fileURLWithPath: "/w/b", isDirectory: true))

        XCTAssertFalse(store.repos.first { $0.id == destination }!.isCollapsed)
        XCTAssertTrue(store.sidebarRows.contains(.session(a.id, project: destination)))
    }

    /// The regression guard: `restore()` calls `insertSession` directly, not `newSession`,
    /// precisely so a persisted collapsed project stays collapsed across a relaunch. If this
    /// ever regresses — e.g. by moving the un-collapse from `newSession` into `insertSession`
    /// — every restored collapsed project would spring open on launch.
    func testRestoreDoesNotExpandAProjectRecordedAsCollapsed() {
        let persistence = SessionPersistenceTests.FakePersistence()
        persistence.stored = SessionSnapshot(
            sessions: [.init(id: UUID(), title: "a", workingDirectory: "/w/a")],
            projects: [.init(path: "/w/a", isCollapsed: true)],
            sessionCounter: 1
        )
        let store = SessionStore(provider: nil, persistence: persistence)

        XCTAssertTrue(store.restore(directoryExists: { _ in true }))

        XCTAssertTrue(store.repos[0].isCollapsed)
        XCTAssertEqual(store.sidebarRows, [.project(store.repos[0].id)])
    }

    // MARK: - ←/→ on a selected project header

    func testSetSelectedProjectCollapsedActsOnTheSelectedProject() {
        let (store, _) = makeStore()
        store.newSession(in: URL(fileURLWithPath: "/w/a", isDirectory: true))
        store.newSession(in: URL(fileURLWithPath: "/w/b", isDirectory: true))
        let b = store.repos[1].id
        store.selectProject(b)

        XCTAssertTrue(store.setSelectedProjectCollapsed(true))
        XCTAssertTrue(store.repos[1].isCollapsed)
        XCTAssertFalse(store.repos[0].isCollapsed, "only the selected project collapses")

        XCTAssertTrue(store.setSelectedProjectCollapsed(false))
        XCTAssertFalse(store.repos[1].isCollapsed)
    }

    func testSetSelectedProjectCollapsedStillClaimsTheKeyWhenAlreadyInThatState() {
        let (store, _) = makeStore()
        store.newSession(in: URL(fileURLWithPath: "/w/a", isDirectory: true))
        store.selectProject(store.repos[0].id)

        // Already expanded: → is a no-op, but it is still the sidebar's key, not a beep.
        XCTAssertTrue(store.setSelectedProjectCollapsed(false))
        XCTAssertFalse(store.repos[0].isCollapsed)
    }

    func testSetSelectedProjectCollapsedDeclinesWithNoProjectSelected() {
        let (store, _) = makeStore()
        store.newSession(in: URL(fileURLWithPath: "/w/a", isDirectory: true))

        // A session is selected, not a project: the arrow must fall through untouched.
        XCTAssertFalse(store.setSelectedProjectCollapsed(true))
        XCTAssertFalse(store.repos[0].isCollapsed)
    }

    func testArrowCollapseIntentMapsBareLeftAndRight() {
        // Arrow keys always carry `.numericPad` and `.function`; those must not disqualify them.
        let arrowFlags: NSEvent.ModifierFlags = [.numericPad, .function]
        XCTAssertEqual(SidebarInputMonitor.arrowCollapseIntent(keyCode: 123, modifiers: arrowFlags), true)
        XCTAssertEqual(SidebarInputMonitor.arrowCollapseIntent(keyCode: 124, modifiers: arrowFlags), false)
        XCTAssertEqual(SidebarInputMonitor.arrowCollapseIntent(keyCode: 123, modifiers: []), true)
    }

    func testArrowCollapseIntentIgnoresChordsAndOtherKeys() {
        let arrowFlags: NSEvent.ModifierFlags = [.numericPad, .function]
        // ⌃⌘←/→ is tab history (`TabNavigationCommands`); ⌥/⇧ arrows are someone else's too.
        XCTAssertNil(SidebarInputMonitor.arrowCollapseIntent(keyCode: 123, modifiers: arrowFlags.union([.command, .control])))
        XCTAssertNil(SidebarInputMonitor.arrowCollapseIntent(keyCode: 124, modifiers: arrowFlags.union(.option)))
        XCTAssertNil(SidebarInputMonitor.arrowCollapseIntent(keyCode: 123, modifiers: arrowFlags.union(.shift)))
        XCTAssertNil(SidebarInputMonitor.arrowCollapseIntent(keyCode: 125, modifiers: arrowFlags), "↓ stays the table's")
        XCTAssertNil(SidebarInputMonitor.arrowCollapseIntent(keyCode: 36, modifiers: []))
    }
}
