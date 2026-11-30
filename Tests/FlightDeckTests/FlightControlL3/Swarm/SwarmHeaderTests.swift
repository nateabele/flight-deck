import XCTest
import IntakeKit
@testable import FlightDeck

/// The header row is one combined accessibility element (`ProjectHeaderRow`), so the swarm's
/// summary and banner reach VoiceOver only through its label. (XCUITest reads that label as ""
/// — `TerminalSmokeTests` notes it — so the UI test reads the popover instead.)
@MainActor
final class SwarmHeaderTests: XCTestCase {
    func testTheSummaryAndBannerJoinTheHeaderLabel() {
        let summary = SwarmHeaderSummary(text: "swarm paused · 1/3", banner: SwarmStore.restartBanner, state: .paused)
        XCTAssertEqual(ProjectHeaderRow.swarmAccessibilityParts(summary),
                       ["swarm paused · 1/3", "Swarm paused after restart · Resume"])
        XCTAssertEqual(ProjectHeaderRow.swarmAccessibilityParts(nil), [])
    }

    private func record(waiting: Int = 0) -> SwarmRecord {
        var record = SwarmRecord(id: UUID(), project: "/p", cap: 5, poolCaps: [:], filter: .allReady, state: .running,
                                 agents: [], createdAt: Date(timeIntervalSince1970: 1_790_000_000))
        record.waiting = (0..<waiting).map { WaitingTask(task: "fx-\($0)", reason: "full") }
        return record
    }

    func testHeaderShowsNeedsWaiting() {
        XCTAssertEqual(SwarmAnnotations.header(record(), contested: 0, needsWaiting: 2).text, "swarm 0/5 · 2 needs waiting")
        XCTAssertEqual(SwarmAnnotations.header(record(waiting: 1), contested: 1, needsWaiting: 2).text,
                       "swarm 0/5 · 1 waiting · 2 needs waiting · 1 contested")
    }

    func testSingularNeed() {
        XCTAssertEqual(SwarmAnnotations.header(record(), contested: 0, needsWaiting: 1).text, "swarm 0/5 · 1 need waiting")
    }

    func testZeroHidden() {
        XCTAssertEqual(SwarmAnnotations.header(record(), contested: 0, needsWaiting: 0).text, "swarm 0/5")
        XCTAssertEqual(SwarmAnnotations.header(record(), contested: 0).text, "swarm 0/5")
    }

    func testTheServiceCountsItsCachedOpenNeeds() async throws {
        let rig = SwarmRig()
        rig.backend.needs = [OpenNeed(id: "fx-n1", title: "Key", need: Need(kind: .credential, source: .declared)),
                             OpenNeed(id: "fx-n2", title: "Box", need: Need(kind: .infra, source: .declared))]
        let s = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: FakeSwarmSpawner(),
                             host: rig.host, registry: RoutingCapabilityRegistry([]), clock: nil, now: { [unowned rig] in rig.now })
        s.dependencies = SwarmDependencies(makeRouter: { [router = rig.router] in router }, kinds: rig.kinds,
                                           allocator: rig.allocator, capacity: rig.capacity)
        XCTAssertNotNil(s.launch(project: SwarmFixtures.project, cap: 1, poolCaps: [:], filter: .allReady))
        await s.settle()
        XCTAssertTrue(s.summary(forProject: SwarmFixtures.project)?.text.hasSuffix("2 needs waiting") == true)

        rig.backend.needs = [rig.backend.needs[0]]
        await s.applyProjections([FlywheelObserveService.key(SwarmFixtures.project): FlywheelProjection(
            agents: [], reservations: [], depEdges: [], beadsByID: [:], lanesUnavailable: [])])
        XCTAssertTrue(s.summary(forProject: SwarmFixtures.project)?.text.hasSuffix("1 need waiting") == true)
    }

    func testThePopoverListsWaitingTasksWithReasons() {
        var record = SwarmRecord(id: UUID(), project: "/p", cap: 2, poolCaps: [:], filter: .allReady, state: .running,
                                 agents: [], createdAt: Date(timeIntervalSince1970: 1_790_000_000))
        record.waiting = [WaitingTask(task: "fx-2", reason: "codex-subs is full and nothing else fits")]
        record.unroutable = [WaitingTask(task: "fx-9", reason: "no execution block")]
        XCTAssertEqual(SwarmPopover.lines(for: record),
                       ["fx-2 — codex-subs is full and nothing else fits", "fx-9 — unroutable: no execution block"])
    }
}
