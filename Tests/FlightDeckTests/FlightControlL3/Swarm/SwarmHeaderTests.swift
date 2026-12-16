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

    private func record(cap: Int, active: Int, intake: UUID) -> SwarmRecord {
        var record = SwarmRecord(id: UUID(), project: "/p", cap: cap, poolCaps: [:], filter: .intake(id: intake, tasks: ["t"]),
                                 state: .running, agents: [], createdAt: Date(timeIntervalSince1970: 1_790_000_000))
        record.agents = (0..<active).map { SwarmAgentRecord(session: UUID(), agentName: "a\($0)", block: SwarmFixtures.block(), lease: nil,
                                                             task: "t\($0)", state: .working, stateSince: SwarmFixtures.at) }
        return record
    }

    private func headers(_ records: [SwarmRecord]) -> [(record: SwarmRecord, header: SwarmHeaderSummary)] {
        records.map { ($0, SwarmAnnotations.header($0, contested: 0)) }
    }

    func testTwoSwarmsSumInTheProjectHeader() throws {
        let both = headers([record(cap: 5, active: 3, intake: UUID()), record(cap: 7, active: 4, intake: UUID())])
        XCTAssertEqual(SwarmAnnotations.projectSummary(both), "2 swarms · 7/12 agents")
        let header = try XCTUnwrap(ProjectSwarmHeader(both))
        XCTAssertEqual(header.summary.text, "2 swarms · 7/12 agents")
        XCTAssertTrue(header.isSeveral)
    }

    func testOneSwarmKeepsItsOwnHeader() throws {
        let one = record(cap: 5, active: 3, intake: UUID())
        let header = try XCTUnwrap(ProjectSwarmHeader(headers([one])))
        XCTAssertEqual(header.summary.text, SwarmAnnotations.header(one, contested: 0).text)
        XCTAssertFalse(header.isSeveral)
        XCTAssertNil(ProjectSwarmHeader([]))
    }

    func testTheServiceHeaderCoversEveryLiveSwarmInTheProject() async throws {
        let rig = SwarmRig()
        let s = service(rig)
        XCTAssertNil(s.projectHeader(project: SwarmFixtures.project))
        XCTAssertNotNil(s.launch(project: SwarmFixtures.project, cap: 2, poolCaps: [:], filter: .intake(id: UUID(), tasks: ["t1"])))
        XCTAssertNotNil(s.launch(project: SwarmFixtures.project, cap: 3, poolCaps: [:], filter: .intake(id: UUID(), tasks: ["t2"])))
        let header = try XCTUnwrap(s.projectHeader(project: SwarmFixtures.project))
        XCTAssertEqual(header.count, 2)
        XCTAssertTrue(header.summary.text.hasPrefix("2 swarms · "))
        XCTAssertTrue(header.summary.text.hasSuffix("/5 agents"))
        await s.settle()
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

    private let key = FlywheelObserveService.key(SwarmFixtures.project)

    private func service(_ rig: SwarmRig) -> SwarmService {
        let s = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: FakeSwarmSpawner(),
                             host: rig.host, registry: RoutingCapabilityRegistry([]), clock: nil, now: { [rig] in rig.now })
        s.dependencies = SwarmDependencies(makeRouter: { [router = rig.router] in router }, kinds: rig.kinds,
                                           allocator: rig.allocator, capacity: rig.capacity)
        return s
    }

    private func projection(_ edges: [(String, String)], unavailable: Set<String> = []) -> FlywheelProjection {
        FlywheelProjection(agents: [], reservations: [],
                           depEdges: edges.map { .init(from: $0.0, to: $0.1, kind: .dependency) },
                           beadsByID: [:], lanesUnavailable: unavailable)
    }

    private func needs(_ ids: String...) -> [OpenNeed] {
        ids.map { OpenNeed(id: $0, title: $0, need: Need(kind: .credential, source: .declared)) }
    }

    func testBeforeTheFirstProjectionEveryOpenNeedCounts() async throws {
        let rig = SwarmRig()
        rig.backend.needs = needs("fx-n1", "fx-n2")
        let s = service(rig)
        XCTAssertNotNil(s.launch(project: SwarmFixtures.project, cap: 1, poolCaps: [:], filter: .allReady))
        await s.settle()
        XCTAssertTrue(s.headerSummary(project: SwarmFixtures.project)?.text.hasSuffix("2 needs waiting") == true)
    }

    func testOnlyNeedsWithAnOpenDependentCount() async throws {
        let rig = SwarmRig()
        rig.backend.needs = needs("fx-n1", "fx-n2", "fx-n3")
        rig.backend.statuses["fx-closed"] = TaskStatusReading(status: "closed", assignee: nil)
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "open", assignee: nil)
        let s = service(rig)
        XCTAssertNotNil(s.launch(project: SwarmFixtures.project, cap: 1, poolCaps: [:], filter: .allReady))
        // fx-1 (open) waits on n1; only a closed task waits on n2; nothing waits on n3.
        await s.applyProjections([key: projection([("fx-1", "fx-n1"), ("fx-closed", "fx-n2")])])
        XCTAssertEqual(s.needBlockers(forProject: SwarmFixtures.project), ["fx-n1": ["fx-1"]])
        XCTAssertTrue(s.headerSummary(project: SwarmFixtures.project)?.text.hasSuffix("1 need waiting") == true)
    }

    func testARefreshReadsStatusesOnceHoweverManyDependentsAndNotAtAllWithoutNeeds() async throws {
        let rig = SwarmRig()
        rig.backend.needs = needs("fx-n1")
        let tasks = (1...5).map { "fx-\($0)" }
        for t in tasks { rig.backend.statuses[t] = TaskStatusReading(status: t == "fx-5" ? "closed" : "open", assignee: nil) }
        let s = service(rig)
        await s.applyProjections([key: projection(tasks.map { ($0, "fx-n1") })])
        XCTAssertEqual(rig.backend.openNeedsCalls, 1)
        XCTAssertEqual(rig.backend.statusListCalls, 1, "one batched status read for five dependents")
        XCTAssertEqual(rig.backend.statusCalls, 0, "no per-task br show")
        XCTAssertEqual(s.needBlockers(forProject: SwarmFixtures.project)["fx-n1"], ["fx-1", "fx-2", "fx-3", "fx-4"])

        rig.backend.needs = []
        await s.applyProjections([key: projection(tasks.map { ($0, "fx-n1") })])
        XCTAssertEqual(rig.backend.openNeedsCalls, 2)
        XCTAssertEqual(rig.backend.statusListCalls, 1, "no open needs, no status read")
    }

    func testAnUnavailableDependencyLaneFallsBackToAllOpenNeeds() async throws {
        let rig = SwarmRig()
        rig.backend.needs = needs("fx-n1", "fx-n2")
        let s = service(rig)
        await s.applyProjections([key: projection([], unavailable: ["depEdges"])])
        XCTAssertEqual(s.needsWaiting(forProject: SwarmFixtures.project), 2)
    }

    func testProjectsWithNoSwarmAreRefreshedToo() async throws {
        let rig = SwarmRig()
        rig.backend.needs = needs("fx-n1")
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "open", assignee: nil)
        let s = service(rig)
        XCTAssertNil(s.newestRecord(project: SwarmFixtures.project))
        await s.applyProjections([key: projection([("fx-1", "fx-n1")])])
        XCTAssertEqual(s.needBlockers(forProject: SwarmFixtures.project), ["fx-n1": ["fx-1"]])
    }

    /// A read of the needs that ends after the one for a newer report leaves what that one showed: the read
    /// for an older report, and the one a launch makes before there is any report.
    func testAnOlderReadOfTheNeedsThatEndsLastChangesNothing() async throws {
        let starts: [(String, (SwarmService) -> Void)] = [
            ("an older report", { [unowned self] in $0.projectionsChanged([self.key: self.projection([("fx-1", "fx-n1")])]) }),
            ("a launch", { _ = $0.launch(project: SwarmFixtures.project, cap: 1, poolCaps: [:], filter: .allReady) }),
        ]
        for (name, start) in starts {
            let rig = SwarmRig()
            rig.backend.statuses["fx-1"] = TaskStatusReading(status: "open", assignee: nil)
            let s = service(rig)
            var held: CheckedContinuation<Void, Never>?, calls = 0
            rig.backend.onOpenNeeds = {
                calls += 1
                if calls == 1 { await withCheckedContinuation { held = $0 } }
            }
            start(s)
            for _ in 0..<100_000 where held == nil { await Task.yield() }
            XCTAssertNotNil(held, name)
            rig.backend.needs = needs("fx-n2")
            await s.applyProjections([key: projection([("fx-1", "fx-n2")])])
            XCTAssertEqual(s.needBlockers(forProject: SwarmFixtures.project), ["fx-n2": ["fx-1"]], name)
            rig.backend.needs = needs("fx-n1")       // what the older read finds
            held?.resume()
            await s.settle()
            XCTAssertEqual(s.needBlockers(forProject: SwarmFixtures.project), ["fx-n2": ["fx-1"]], name)
            XCTAssertEqual(s.needItems(forProject: SwarmFixtures.project).map(\.title), ["fx-n2"], name)
        }
    }

    /// Final review F6: the header's Needs popover lists the open needs with their titles and
    /// dependents, from the same refresh the count comes from; a need settled from it leaves the
    /// list and the count at once.
    func testNeedItemsComeFromTheCachedRefresh() async throws {
        let rig = SwarmRig()
        rig.backend.needs = [OpenNeed(id: "fx-n1", title: "OpenAI key", need: Need(kind: .credential, source: .declared))]
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "open", assignee: nil)
        let s = service(rig)
        XCTAssertNotNil(s.launch(project: SwarmFixtures.project, cap: 1, poolCaps: [:], filter: .allReady))
        await s.applyProjections([key: projection([("fx-1", "fx-n1")])])
        let items = s.needItems(forProject: SwarmFixtures.project)
        XCTAssertEqual(items.map(\.title), ["OpenAI key"])
        XCTAssertEqual(items.first?.blocks, ["fx-1"])
        XCTAssertEqual(s.headerSummary(project: SwarmFixtures.project)?.needsSegment, "1 need waiting")

        s.needSettled("fx-n1", project: SwarmFixtures.project)
        XCTAssertEqual(s.needItems(forProject: SwarmFixtures.project), [])
        XCTAssertEqual(s.needsWaiting(forProject: SwarmFixtures.project), 0)
        XCTAssertNil(s.headerSummary(project: SwarmFixtures.project)?.needsSegment)
        await s.settle()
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
