import XCTest
import IntakeKit
@testable import FlightDeck

/// The live wave trigger and the ETA snapshots (spec §8.1): every dep is faked, and live changes
/// come from a real `ReleasedTaskWatcher` whose `read` is a stub, driven by `drain()`.
@MainActor
final class ETACoordinatorTests: XCTestCase {
    /// The fake world the deps read: one intake, its plan, the tracker's graph and the runs.
    @MainActor
    private final class World {
        var intake: Intake
        var plan: ChangeSet
        var idMap: [String: String]
        var graph = GraphSnapshot()
        var logs: [SwarmLogEntry] = []
        var now: Date
        var outcomes: [IntakeService.ReestimateOutcome] = []
        var hold = false
        private var held: [CheckedContinuation<Void, Never>] = []
        private(set) var runs: [Int] = []
        /// What the intake had marked when each run began.
        private(set) var markedAtRun: [Set<Int>] = []
        private(set) var openAtRun: [[String: Bool]] = []
        private(set) var watchers: [ReleasedTaskWatcher] = []
        private(set) var watcherProjects: [String] = []

        init(intake: Intake, plan: ChangeSet, idMap: [String: String], now: Date) {
            self.intake = intake; self.plan = plan; self.idMap = idMap; self.now = now
        }

        func release() {
            hold = false
            held.forEach { $0.resume() }
            held = []
        }

        func deps(project: URL) -> ETACoordinator.Deps {
            ETACoordinator.Deps(
                intake: { [unowned self] id in id == intake.id ? intake : nil },
                taskSet: { [unowned self] _, live in
                    let set = TaskSet(changeSet: plan, graph: nil, live: live, idMap: idMap)
                    return set.nodes.isEmpty ? nil : set
                },
                watchIDs: { [unowned self] _ in Set(idMap.values) },
                watcher: { [unowned self] path, ids in
                    watcherProjects.append(path)
                    let watcher = ReleasedTaskWatcher(project: project, ids: ids, clock: nil, now: { [unowned self] in now },
                                                      read: { [unowned self] in graph })
                    watchers.append(watcher)
                    return watcher
                },
                logs: { [unowned self] _ in [logs] },
                reestimate: { [unowned self] _, _, wave, set, _, isOpen in
                    runs.append(wave)
                    markedAtRun.append(intake.reestimatedWaves)
                    openAtRun.append(Dictionary(uniqueKeysWithValues: set.nodes.compactMap(\.releasedID).map { ($0, isOpen($0)) }))
                    if hold { await withCheckedContinuation { held.append($0) } }
                    return outcomes.isEmpty ? .applied(changed: 1) : outcomes.removeFirst()
                },
                markReestimated: { [unowned self] id, waves in
                    if id == intake.id { intake.reestimatedWaves = waves }
                },
                now: { [unowned self] in now })
        }
    }

    private let t0 = Date(timeIntervalSince1970: 1_790_000_000)
    private var dir: URL!
    private var db: URL!
    private let swarmID = UUID()

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ETACoordinatorTests-\(UUID().uuidString)")
        let beads = dir.appendingPathComponent(".beads")
        try FileManager.default.createDirectory(at: beads, withIntermediateDirectories: true)
        db = beads.appendingPathComponent("beads.db")
        FileManager.default.createFile(atPath: db.path, contents: Data())
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    // MARK: - Fixtures

    /// A chain of tasks, each after the one before (one wave each), with the given estimates.
    private func world(_ estimates: [String: Int?], chain: [String], marked: Set<Int> = []) -> World {
        var ops: [ChangeOp] = chain.map {
            .createBead(NewBead(tempId: $0, title: $0.uppercased(), description: "d", estimateMinutes: estimates[$0] ?? nil))
        }
        ops += zip(chain.dropFirst(), chain).map { .addEdge(from: .new($0), to: .new($1), kind: .blocks) }
        var intake = Intake(projectPath: dir.path, intent: "ship it")
        intake.swarmIDs = [swarmID]
        intake.reestimatedWaves = marked
        let world = World(intake: intake, plan: ChangeSet(graphObservedAt: t0, ops: ops),
                          idMap: Dictionary(uniqueKeysWithValues: chain.map { ($0, "fd-\($0)") }), now: t0)
        world.graph = graph(Dictionary(uniqueKeysWithValues: chain.map { ($0, "open") }))
        return world
    }

    private func graph(_ statuses: [String: String]) -> GraphSnapshot {
        GraphSnapshot(beads: Dictionary(uniqueKeysWithValues: statuses.map {
            ("fd-\($0.key)", BeadSnapshot(id: "fd-\($0.key)", title: $0.key, status: $0.value))
        }))
    }

    private func record(_ world: World, state: SwarmState = .running, filter: SwarmFilter? = nil) -> SwarmRecord {
        SwarmRecord(id: swarmID, project: dir.path, cap: 2, poolCaps: [:],
                    filter: filter ?? .intake(id: world.intake.id, tasks: Array(world.idMap.values)),
                    state: state, agents: [], createdAt: t0)
    }

