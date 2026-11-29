import XCTest
import IntakeKit
@testable import FlightDeck

private final class NoHeadless: HeadlessRunner, @unchecked Sendable {
    func run(_ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
             cwd: URL) async throws -> (stdout: Data, stderr: String, exitCode: Int32) { (Data(), "", 1) }
}

/// A `br` that answers by verb (`"br create"`) and records every call.
private final class ReplyRunner: FlywheelProcessRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [[String]] = []
    var replies: [String: (String, Int32)]
    /// Ids handed out, in order, to successive `br create` calls; once spent, `replies` answers.
    private var createIDs: [String] = []
    func queueCreates(_ ids: [String]) { lock.withLock { createIDs = ids } }
    init(_ replies: [String: (String, Int32)]) { self.replies = replies }
    var calls: [[String]] { lock.withLock { _calls } }
    func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
        let key = ([exe] + args.prefix(1)).joined(separator: " ")
        let queued: String? = lock.withLock {
            _calls.append([exe] + args)
            return key == "br create" && !createIDs.isEmpty ? createIDs.removeFirst() : nil
        }
        if let queued { return (#"{"id":"\#(queued)"}"#, 0) }
        return replies[([exe] + args.prefix(1)).joined(separator: " ")] ?? ("", 127)
    }
}

/// The review mutators over `reviewPatch`: they work only in review, save, and reach release.
@MainActor
final class IntakeServiceReviewEditTests: XCTestCase {
    private var root: URL!
    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("IntakeServiceReviewEditTests-\(UUID())", isDirectory: true)
    }
    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private static let list = #"{"issues":[{"id":"b1","title":"T b1","status":"open"},{"id":"b2","title":"T b2","status":"open"}]}"#
    private func runner(list: (String, Int32) = (list, 0)) -> ReplyRunner {
        ReplyRunner(["br list": list, "br graph": (#"{"components":[{"edges":[["b2","b1"]]}]}"#, 0),
                     "br create": (#"{"id":"b9"}"#, 0), "br sync": ("", 0), "br dep": ("", 0)])
    }
    private func service(_ br: ReplyRunner, hasSession: @escaping (String, String) -> Bool = { _, _ in false }) -> IntakeService {
        IntakeService(store: IntakeStore(root: root), headless: NoHeadless(), processRunner: br,
                      triageSettings: TriageSettings(agent: .codex, model: "m1", effort: "high"),
                      inject: { _, _, _, _ in true }, hasSession: hasSession)
    }

    /// 0 create n1, 1 create n2, 2 n2 depends on n1, 3 create n3.
    private func reviewIntake(state: IntakeState = .review, ops: [ChangeOp]? = nil) throws -> UUID {
        var i = Intake(projectPath: "/p", intent: "Do things")
        i.state = state
        i.recommended = .fullPlan
        i.changeSet = ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 1_800_000_000), ops: ops ?? [
            .createBead(NewBead(tempId: "n1", title: "First", description: "d")),
            .createBead(NewBead(tempId: "n2", title: "Second", description: "d")),
            .addEdge(from: .new("n2"), to: .new("n1"), kind: .blocks),
            .createBead(NewBead(tempId: "n3", title: "Third", description: "d")),
        ])
        let intakes = IntakeStore(root: root)
        try intakes.save(i)
        let triage = intakes.directory(for: i.id).appendingPathComponent("triage", isDirectory: true)
        try FileManager.default.createDirectory(at: triage, withIntermediateDirectories: true)
        let graph = GraphSnapshot(beads: ["b1": BeadSnapshot(id: "b1", title: "T b1", status: "open"),
                                          "b2": BeadSnapshot(id: "b2", title: "T b2", status: "open")])
        try IntakeJSON.encoder.encode(graph).write(to: triage.appendingPathComponent("graph.json"))
        return i.id
    }

    private func intake(_ svc: IntakeService, _ id: UUID) -> Intake { svc.intake(id)! }

    func testDropPersistsAndReleaseSkipsIt() async throws {
        let br = runner()
        let id = try reviewIntake()
        let svc = service(br)
        let drop = svc.dropTask(id, op: 0)
        XCTAssertEqual(drop?.removedBase, [0, 2], "the task and the dependency naming it")
        XCTAssertEqual(intake(svc, id).droppedOps, [0, 2])
        await svc.release(id)
        XCTAssertEqual(intake(svc, id).state, .released)
        let creates = br.calls.filter { $0.prefix(2) == ["br", "create"] }
        XCTAssertEqual(creates.count, 2, "n2 and n3 only: \(creates)")
        XCTAssertFalse(creates.contains { $0.contains("First") })
        XCTAssertFalse(br.calls.contains { $0.prefix(2) == ["br", "dep"] }, "the dropped dependency is not written")
    }

    func testRestoreUndoesTheDrop() throws {
        let id = try reviewIntake()
        let svc = service(runner())
        svc.dropTask(id, op: 0)
        svc.restore(id, op: 0)
        XCTAssertNil(intake(svc, id).reviewPatch)
        XCTAssertTrue(intake(svc, id).reviewDrops.isEmpty)
    }

    func testFieldEditReachesRelease() async throws {
        let br = runner()
        let id = try reviewIntake()
        let svc = service(br)
        XCTAssertNil(svc.setField(id, op: 0, .title, "Renamed first"))
        XCTAssertEqual(svc.amendments(id)?.editedFields[0], [.title])
        await svc.release(id)
        XCTAssertEqual(intake(svc, id).state, .released)
        XCTAssertTrue(br.calls.contains { $0.prefix(2) == ["br", "create"] && $0.contains("Renamed first") }, "\(br.calls)")
        XCTAssertFalse(br.calls.contains { $0.contains("First") })
    }

    func testRevertFieldPutsTheTitleBack() throws {
        let id = try reviewIntake()
        let svc = service(runner())
        svc.setField(id, op: 0, .title, "Renamed")
        svc.revertField(id, op: 0, .title)
        XCTAssertNil(intake(svc, id).reviewPatch)
    }

    func testAddEdgeCycleRefused() throws {
        let id = try reviewIntake()
        let svc = service(runner())
        // n2 already depends on n1; n1 depending on n2 closes the loop.
        let error = svc.addEdge(id, from: .new("n1"), to: .new("n2"), kind: .blocks)
        guard case .invalid? = error else { return XCTFail("\(String(describing: error))") }
        XCTAssertNil(intake(svc, id).reviewPatch)
        XCTAssertNil(svc.addEdge(id, from: .new("n3"), to: .new("n1"), kind: .blocks))
        XCTAssertEqual(intake(svc, id).reviewPatch?.add.count, 1)
        XCTAssertEqual(svc.addEdge(id, from: .new("n3"), to: .new("n1"), kind: .blocks), .duplicateEdge)
    }

    func testRemoveAddedEdgePrunesKeysOfAddedOps() throws {
        let id = try reviewIntake()
        let svc = service(runner())
        XCTAssertNil(svc.addEdge(id, from: .new("n3"), to: .new("n1"), kind: .blocks))
        svc.confirmDrift(id, op: 4)
        svc.confirmDrift(id, op: 1)
        svc.setRating(id, op: 4, .clarifying)
        svc.removeEdge(id, op: 4)
        XCTAssertNil(intake(svc, id).reviewPatch)
        XCTAssertEqual(intake(svc, id).confirmedDrift, [1])
        XCTAssertTrue(intake(svc, id).ratingOverrides.isEmpty)
    }

    func testNoteSwarmLaunchedRecordsEachSwarmOnceAndSurvivesRelaunch() throws {
        let id = try reviewIntake(state: .released)
        let svc = service(runner())
        let first = UUID(), second = UUID()
        svc.noteSwarmLaunched(id, swarm: first)
        svc.noteSwarmLaunched(id, swarm: first)
        svc.noteSwarmLaunched(id, swarm: second)
        svc.noteSwarmLaunched(UUID(), swarm: UUID())   // an unknown intake is a no-op
        XCTAssertEqual(intake(svc, id).swarmIDs, [first, second])
        XCTAssertEqual(service(runner()).intake(id)?.swarmIDs, [first, second])
    }

    func testMarkReestimatedAddsWavesAndSurvivesRelaunch() throws {
        let id = try reviewIntake(state: .released)
        let svc = service(runner())
        svc.markReestimated(id, waves: [0])
        svc.markReestimated(id, waves: [0, 2])
        svc.markReestimated(UUID(), waves: [1])   // an unknown intake is a no-op
        XCTAssertEqual(intake(svc, id).reestimatedWaves, [0, 2])
        XCTAssertEqual(service(runner()).intake(id)?.reestimatedWaves, [0, 2])
        XCTAssertNil(intake(svc, id).lastReestimatedWave, "firing a wave is not applying one")
        svc.noteReestimateApplied(id, wave: 2)
        XCTAssertEqual(service(runner()).intake(id)?.lastReestimatedWave, 2)
    }

    func testMutatorsNoOpOutsideReview() throws {
        let id = try reviewIntake(state: .released)
        let svc = service(runner())
        XCTAssertNil(svc.dropTask(id, op: 0))
        svc.restore(id, op: 0)
        XCTAssertNil(svc.setField(id, op: 0, .title, "X"))
        svc.revertField(id, op: 0, .title)
        XCTAssertNil(svc.addEdge(id, from: .new("n3"), to: .new("n1"), kind: .blocks))
        svc.removeEdge(id, op: 2)
        XCTAssertNil(intake(svc, id).reviewPatch)
        XCTAssertTrue(intake(svc, id).reviewDrops.isEmpty)
        XCTAssertNil(svc.amendments(UUID()))
    }

    func testRelaunchKeepsEdits() throws {
        let id = try reviewIntake()
        let svc = service(runner())
        svc.dropTask(id, op: 3)
        svc.setField(id, op: 0, .title, "Renamed")
        _ = svc.addEdge(id, from: .new("n2"), to: .existing("b1"), kind: .blocks)
        let before = intake(svc, id)
        let again = service(runner())
        XCTAssertEqual(again.intake(id)?.reviewPatch, before.reviewPatch)
        XCTAssertEqual(again.intake(id)?.reviewDrops, before.reviewDrops)
        XCTAssertEqual(again.amendments(id)?.dropped.ops.keys.sorted(), [3])
    }

    func testRefusedReleaseKeepsEdits() async throws {
        let id = try reviewIntake()
        let svc = service(runner(list: ("", 1)))
        svc.dropTask(id, op: 3)
        svc.setField(id, op: 0, .title, "Renamed")
        let patch = intake(svc, id).reviewPatch, drops = intake(svc, id).reviewDrops
        await svc.release(id)
        XCTAssertEqual(intake(svc, id).state, .review)
        XCTAssertNotNil(intake(svc, id).failure)
        XCTAssertEqual(intake(svc, id).reviewPatch, patch)
        XCTAssertEqual(intake(svc, id).reviewDrops, drops)
    }

    func testReviewModelKeysDriftByStableIndex() async throws {
        let id = try reviewIntake()
        let svc = service(runner())
        svc.dropTask(id, op: 0)
        let review = await svc.reviewModel(id)
        XCTAssertEqual(review?.drift.keys.sorted(), [1, 3], "the dropped ops are gone; the rest keep their indices")
    }

    /// Dropping a create before an in-progress edit moves the edit's amended index off its stable
    /// one; confirmed drift, the rating and the live precondition must follow the stable index.
    func testReleaseKeysDriftConfirmAndRatingByStableIndexAfterADrop() async throws {
        let br = runner()
        var injected: [String] = []
        let id = try reviewIntake(ops: [
            .createBead(NewBead(tempId: "n1", title: "First", description: "d")),
            .editBead(id: "b1", set: FieldSet(title: "Edited"), pre: Precondition(status: "open", assignee: nil), delivery: nil),
        ])
        let svc = IntakeService(store: IntakeStore(root: root), headless: NoHeadless(), processRunner: br,
                                triageSettings: TriageSettings(agent: .codex, model: "m1", effort: "high"),
                                inject: { _, agent, _, _ in injected.append(agent); return true }, hasSession: { _, _ in true })
        // BlueFalcon claims b1 after triage.
        br.replies["br list"] = (#"{"issues":[{"id":"b1","title":"T b1","status":"in_progress","assignee":"BlueFalcon"},{"id":"b2","title":"T b2","status":"open"}]}"#, 0)
        br.replies["br show"] = (#"[{"id":"b1","status":"in_progress","assignee":"BlueFalcon"}]"#, 0)
        br.replies["br update"] = ("", 0)
        br.replies["am macros"] = (#"{"agent":{"name":"FDName"},"inbox":[]}"#, 0)
        br.replies["am mail"] = ("", 0)
        br.replies["am file_reservations"] = ("", 0)
        svc.dropTask(id, op: 0)
        let review = await svc.reviewModel(id)
        guard case .drifted? = review?.drift[1] else { return XCTFail("\(String(describing: review?.drift))") }
        XCTAssertNil(review?.drift[0])
        XCTAssertEqual(review?.livePre[1], Precondition(status: "in_progress", assignee: "BlueFalcon"))
        XCTAssertEqual(review?.canRelease, false)
        svc.confirmDrift(id, op: 1)
        svc.setRating(id, op: 1, .invalidating)
        await svc.release(id)
        XCTAssertEqual(intake(svc, id).state, .released, intake(svc, id).release?.error ?? intake(svc, id).failure ?? "")
        // The write's precondition is the live one: BeadWriter's own recheck would refuse the stale `open`.
        XCTAssertTrue(br.calls.contains { $0.prefix(3) == ["br", "update", "b1"] && $0.contains("Edited") }, "\(br.calls)")
        XCTAssertFalse(br.calls.contains { $0.prefix(2) == ["br", "create"] })
        // The override, not the default scope change, drove the delivery.
        XCTAssertTrue(br.calls.contains { $0.prefix(3) == ["am", "mail", "send"] && $0.contains { $0.contains("(invalidating)") } }, "\(br.calls)")
    }

    /// I4: an undo snapshot from another round (the plan was replaced) or outside review is
    /// refused, and leaves the review as it is.
    func testRestoreReviewStateRefusesAnotherRoundOrState() throws {
        let id = try reviewIntake()
        let released = try reviewIntake(state: .released)
        let svc = service(runner())
        svc.dropTask(id, op: 0)
        let now = intake(svc, id)
        var earlier = now.changeSet!
        earlier.ops.removeLast()
        XCTAssertFalse(svc.restoreReviewState(id, round: earlier, patch: nil, drops: [:], confirmed: [], ratings: [:]))
        XCTAssertEqual(intake(svc, id).droppedOps, [0, 2], "the later round is untouched")
        XCTAssertTrue(svc.restoreReviewState(id, round: now.changeSet!, patch: nil, drops: [:], confirmed: [], ratings: [:]))
        XCTAssertNil(intake(svc, id).reviewPatch)

        XCTAssertFalse(svc.restoreReviewState(released, round: intake(svc, released).changeSet!, patch: nil, drops: [:],
                                              confirmed: [], ratings: [:]))
    }

    // MARK: - Estimate history

    /// 0 create n1 (plan estimate 25), 1 create n2 (plan estimate 20, edited to 35 in review),
    /// 2 edit b1's estimate to 40 (b1 is estimated at 30 in the live graph).
    private func estimateRelease(_ br: ReplyRunner) throws -> (IntakeService, UUID) {
        let id = try reviewIntake(ops: [
            .createBead(NewBead(tempId: "n1", title: "First", description: "d", estimateMinutes: 25)),
            .createBead(NewBead(tempId: "n2", title: "Second", description: "d", estimateMinutes: 20)),
            .editBead(id: "b1", set: FieldSet(estimateMinutes: 40), pre: Precondition(status: "open", assignee: nil), delivery: nil),
        ])
        br.replies["br list"] = (#"{"issues":[{"id":"b1","title":"T b1","status":"open","estimated_minutes":30},{"id":"b2","title":"T b2","status":"open"}]}"#, 0)
        br.replies["br show"] = (#"[{"id":"b1","title":"T b1","status":"open"}]"#, 0)
        br.replies["br update"] = ("", 0)
        br.queueCreates(["b7", "b8"])
        let svc = service(br)
        XCTAssertNil(svc.setField(id, op: 1, .estimate, "35"))
        return (svc, id)
    }

    func testReleaseRecordsEachEstimateInTheHistory() async throws {
        let (svc, id) = try estimateRelease(runner())
        await svc.release(id)
        XCTAssertEqual(intake(svc, id).state, .released, intake(svc, id).release?.error ?? intake(svc, id).failure ?? "")
        let recorded = EstimateHistory(intakeDirectory: IntakeStore(root: root).directory(for: id)).read()
        XCTAssertEqual(recorded.sorted { $0.task < $1.task }.map { "\($0.task) \($0.from.map(String.init) ?? "nil")>\($0.to) \($0.source)" },
                       ["b1 30>40 intake:\(id.uuidString)", "b7 nil>25 plan", "b8 nil>35 review"])
        XCTAssertEqual(intake(svc, id).release?.warnings, [])
    }

    /// b1 was created by an earlier intake of the project: this release's change to its estimate is
    /// that intake's history (its calibration and inspector read it), not the releasing one's. A
    /// task no intake created (b1 above) stays with the release that changed it.
    func testALaterIntakesEstimateChangeGoesToTheTasksOwner() async throws {
        var owner = Intake(projectPath: "/p", intent: "Made b1")
        owner.state = .released
        owner.release = ReleaseRecord(releasedAt: Date(timeIntervalSince1970: 1_700_000_000), appliedSteps: 1, idMap: ["t1": "b1"])
        try IntakeStore(root: root).save(owner)
        var elsewhere = Intake(projectPath: "/other", intent: "Another project's b1")
        elsewhere.state = .released
        elsewhere.release = ReleaseRecord(releasedAt: Date(timeIntervalSince1970: 1_700_000_000), appliedSteps: 1, idMap: ["t1": "b1"])
        try IntakeStore(root: root).save(elsewhere)

        let (svc, id) = try estimateRelease(runner())
        await svc.release(id)
        XCTAssertEqual(intake(svc, id).state, .released, intake(svc, id).release?.error ?? intake(svc, id).failure ?? "")
        func lines(_ intake: UUID) -> [String] {
            EstimateHistory(intakeDirectory: IntakeStore(root: root).directory(for: intake)).read()
                .sorted { $0.task < $1.task }.map { "\($0.task) \($0.from.map(String.init) ?? "nil")>\($0.to) \($0.source)" }
        }
        XCTAssertEqual(lines(owner.id), ["b1 30>40 intake:\(id.uuidString)"])
        XCTAssertEqual(lines(id), ["b7 nil>25 plan", "b8 nil>35 review"])
        XCTAssertEqual(lines(elsewhere.id), [], "the same id in another project is another task")
    }

    func testAFailedHistoryWriteIsAReleaseWarningNotAFailure() async throws {
        let (svc, id) = try estimateRelease(runner())
        // A directory where the history file belongs makes the append fail.
        try FileManager.default.createDirectory(
            at: IntakeStore(root: root).directory(for: id).appendingPathComponent("estimate-history.jsonl"),
            withIntermediateDirectories: true)
        await svc.release(id)
        let release = try XCTUnwrap(intake(svc, id).release)
        XCTAssertEqual(intake(svc, id).state, .released)
        XCTAssertNil(release.error)
        XCTAssertEqual(release.idMap.count, 2)
        XCTAssertEqual(release.warnings.count, 1)
        XCTAssertTrue(release.warnings[0].hasPrefix("Couldn't save the tasks' estimate history"), release.warnings[0])
    }

    // MARK: - The review's ETA

    /// n2 (edited in review to 35) waits on n1 (25); each takes a minute of overhead before it runs.
    func testReviewETASimulatesTheReviewsTasksWithTheirEdits() throws {
        let id = try reviewIntake(ops: [
            .createBead(NewBead(tempId: "n1", title: "First", description: "d", estimateMinutes: 25)),
            .createBead(NewBead(tempId: "n2", title: "Second", description: "d", estimateMinutes: 20)),
            .addEdge(from: .new("n2"), to: .new("n1"), kind: .blocks),
        ])
        let svc = service(runner())
        XCTAssertNil(svc.setField(id, op: 1, .estimate, "35"))
        let set = TaskSet.review(amendments: try XCTUnwrap(svc.amendments(id)), graph: svc.triageGraph(id))
        let eta = try XCTUnwrap(IntakeService.reviewETA(set))
        XCTAssertEqual(eta.makespan, 62, accuracy: 0.001)
        XCTAssertEqual(eta.waveSpans[0] ?? 0, 26, accuracy: 0.001)
        XCTAssertEqual(eta.waveSpans[1] ?? 0, 36, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(IntakeService.reviewETA(set, cap: 1)).makespan, 62, accuracy: 0.001, "a chain gains nothing from more agents")
    }

    /// Spec: the simulation runs on the main thread, under 5 ms for 150 tasks.
    func testReviewETAOn150TasksTakesUnderFiveMilliseconds() {
        let sample = TaskSet.sample(nodes: 150, edges: 300, seed: 7)
        var set = TaskSet(changeSet: sample.changeSet, graph: sample.graph)
        for i in set.nodes.indices { set.nodes[i].estimateMinutes = 10 + i % 40 }
        XCTAssertNotNil(IntakeService.reviewETA(set))
        // The fastest of several batches, not one average over all of them: a loaded machine
        // (the sharded full run) only ever adds time, so the minimum is the cost of the code
        // itself, while a real slowdown raises every batch and still trips the bound.
        let batches = 10, runsPerBatch = 10
        let clock = ContinuousClock()
        let perRun = (0..<batches).map { _ in
            clock.measure { for _ in 0..<runsPerBatch { _ = IntakeService.reviewETA(set) } } / runsPerBatch
        }.min()!
        print("reviewETA 150 tasks, best of \(batches) batches: \(perRun)")
        XCTAssertLessThan(perRun, .milliseconds(5))
    }

    /// The launch sheet's ETA: the live set when there is one (done work is not left), only the tasks
    /// launched (others wait as outside work), and the set built once however many caps are asked.
    func testLaunchETAUsesTheLiveSetAndTheSubsetAndBuildsOnce() throws {
        let svc = service(runner())
        let set = TaskGaugeTests.snapshot(paused: false).set   // a (done) <- b 45 <- c 30 <- d 30
        let ids = set.nodes.reduce(into: [String: String]()) { $0[$1.id] = $1.taskID }
        var builds = 0
        let all = svc.launchETA(UUID(), only: Set(ids.values), known: { builds += 1; return set })
        XCTAssertEqual(try XCTUnwrap(all(3)).makespan, 108, accuracy: 0.001, "b, c and d with a minute each of overhead; the done task takes none")
        XCTAssertEqual(try XCTUnwrap(all(1)).makespan, 108, accuracy: 0.001)
        XCTAssertEqual(builds, 1)

        let tail = svc.launchETA(UUID(), only: [ids["new:c"]!, ids["new:d"]!], known: { set })
        let result = try XCTUnwrap(tail(3))
        XCTAssertEqual(result.makespan, 62, accuracy: 0.001, "b is not launched: it is somebody else's, counted not timed")
        XCTAssertEqual(result.waitingOutside, 1)

        XCTAssertNil(svc.launchETA(UUID(), only: [], known: { nil })(3), "no set known for an unknown intake")
    }

    /// Not yet launched, the plan is simulated at the cap a swarm would start with: its biggest
    /// wave (five tasks at once here), not a fixed three that would stretch the estimate.
    func testReviewETADefaultsToTheAutoCapOfItsTasks() throws {
        let id = try reviewIntake(ops: (1...5).map {
            .createBead(NewBead(tempId: "n\($0)", title: "T\($0)", description: "d", estimateMinutes: 10))
        })
        let svc = service(runner())
        let set = TaskSet.review(amendments: try XCTUnwrap(svc.amendments(id)), graph: svc.triageGraph(id))
        let eta = try XCTUnwrap(IntakeService.reviewETA(set))
        XCTAssertEqual(eta.cap, 5)
        XCTAssertEqual(eta.makespan, 11, accuracy: 0.001, "all five run together, a minute of overhead")
        XCTAssertEqual(try XCTUnwrap(IntakeService.reviewETA(set, cap: 3)).makespan, 22, accuracy: 0.001, "an explicit cap still wins")
    }

    /// The launch sheet reads the same wave width off the set it simulates, for the released tasks it runs.
    func testLaunchPlanReadsTheAutoCapOffTheSameSetAndBuildsOnce() throws {
        let svc = service(runner())
        let set = TaskGaugeTests.snapshot(paused: false).set   // a (done) <- b 45 <- c 30 <- d 30: a chain
        let ids = set.nodes.reduce(into: [String: String]()) { $0[$1.id] = $1.taskID }
        var builds = 0
        let plan = svc.launchPlan(UUID(), only: Set(ids.values), known: { builds += 1; return set })
        XCTAssertEqual(plan.autoCap(), 1, "a chain runs one at a time; the done task is not counted")
        XCTAssertEqual(try XCTUnwrap(plan.eta(3)).makespan, 108, accuracy: 0.001)
        XCTAssertEqual(builds, 1)
        XCTAssertNil(svc.launchPlan(UUID(), only: [], known: { nil }).autoCap(), "no set known: no wave graph to read")
    }

    func testReviewETAIsNilWithNoEstimateAndHistoryReadsBack() throws {
        let id = try reviewIntake()
        let svc = service(runner())
        XCTAssertNil(IntakeService.reviewETA(TaskSet.review(amendments: try XCTUnwrap(svc.amendments(id)), graph: svc.triageGraph(id))))
        XCTAssertEqual(svc.estimateHistory(id), [])
        let change = EstimateChange(task: "b1", from: nil, to: 25, source: "plan", at: Date(timeIntervalSince1970: 1_800_000_000))
        try EstimateHistory(intakeDirectory: IntakeStore(root: root).directory(for: id)).append([change])
        XCTAssertEqual(svc.estimateHistory(id), [change])
    }
}
