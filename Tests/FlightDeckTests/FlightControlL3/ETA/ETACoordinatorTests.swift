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
        /// The triage graph the plan was written against: what an outside task comes from.
        var triage: GraphSnapshot?
        var graph = GraphSnapshot()
        var logs: [SwarmLogEntry] = []
        var now: Date
        /// Each run's outcome in turn; `.applied` once they run out. A deferred run never starts,
        /// as `IntakeService.reestimate` defers before its first turn.
        var outcomes: [IntakeService.ReestimateOutcome] = []
        var hold = false
        /// What the scale dep answers: the ratio and the tasks a re-estimate already wrote in agent time.
        var scale = EstimateScale.identity
        var unscaled: Set<String> = []
        /// The wording of every task's estimate: legacy unless a test says otherwise.
        var defaultBasis = EstimateBasis.legacy
        private var held: [CheckedContinuation<Void, Never>] = []
        private(set) var runs: [Int] = []
        private(set) var labels: [Int] = []
        private(set) var inFlight = 0
        private(set) var mostInFlight = 0
        /// What the intake had marked when each run began.
        private(set) var markedAtRun: [Set<Int>] = []
        private(set) var openAtRun: [[String: Bool]] = []
        /// The swarm ids each actuals read asked for.
        private(set) var askedLogs: [[UUID]] = []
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
                    let set = TaskSet(changeSet: plan, graph: triage, live: live, idMap: idMap)
                    return set.nodes.isEmpty ? nil : set
                },
                watchIDs: { [unowned self] _ in Set(idMap.values).union(triage.map { Array($0.beads.keys) } ?? []) },
                watcher: { [unowned self] path, ids in
                    watcherProjects.append(path)
                    let watcher = ReleasedTaskWatcher(project: project, ids: ids, clock: nil, now: { [unowned self] in now },
                                                      read: { [unowned self] in graph })
                    watchers.append(watcher)
                    return watcher
                },
                logs: { [unowned self] ids in
                    askedLogs.append(ids)
                    return [logs]
                },
                reestimate: { [unowned self] request, onStart, isOpen in
                    runs.append(request.wave)
                    labels.append(request.label)
                    markedAtRun.append(intake.reestimatedWaves)
                    openAtRun.append(Dictionary(uniqueKeysWithValues: request.set.nodes.compactMap(\.releasedID).map { ($0, isOpen($0)) }))
                    let outcome = outcomes.isEmpty ? .applied(changed: 1) : outcomes.removeFirst()
                    if case .deferred = outcome { return outcome }
                    onStart()
                    inFlight += 1
                    mostInFlight = max(mostInFlight, inFlight)
                    defer { inFlight -= 1 }
                    if hold { await withCheckedContinuation { held.append($0) } }
                    return outcome
                },
                markReestimated: { [unowned self] id, waves in
                    if id == intake.id { intake.reestimatedWaves = waves }
                },
                noteApplied: { [unowned self] id, label in
                    if id == intake.id { intake.lastReestimatedWave = label }
                },
                etaScale: { [unowned self] _, _ in
                    EstimateScaling(legacy: scale, agentWallTime: .identity, defaultBasis: defaultBasis, unscaled: unscaled)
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
    /// `outside`: the first waits on an existing task, `fd-x`, which takes raw wave 0.
    private func world(_ estimates: [String: Int?], chain: [String], marked: Set<Int> = [],
                       lastLabel: Int? = nil, outside: Bool = false) -> World {
        var ops: [ChangeOp] = chain.map {
            .createBead(NewBead(tempId: $0, title: $0.uppercased(), description: "d", estimateMinutes: estimates[$0] ?? nil))
        }
        ops += zip(chain.dropFirst(), chain).map { .addEdge(from: .new($0), to: .new($1), kind: .blocks) }
        if outside { ops.append(.addEdge(from: .new(chain[0]), to: .existing("fd-x"), kind: .blocks)) }
        var intake = Intake(projectPath: dir.path, intent: "ship it")
        intake.swarmIDs = [swarmID]
        intake.reestimatedWaves = marked
        intake.lastReestimatedWave = lastLabel
        let world = World(intake: intake, plan: ChangeSet(graphObservedAt: t0, ops: ops),
                          idMap: Dictionary(uniqueKeysWithValues: chain.map { ($0, "fd-\($0)") }), now: t0)
        if outside { world.triage = graph(["x": "open"]) }
        world.graph = graph(Dictionary(uniqueKeysWithValues: chain.map { ($0, "open") }))
        return world
    }

    private func graph(_ statuses: [String: String], assignees: [String: String] = [:]) -> GraphSnapshot {
        GraphSnapshot(beads: Dictionary(uniqueKeysWithValues: statuses.map {
            ("fd-\($0.key)", BeadSnapshot(id: "fd-\($0.key)", title: $0.key, status: $0.value, assignee: assignees[$0.key]))
        }))
    }

    private func record(_ world: World, state: SwarmState = .running, filter: SwarmFilter? = nil,
                        id: UUID? = nil) -> SwarmRecord {
        SwarmRecord(id: id ?? swarmID, project: dir.path, cap: 2, poolCaps: [:],
                    filter: filter ?? .intake(id: world.intake.id, tasks: Array(world.idMap.values)),
                    state: state, agents: [], createdAt: t0)
    }

    /// The tracker moves to `statuses` and the watcher reads it.
    private func change(_ world: World, _ statuses: [String: String], assignees: [String: String] = [:]) async throws {
        world.graph = graph(statuses, assignees: assignees)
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

    /// A live change that moves no status, estimate, result or cap (a new holder, an `updated_at`)
    /// publishes nothing: no view redraws and no swarm summary is pushed. The kept snapshot keeps its `etaAt`.
    func testAnAssigneeOnlyLiveChangePublishesNothing() async throws {
        let world = world(["a": 20, "b": 10], chain: ["a", "b"])
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world)])
        try await change(world, ["a": "open", "b": "open"])
        let before = try XCTUnwrap(coordinator.snapshots[world.intake.id])

        var published = 0
        let sink = coordinator.$snapshots.dropFirst().sink { _ in published += 1 }
        try await change(world, ["a": "open", "b": "open"], assignees: ["a": "BlueOtter"])
        XCTAssertEqual(published, 0)
        XCTAssertEqual(coordinator.snapshots[world.intake.id], before)

        try await change(world, ["a": "in_progress", "b": "open"], assignees: ["a": "BlueOtter"])
        XCTAssertEqual(published, 1, "a claim is news")
        sink.cancel()
    }

    /// The swarm being watched counts even before the intake has noted it (`noteSwarmLaunched`).
    func testActualsReadTheWatchedSwarmsLogToo() async throws {
        let world = world(["a": 20], chain: ["a"])
        let earlier = UUID()
        world.intake.swarmIDs = [earlier]
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world)])
        try await change(world, ["a": "open"])
        XCTAssertEqual(world.askedLogs.last, [earlier, swarmID])
        world.intake.swarmIDs = [earlier, swarmID]
        try await change(world, ["a": "in_progress"])
        XCTAssertEqual(world.askedLogs.last, [earlier, swarmID], "once noted, read once")
    }

    func testAParkedSwarmHasNoClockETA() async throws {
        let world = world(["a": 20, "b": 10], chain: ["a", "b"])
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world, state: .idle)])
        try await change(world, ["a": "open", "b": "open"])
        let parked = try XCTUnwrap(coordinator.snapshots[world.intake.id])
        XCTAssertTrue(parked.paused)
        XCTAssertNil(parked.etaAt)
        coordinator.sync(records: [record(world, state: .running)])
        XCTAssertNotEqual(try XCTUnwrap(coordinator.snapshots[world.intake.id]).tag, parked.tag, "waking moves the tag")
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

        // Running to draining is not a pause: nothing is recomputed.
        world.now = t0.addingTimeInterval(1200)
        coordinator.sync(records: [record(world, state: .draining)])
        XCTAssertEqual(coordinator.snapshots[world.intake.id], resumed)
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

    func testAWatchThatCannotStartIsAskedAgainOnlyOnceSomethingChanges() async throws {
        let world = world(["a": 20], chain: ["a"])
        let known = world.intake
        world.intake = Intake(projectPath: dir.path, intent: "someone else's")
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        let intakeID = known.id
        let filter = SwarmFilter.intake(id: intakeID, tasks: ["fd-a"])
        coordinator.sync(records: [record(world, filter: filter)])
        coordinator.sync(records: [record(world, filter: filter)])
        XCTAssertTrue(world.watchers.isEmpty, "an unknown intake has nothing to watch")

        world.intake = known
        coordinator.sync(records: [record(world, filter: filter)])
        XCTAssertEqual(world.watchers.count, 1, "the intake appeared: asked again, and started")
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
        XCTAssertEqual(world.labels, [1])
        XCTAssertEqual(world.markedAtRun, [[0]], "the wave is marked before the run starts")
        XCTAssertEqual(world.openAtRun.first, ["fd-a": false, "fd-b": true])
        XCTAssertEqual(coordinator.snapshots[world.intake.id]?.reestimating, true)
        XCTAssertNil(coordinator.snapshots[world.intake.id]?.reestimatedAfterWave, "not until it applies")
        let running = try XCTUnwrap(coordinator.snapshots[world.intake.id]?.tag)

        try await change(world, ["a": "closed", "b": "in_progress"])
        world.release()
        await settle()
        XCTAssertEqual(world.runs, [0], "the wave fires once")
        XCTAssertEqual(coordinator.snapshots[world.intake.id]?.reestimating, false)
        XCTAssertEqual(coordinator.snapshots[world.intake.id]?.reestimatedAfterWave, 1)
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
        XCTAssertEqual(world.intake.reestimatedWaves, [0], "a wave is marked when its run starts, not before")
        world.release()
        await settle()
        XCTAssertEqual(world.runs, [0, 2], "wave 2's request replaced wave 1's")
        XCTAssertEqual(world.intake.reestimatedWaves, [0, 1, 2], "the run for wave 2 covers the wave below it")
        XCTAssertEqual(coordinator.snapshots[world.intake.id]?.reestimating, false)
    }

    func testARunOutAcrossAStopAndRelaunchIsTheOnlyOne() async throws {
        let world = world(["a": 20, "b": 10, "c": 5], chain: ["a", "b", "c"])
        world.hold = true
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world)])
        try await change(world, ["a": "closed", "b": "open", "c": "open"])
        XCTAssertEqual(world.runs, [0])

        coordinator.sync(records: [record(world, state: .stopped)])
        let relaunched = UUID()
        coordinator.sync(records: [record(world, id: relaunched)])
        XCTAssertEqual(world.watchers.count, 2)
        world.hold = true
        try await change(world, ["a": "closed", "b": "closed", "c": "open"])
        XCTAssertEqual(world.runs, [0], "wave 0's run is still out: wave 1 waits for it")

        world.release()
        await settle()
        XCTAssertEqual(world.runs, [0, 1])
        XCTAssertEqual(world.mostInFlight, 1, "never two runs at once")
    }

    func testAWaveFiresOnceAcrossARelaunch() async throws {
        let world = world(["a": 20, "b": 10, "c": 5], chain: ["a", "b", "c"], marked: [0], lastLabel: 1)
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world, state: .paused)])
        try await change(world, ["a": "closed", "b": "open", "c": "open"])
        XCTAssertEqual(world.runs, [], "wave 0 already ran before the relaunch")
        XCTAssertEqual(coordinator.snapshots[world.intake.id]?.reestimatedAfterWave, 1)
        try await change(world, ["a": "closed", "b": "closed", "c": "open"])
        XCTAssertEqual(world.runs, [1])
    }

    /// An outside blocker takes raw wave 0, so the swarm's first wave is raw wave 1: a person counts
    /// it as the plan does, "Wave 2", and the run's label, the snapshot and the planned count say so.
    func testTheLabelIsThePlannedWaveNumberEvenAfterAnOutsideBlocker() async throws {
        let world = world(["a": 20, "b": 10], chain: ["a", "b"], outside: true)
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world)])
        try await change(world, ["x": "closed", "a": "closed", "b": "open"])
        let snapshot = try XCTUnwrap(coordinator.snapshots[world.intake.id])
        XCTAssertEqual(snapshot.progress.waves, [1, 2])
        XCTAssertEqual(world.runs, [1], "the prompt names the plan's own wave")
        XCTAssertEqual(world.labels, [2])
        XCTAssertEqual(snapshot.reestimatedAfterWave, 2)
        XCTAssertEqual(snapshot.progress.displayIndex, 3, "wave 3 of 3, after wave 2")
        XCTAssertEqual(snapshot.progress.displayCount, 3)
    }

    func testOnlyAnAppliedRunSetsTheLabel() async throws {
        let world = world(["a": 20, "b": 10, "c": 5, "d": 5], chain: ["a", "b", "c", "d"])
        world.outcomes = [.failed("the estimator's answer could not be read"), .deferred("no capacity")]
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world)])
        try await change(world, ["a": "closed", "b": "open", "c": "open", "d": "open"])
        XCTAssertEqual(world.runs, [0])
        XCTAssertNil(world.intake.lastReestimatedWave, "a failed run")
        XCTAssertNil(coordinator.snapshots[world.intake.id]?.reestimatedAfterWave)

        world.now = t0.addingTimeInterval(ReestimateRetry.delays[0])
        try await change(world, ["a": "closed", "b": "closed", "c": "open", "d": "open"])
        XCTAssertEqual(world.runs, [0, 1])
        XCTAssertNil(world.intake.lastReestimatedWave, "a deferred run")
        XCTAssertNil(coordinator.snapshots[world.intake.id]?.reestimatedAfterWave)

        world.now = t0.addingTimeInterval(ReestimateRetry.delays[0] + ETACoordinator.deferredRetry)
        try await change(world, ["a": "closed", "b": "closed", "c": "closed", "d": "open"])
        XCTAssertEqual(world.runs, [0, 1, 2])
        XCTAssertEqual(world.intake.lastReestimatedWave, 3)
        XCTAssertEqual(coordinator.snapshots[world.intake.id]?.reestimatedAfterWave, 3)
    }

    // MARK: - Failed runs

    /// The first Quarry re-estimate died (E2BIG) and was never tried again: the wave had been marked
    /// before it ran and a failure left it marked.
    func testAFailedRunLeavesTheWaveUnmarkedAndRetriesAfterTheBackoff() async throws {
        let world = world(["a": 20, "b": 10], chain: ["a", "b"])
        world.outcomes = [.failed("Codex exited 255: argument list too long")]
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world)])
        try await change(world, ["a": "closed", "b": "open"])
        XCTAssertEqual(world.runs, [0])
        XCTAssertEqual(world.markedAtRun, [[0]])
        XCTAssertEqual(world.intake.reestimatedWaves, [], "a failed wave is not a re-estimated one")
        XCTAssertEqual(coordinator.snapshots[world.intake.id]?.reestimateError, "Codex exited 255: argument list too long")

        world.now = t0.addingTimeInterval(ReestimateRetry.delays[0] - 1)
        try await change(world, ["a": "closed", "b": "in_progress"])
        XCTAssertEqual(world.runs, [0], "inside the backoff nothing is asked")
        XCTAssertEqual(world.intake.reestimatedWaves, [], "and the waiting wave stays unmarked")

        world.now = t0.addingTimeInterval(ReestimateRetry.delays[0])
        try await change(world, ["a": "closed", "b": "open"])
        XCTAssertEqual(world.runs, [0, 0], "the same wave, again")
        XCTAssertEqual(world.intake.reestimatedWaves, [0])
        XCTAssertEqual(world.intake.lastReestimatedWave, 1)
        XCTAssertNil(coordinator.snapshots[world.intake.id]?.reestimateError, "an applied run clears the error")
    }

    func testARunThatKeepsFailingIsTriedAtMostTheBoundedNumberOfTimes() async throws {
        let world = world(["a": 20, "b": 10], chain: ["a", "b"])
        world.outcomes = Array(repeating: .failed("harness would not start"), count: 20)
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world)])
        try await change(world, ["a": "closed", "b": "open"])
        var elapsed = 0.0
        for delay in ReestimateRetry.delays {
            elapsed += delay
            world.now = t0.addingTimeInterval(elapsed)
            coordinator.sync(records: [record(world)])
            await settle()
        }
        XCTAssertEqual(world.runs.count, ReestimateRetry.maxAttempts)
        // Hours of ticks later it is still four runs: no loop, no unbounded spend.
        for tick in 1...50 {
            world.now = t0.addingTimeInterval(elapsed + Double(tick) * 600)
            coordinator.sync(records: [record(world)])
            try await change(world, ["a": "closed", "b": tick.isMultiple(of: 2) ? "open" : "in_progress"])
        }
        XCTAssertEqual(world.runs.count, ReestimateRetry.maxAttempts)
        XCTAssertEqual(world.intake.reestimatedWaves, [0], "given up: the wave is consumed")
        XCTAssertEqual(coordinator.snapshots[world.intake.id]?.reestimateError, "harness would not start",
                       "the last error stays where the bar shows it")
    }

    func testTheErrorShowsOnTheProgressLine() async throws {
        let world = world(["a": 20, "b": 10], chain: ["a", "b"])
        world.outcomes = [.failed("estimator exited 255")]
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world)])
        try await change(world, ["a": "closed", "b": "open"])
        let line = try XCTUnwrap(coordinator.snapshots[world.intake.id]?.progressLine(now: t0))
        XCTAssertTrue(line.contains("re-estimate failed: estimator exited 255"), line)
    }

    // MARK: - The measured scale

    func testTheSnapshotSimulatesTheScaledEstimates() async throws {
        let world = world(["a": 200, "b": 100], chain: ["a", "b"])
        world.scale = EstimateScale(ratio: 0.1, sampleCount: 4)
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world)])
        try await change(world, ["a": "open", "b": "open"])
        // 200 and 100 minutes planned, a tenth of each, and a minute of overhead apiece.
        XCTAssertEqual(try XCTUnwrap(coordinator.snapshots[world.intake.id]).result.makespan, 32, accuracy: 0.001)
    }

    func testAnAgentTimePlanIsNotScaledByTheLegacyRatio() async throws {
        let world = world(["a": 200, "b": 100], chain: ["a", "b"])
        world.scale = EstimateScale(ratio: 0.1, sampleCount: 4)
        world.defaultBasis = .agentWallTime
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world)])
        try await change(world, ["a": "open", "b": "open"])
        XCTAssertEqual(try XCTUnwrap(coordinator.snapshots[world.intake.id]).result.makespan, 302, accuracy: 0.001)
    }

    func testATaskAReestimateWroteIsNotScaledAgain() async throws {
        let world = world(["a": 200, "b": 100], chain: ["a", "b"])
        world.scale = EstimateScale(ratio: 0.1, sampleCount: 4)
        world.unscaled = ["fd-b"]
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world)])
        try await change(world, ["a": "open", "b": "open"])
        XCTAssertEqual(try XCTUnwrap(coordinator.snapshots[world.intake.id]).result.makespan, 21 + 101, accuracy: 0.001)
    }

    // MARK: - Deferred runs

    func testADeferredRunRetriesOnTheNextChangeAfterTheWait() async throws {
        let world = world(["a": 20, "b": 10], chain: ["a", "b"])
        world.outcomes = [.deferred("no capacity")]
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world)])
        try await change(world, ["a": "closed", "b": "open"])
        XCTAssertEqual(world.runs, [0])
        XCTAssertEqual(coordinator.snapshots[world.intake.id]?.reestimating, false)

        world.now = t0.addingTimeInterval(ETACoordinator.deferredRetry - 1)
        try await change(world, ["a": "closed", "b": "in_progress"])
        XCTAssertEqual(world.runs, [0], "inside the wait nothing is asked")

        world.now = t0.addingTimeInterval(ETACoordinator.deferredRetry)
        try await change(world, ["a": "closed", "b": "open"])
        XCTAssertEqual(world.runs, [0, 0], "the same wave, again")
        try await change(world, ["a": "closed", "b": "in_progress"])
        coordinator.sync(records: [record(world)])
        await settle()
        XCTAssertEqual(world.runs, [0, 0], "once applied it is done")
    }

    func testADeferredRunRetriesOnTheNextSyncAfterTheWait() async throws {
        let world = world(["a": 20, "b": 10], chain: ["a", "b"])
        world.outcomes = [.deferred("no capacity")]
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world)])
        try await change(world, ["a": "closed", "b": "open"])
        XCTAssertEqual(world.runs, [0])
        world.now = t0.addingTimeInterval(ETACoordinator.deferredRetry)
        coordinator.sync(records: [record(world)])
        await settle()
        XCTAssertEqual(world.runs, [0, 0])
    }

    /// Every swarm tick syncs: a run that keeps deferring must not churn the snapshot or its tag.
    func testARunThatKeepsDeferringLeavesTheSnapshotAlone() async throws {
        let world = world(["a": 20, "b": 10], chain: ["a", "b"])
        world.outcomes = Array(repeating: .deferred("no estimator agent"), count: 10)
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world)])
        try await change(world, ["a": "closed", "b": "open"])
        let before = try XCTUnwrap(coordinator.snapshots[world.intake.id])
        XCTAssertFalse(before.reestimating, "a deferred run never started")

        var published = 0
        let sink = coordinator.$snapshots.dropFirst().sink { _ in published += 1 }
        for tick in 1...24 {
            world.now = t0.addingTimeInterval(Double(tick) * 5)
            coordinator.sync(records: [record(world)])
            await settle()
        }
        sink.cancel()
        XCTAssertEqual(world.runs, [0, 0, 0], "asked again once a minute, not every tick")
        XCTAssertEqual(published, 0)
        XCTAssertEqual(coordinator.snapshots[world.intake.id], before)
        XCTAssertEqual(coordinator.snapshots[world.intake.id]?.tag, before.tag)
    }

    /// §8.1: with no swarm task left unfinished there is nothing to re-estimate.
    func testAWaitingRunIsDroppedOnceEveryTaskIsFinished() async throws {
        let world = world(["a": 20, "b": 10], chain: ["a", "b"])
        world.outcomes = [.deferred("no capacity")]
        let coordinator = ETACoordinator(deps: world.deps(project: dir))
        coordinator.sync(records: [record(world)])
        try await change(world, ["a": "closed", "b": "open"])
        XCTAssertEqual(world.runs, [0])

        world.now = t0.addingTimeInterval(ETACoordinator.deferredRetry)
        try await change(world, ["a": "closed", "b": "closed"])
        XCTAssertEqual(world.runs, [0], "nothing is left to re-estimate")
        try await change(world, ["a": "closed", "b": "open"])
        coordinator.sync(records: [record(world)])
        await settle()
        XCTAssertEqual(world.runs, [0], "and the dropped request does not come back")
    }
}
