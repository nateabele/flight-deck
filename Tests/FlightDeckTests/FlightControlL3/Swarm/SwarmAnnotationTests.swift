import XCTest
import IntakeKit
@testable import FlightDeck

/// Spec §6. The sidebar is the roster, so everything a swarm row says is derived here, as
/// values, where it can be tested without a window.
@MainActor
final class SwarmAnnotationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private func agent(_ state: SwarmAgentState, task: String? = nil, lastTask: String? = nil,
                       marker: String? = nil) -> SwarmAgentRecord {
        var a = SwarmAgentRecord(session: UUID(), agentName: "BlueLake",
                                 block: SwarmFixtures.block(kind: "snapshot-tests"), lease: nil,
                                 task: task, state: state, stateSince: now)
        a.lastTask = lastTask; a.marker = marker
        return a
    }

    func testTheTaskChipNamesTaskAndKind() {
        let a = SwarmAnnotations.session(agent(.working, task: "fd-3x9"), headroom: nil, contested: false, lastActive: nil, now: now)
        XCTAssertEqual(a.taskChip, "fd-3x9 · snapshot-tests")
        XCTAssertNil(a.marker)
    }

    func testMarkersPerState() {
        func marker(_ a: SwarmAgentRecord) -> String? {
            SwarmAnnotations.session(a, headroom: nil, contested: false, lastActive: nil, now: now).marker
        }
        XCTAssertEqual(marker(agent(.idle)), "waiting")
        XCTAssertEqual(marker(agent(.idle, lastTask: "fd-1")), "done fd-1")
        XCTAssertEqual(marker(agent(.idle, marker: "stuck at start")), "stuck at start")
        XCTAssertEqual(marker(agent(.handedOff)), "handed off →")
        XCTAssertEqual(marker(agent(.done)), "done")
        XCTAssertEqual(marker(agent(.starting)), "starting")
        XCTAssertEqual(marker(agent(.done, marker: SwarmAgentRecord.returnedMarker)), "returned", "its task is not done")
        XCTAssertNil(marker(agent(.done, marker: "tab closed")))
    }

    func testTheMeterShowsOnlyPastSoft() {
        let account = AccountRef(agent: .codex, id: UUID(), label: "Work")
        func meter(_ state: HeadroomState, _ u: Double?) -> Double? {
            SwarmAnnotations.session(agent(.working, task: "t"),
                                     headroom: AccountHeadroom(account: account, worstUtilization: u, state: state, resetsAt: nil),
                                     contested: false, lastActive: nil, now: now).meter
        }
        XCTAssertNil(meter(.underSoft, 0.4))
        XCTAssertEqual(meter(.overSoft, 0.82), 0.82)
        XCTAssertEqual(meter(.overHard, nil), 1)
    }

    func testActiveAgo() {
        XCTAssertNil(SwarmAnnotations.activeAgo(nil, now: now))
        XCTAssertEqual(SwarmAnnotations.activeAgo(now.addingTimeInterval(-20), now: now), "active just now")
        XCTAssertEqual(SwarmAnnotations.activeAgo(now.addingTimeInterval(-240), now: now), "active 4 min ago")
    }

    func testHeaderSummaryText() {
        var record = SwarmRecord(id: UUID(), project: "/p", cap: 3, poolCaps: [:], filter: .allReady, state: .running,
                                 agents: [agent(.working, task: "a"), agent(.working, task: "b"), agent(.starting)],
                                 createdAt: now)
        record.waiting = [WaitingTask(task: "c", reason: "r"), WaitingTask(task: "d", reason: "r")]
        XCTAssertEqual(SwarmAnnotations.header(record, contested: 1).text, "swarm 3/3 · 2 waiting · 1 contested")
        record.state = .paused; record.waiting = []
        let paused = SwarmAnnotations.header(record, contested: 0)
        XCTAssertEqual(paused.text, "swarm paused · 3/3")
        XCTAssertTrue(paused.canResume)
        XCTAssertFalse(paused.canPause)
        record.state = .idle
        XCTAssertFalse(SwarmAnnotations.header(record, contested: 0).canResume, "a parked swarm wakes on its own")
        XCTAssertTrue(SwarmAnnotations.header(record, contested: 0).canPause, "a parked swarm can be paused, as on the phone")
        record.state = .paused
        record.banner = SwarmStore.restartBanner
        XCTAssertEqual(SwarmAnnotations.header(record, contested: 0).chipText, "Swarm paused after restart · Resume")
    }

    /// Nothing runs, and the swarm cannot claim what is ready.
    func testHeaderNamesTheTaskItCannotClaim() {
        func header(_ state: SwarmState, _ tasks: [String], agents: [SwarmAgentRecord] = []) -> String {
            var record = SwarmRecord(id: UUID(), project: "/p", cap: 1, poolCaps: [:], filter: .allReady, state: state,
                                     agents: agents, createdAt: now)
            for task in tasks {
                record.claimFailures[task] = ClaimFailure(reason: "r", revision: nil, wait: 60, until: now)
                record.waiting.append(WaitingTask(task: task, reason: "r"))
            }
            return SwarmAnnotations.header(record, contested: 0).text
        }
        XCTAssertEqual(header(.running, ["fd-1"]), "swarm stalled on fd-1 · 0/1 · 1 waiting")
        XCTAssertEqual(header(.running, ["fd-2", "fd-1"]), "swarm stalled on fd-1 and 1 more · 0/1 · 2 waiting")
        XCTAssertEqual(header(.running, ["fd-1"], agents: [agent(.working, task: "fd-9")]), "swarm 1/1 · 1 waiting")
        XCTAssertEqual(header(.paused, ["fd-1"]), "swarm paused · 0/1 · 1 waiting")
    }

    func testHeaderShowsTimeLeftAndWave() {
        let record = SwarmRecord(id: UUID(), project: "/p", cap: 3, poolCaps: [:], filter: .allReady, state: .running,
                                 agents: [agent(.working, task: "a")], createdAt: now)
        let header = SwarmAnnotations.header(record, contested: 0, eta: TaskGaugeTests.snapshot(paused: false))
        XCTAssertEqual(header.text, "swarm 1/3 · ~1h 45m left · wave 2 of 4")
        XCTAssertEqual(SwarmAnnotations.header(record, contested: 0).text, "swarm 1/3", "no snapshot, no clause")
        let done = SwarmAnnotations.header(record, contested: 0, eta: TaskGaugeTests.snapshot(paused: false, allDone: true))
        XCTAssertFalse(done.text.contains("left"), "nothing left is no time left: \(done.text)")
    }

    func testTheServiceLooksTheSnapshotUpThroughTheIntakeFilter() {
        let rig = SwarmRig()
        let intake = UUID()
        var record = rig.record(state: .running, agents: [rig.agent("BlueLake", state: .working, task: "fx-1")])
        record.filter = .intake(id: intake, tasks: ["fx-1"])
        rig.store.save([record])
        let service = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: nil,
                                   host: rig.host, registry: RoutingCapabilityRegistry([]), clock: nil, now: { rig.now })
        let snapshot = TaskGaugeTests.snapshot(paused: false)
        var asked: [UUID] = []
        let summary = service.headerSummary(project: SwarmFixtures.project, eta: { asked.append($0); return snapshot })
        XCTAssertEqual(asked, [intake])
        XCTAssertTrue(summary?.text.hasSuffix("· ~1h 45m left · wave 2 of 4") == true, summary?.text ?? "nil")
    }

    func testTheServiceAnnotatesOnlySwarmSessions() async {
        let rig = SwarmRig()
        let a = rig.agent("BlueLake", state: .working, task: "fx-1")
        rig.host.activity[a.session] = rig.now.addingTimeInterval(-300)
        rig.store.save([rig.record(state: .paused, agents: [a])])
        let service = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: nil,
                                   host: rig.host, registry: RoutingCapabilityRegistry([]), clock: nil, now: { rig.now })
        XCTAssertEqual(service.annotation(for: a.session, now: rig.now)?.taskChip, "fx-1 · tests")
        XCTAssertEqual(service.annotation(for: a.session, now: rig.now)?.lastActive, "active 5 min ago")
        XCTAssertNil(service.annotation(for: UUID(), now: rig.now))
        service.isContested = { $0 == a.session }
        XCTAssertEqual(service.annotation(for: a.session, now: rig.now)?.contested, true)
        XCTAssertEqual(service.headerSummary(project: SwarmFixtures.project)?.text, "swarm paused · 1/3 · 1 contested")
    }
}