    /// The tracker moves to `statuses` and the watcher reads it.
    private func change(_ world: World, _ statuses: [String: String]) async throws {
        world.graph = graph(statuses)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(.random(in: 5...50))],
                                              ofItemAtPath: db.path)
        await world.watchers.last?.drain()
        await settle()
    }

    /// Lets the coordinator's run tasks get as far as they can.
    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }

    private func node(_ snapshot: ETASnapshot?, _ id: String) throws -> TaskSet.Node {
        try XCTUnwrap(snapshot?.set.nodes.first { $0.id == "new:\(id)" })
    }

    // MARK: - Snapshots

    func testALiveChangeProducesASnapshotWithAnETA() async throws {
        let world = world(["a": 20, "b": 10], chain: ["a", "b"])
        let s = UUID()
        // a was claimed 5 min ago; its agent got the prompt a minute after the claim.
        world.logs = [SwarmLogEntry(at: t0.addingTimeInterval(-300), kind: .claim, task: "fd-a", session: s),
                      SwarmLogEntry(at: t0.addingTimeInterval(-240), kind: .prompt, task: "fd-a", session: s)]
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world)])
        XCTAssertEqual(world.watcherProjects, [dir.path], "one watcher, on the swarm's project")
        XCTAssertNil(coordinator.snapshots[world.intake.id], "nothing before the first read lands")

        try await change(world, ["a": "in_progress", "b": "open"])
        let snapshot = try XCTUnwrap(coordinator.snapshots[world.intake.id])
        // a has 15 of its 20 left; b queues behind it for 10 + 1 min of overhead.
        XCTAssertEqual(snapshot.result.makespan, 26, accuracy: 0.001)
        XCTAssertEqual(snapshot.computedAt, t0)
        XCTAssertEqual(snapshot.etaAt, t0.addingTimeInterval(26 * 60))
        XCTAssertFalse(snapshot.paused)
        XCTAssertEqual(snapshot.progress.waves, [0, 1])
        XCTAssertEqual(snapshot.progress.displayIndex, 1)
        XCTAssertNil(snapshot.reestimatedAfterWave)
        XCTAssertFalse(snapshot.reestimating)
        XCTAssertEqual(snapshot.badge(try node(snapshot, "a"), now: t0)?.text, "5m / ~20m")
        XCTAssertEqual(snapshot.badge(try node(snapshot, "b"), now: t0)?.text, "~10m")
        XCTAssertEqual(snapshot.tag.count, 24, "a short hex digest")

        // The clock moving alone changes nothing: no read, no new snapshot.
        world.now = t0.addingTimeInterval(120)
        coordinator.sync(records: [record(world)])
        XCTAssertEqual(coordinator.snapshots[world.intake.id], snapshot)
    }

    func testAPausedSwarmHasNoClockETA() async throws {
        let world = world(["a": 20, "b": 10], chain: ["a", "b"])
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world, state: .paused)])
        try await change(world, ["a": "open", "b": "open"])
        let paused = try XCTUnwrap(coordinator.snapshots[world.intake.id])
        XCTAssertTrue(paused.paused)
        XCTAssertNil(paused.etaAt)
        XCTAssertEqual(paused.result.makespan, 32, accuracy: 0.001, "the work left still shows")

        // A resume recomputes from the last read, with no tracker change.
        world.now = t0.addingTimeInterval(600)
        coordinator.sync(records: [record(world, state: .running)])
        let resumed = try XCTUnwrap(coordinator.snapshots[world.intake.id])
        XCTAssertFalse(resumed.paused)
        XCTAssertEqual(resumed.etaAt, world.now.addingTimeInterval(32 * 60))
        XCTAssertNotEqual(resumed.tag, paused.tag, "a pause or resume moves the tag")
        XCTAssertEqual(world.watchers.count, 1, "the same watcher keeps going")
    }

    func testAStoppedSwarmIsDropped() async throws {
        let world = world(["a": 20], chain: ["a"])
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world)])
        try await change(world, ["a": "open"])
        XCTAssertNotNil(coordinator.snapshots[world.intake.id])
        coordinator.sync(records: [record(world, state: .stopped)])
        XCTAssertNil(coordinator.snapshots[world.intake.id])
        try await change(world, ["a": "in_progress"])
        XCTAssertNil(coordinator.snapshots[world.intake.id], "a stopped watcher reads nothing more")
    }

    func testAnAllReadySwarmIsIgnored() async throws {
        let world = world(["a": 20], chain: ["a"])
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world, filter: .allReady)])
        XCTAssertTrue(world.watchers.isEmpty, "no intake, nothing to watch")
        XCTAssertTrue(coordinator.snapshots.isEmpty)
    }

    func testAnIntakeWithoutEstimatesNeverReestimates() async throws {
        let world = world(["a": nil, "b": nil], chain: ["a", "b"])
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world)])
        try await change(world, ["a": "closed", "b": "open"])
        XCTAssertNil(coordinator.snapshots[world.intake.id])
        XCTAssertEqual(world.runs, [])
        XCTAssertEqual(world.intake.reestimatedWaves, [])
    }

    // MARK: - The wave trigger

    func testCompletingAWaveRunsOneReestimateForIt() async throws {
        let world = world(["a": 20, "b": 10], chain: ["a", "b"])
        world.hold = true
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world)])
        try await change(world, ["a": "in_progress", "b": "open"])
        XCTAssertEqual(world.runs, [], "no wave is complete yet")

        var edges: [Bool] = []
        let sink = coordinator.$snapshots.sink { edges.append($0[world.intake.id]?.reestimating ?? false) }
        try await change(world, ["a": "closed", "b": "open"])
        XCTAssertEqual(world.runs, [0])
        XCTAssertEqual(world.markedAtRun, [[0]], "the wave is marked before the run starts")
        XCTAssertEqual(world.openAtRun.first, ["fd-a": false, "fd-b": true])
        XCTAssertEqual(coordinator.snapshots[world.intake.id]?.reestimating, true)
        XCTAssertEqual(coordinator.snapshots[world.intake.id]?.reestimatedAfterWave, 1)
        let running = try XCTUnwrap(coordinator.snapshots[world.intake.id]?.tag)

        try await change(world, ["a": "closed", "b": "in_progress"])
        world.release()
        await settle()
        XCTAssertEqual(world.runs, [0], "the wave fires once")
        XCTAssertEqual(coordinator.snapshots[world.intake.id]?.reestimating, false)
        XCTAssertNotEqual(coordinator.snapshots[world.intake.id]?.tag, running)
        XCTAssertEqual(edges.last, false)
        XCTAssertTrue(edges.contains(true), "a snapshot at the run's start and one at its end")
        sink.cancel()
    }

    func testTwoWavesCompletingTogetherRunOnceForTheHigher() async throws {
        let world = world(["a": 20, "b": 10, "c": 5], chain: ["a", "b", "c"])
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world)])
        try await change(world, ["a": "closed", "b": "closed", "c": "open"])
        XCTAssertEqual(world.runs, [1])
        XCTAssertEqual(world.intake.reestimatedWaves, [0, 1])
        XCTAssertEqual(coordinator.snapshots[world.intake.id]?.reestimatedAfterWave, 2)
    }

    func testARequestDuringARunWaitsAndReplacesAnyPendingOne() async throws {
        let world = world(["a": 20, "b": 10, "c": 5, "d": 5], chain: ["a", "b", "c", "d"])
        world.hold = true
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world)])
        try await change(world, ["a": "closed", "b": "open", "c": "open", "d": "open"])
        try await change(world, ["a": "closed", "b": "closed", "c": "open", "d": "open"])
        try await change(world, ["a": "closed", "b": "closed", "c": "closed", "d": "open"])
        XCTAssertEqual(world.runs, [0], "one run at a time")
        XCTAssertEqual(world.intake.reestimatedWaves, [0, 1, 2], "each wave is marked as it completes")
        world.release()
        await settle()
        XCTAssertEqual(world.runs, [0, 2], "wave 2's request replaced wave 1's")
        XCTAssertEqual(coordinator.snapshots[world.intake.id]?.reestimating, false)
    }

    func testAWaveFiresOnceAcrossARelaunch() async throws {
        let world = world(["a": 20, "b": 10, "c": 5], chain: ["a", "b", "c"], marked: [0])
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world, state: .paused)])
        try await change(world, ["a": "closed", "b": "open", "c": "open"])
        XCTAssertEqual(world.runs, [], "wave 0 already ran before the relaunch")
        XCTAssertEqual(coordinator.snapshots[world.intake.id]?.reestimatedAfterWave, 1)
        try await change(world, ["a": "closed", "b": "closed", "c": "open"])
        XCTAssertEqual(world.runs, [1])
    }

    func testADeferredRunRetriesOnTheNextChange() async throws {
        let world = world(["a": 20, "b": 10], chain: ["a", "b"])
        world.outcomes = [.deferred("no capacity")]
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world)])
        try await change(world, ["a": "closed", "b": "open"])
        XCTAssertEqual(world.runs, [0])
        await settle()
        XCTAssertEqual(world.runs, [0], "a deferred run waits for the next event")
        XCTAssertEqual(coordinator.snapshots[world.intake.id]?.reestimating, false)

        try await change(world, ["a": "closed", "b": "in_progress"])
        XCTAssertEqual(world.runs, [0, 0], "the same wave, again")
        await settle()
        try await change(world, ["a": "closed", "b": "open"])
        coordinator.sync(records: [record(world)])
        await settle()
        XCTAssertEqual(world.runs, [0, 0], "once applied it is done")
    }

    func testADeferredRunRetriesOnTheNextSync() async throws {
        let world = world(["a": 20, "b": 10], chain: ["a", "b"])
        world.outcomes = [.deferred("no capacity")]
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world)])
        try await change(world, ["a": "closed", "b": "open"])
        XCTAssertEqual(world.runs, [0])
        coordinator.sync(records: [record(world)])
        await settle()
        XCTAssertEqual(world.runs, [0, 0])
    }
}
