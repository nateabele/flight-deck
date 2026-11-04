import XCTest
@testable import IntakeKit
@testable import FlightDeck

/// Records what the service asked of the runner, instead of spawning `fd-abduco`: the tests run
/// the real `IntakeRunner` themselves, in process, between the service's turns.
@MainActor
private final class FakeRunnerController: IntakeRunnerControlling {
    private(set) var ensured: [UUID] = []
    var socketDirectory: URL = FileManager.default.temporaryDirectory
    func ensureRunning(_ id: UUID) -> Result<Void, RunnerStartError> {
        ensured.append(id)
        return .success(())
    }
    func isRunning(_ id: UUID, tape: Tape?) -> Bool { false }
    func reap(_ id: UUID) {}
    func socketPath(for id: UUID) -> String {
        socketDirectory.appendingPathComponent("intake-\(id.uuidString.lowercased()).sock").path
    }
}

/// Send Back (spec §7.5): the chosen tasks and a note go to one Revise round over the amended
/// change set, the reviewer's edits locked, and the intake comes back to review with that round's
/// changes marked. Driven end to end: a Sketch run to review, the service's send-back, then the
/// runner's `yourReview` and `revise` rounds, through the real runner loop.
@MainActor
final class IntakeServiceSendBackTests: XCTestCase {
    private let codexA = ModelChoice(agent: .codex, model: "A", effort: "high")
    private var root: URL!
    private var runner: FakeRunnerController!

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("IntakeServiceSendBackTests-\(UUID())", isDirectory: true)
        runner = FakeRunnerController()
        runner.socketDirectory = root
    }
    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    // MARK: Fixtures

    private var intakes: URL { root.appendingPathComponent("intakes", isDirectory: true) }
    private var project: URL { root.appendingPathComponent("project", isDirectory: true) }
    private func tapeStore(_ id: UUID) -> TapeStore { TapeStore(intakeDirectory: IntakeStore(root: intakes).directory(for: id)) }
    private func onDisk(_ id: UUID) throws -> Intake { try IntakeStore(root: intakes).load(id: id) }
    private func commands(_ id: UUID) -> [TapeCommand] { tapeStore(id).commands(after: 0).map(\.command) }

    private func makeService() -> IntakeService {
        IntakeService(store: IntakeStore(root: intakes),
                      triageSettings: TriageSettings(agent: .codex, model: "m1", effort: "high"),
                      availableModels: .defaults, runner: runner,
                      inject: { _, _, _, _ in true }, hasSession: { _, _ in false })
    }

    private static let pre = Precondition(status: "open", assignee: nil)
    /// What encode writes: 0 create t1, 1 create t2, 2 t2 depends on t1, 3 an edit of fd-1.
    private static let encoded = ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 0), ops: [
        .createBead(NewBead(tempId: "t1", title: "First", description: "d1")),
        .createBead(NewBead(tempId: "t2", title: "Second", description: "d2")),
        .addEdge(from: .new("t2"), to: .new("t1"), kind: .blocks),
        .editBead(id: "fd-1", set: FieldSet(title: "Renamed"), pre: pre, delivery: nil),
    ])

    private func run(_ id: UUID, _ script: @escaping @Sendable (ScriptedHarnessRunner.Call) -> CommandResult) async -> RunnerStatus {
        let commands = ScriptedHarnessRunner(script)
        return await IntakeRunner(root: intakes, intakeID: id,
                                  executor: RoundExecutor(runner: commands, graphReader: GraphReader(runner: commands, environment: [:]), sandbox: .disabled),
                                  environment: ["PATH": "/usr/bin:/bin"], pollInterval: .milliseconds(20)).run()
    }

    /// A Sketch intake run to review by the real runner, and the service that has taken it there.
    private func reviewed() async throws -> (IntakeService, UUID) {
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        var i = Intake(projectPath: project.path, intent: "Add dark mode")
        i.state = .shaping
        i.chosenPreset = .sketch
        i.roundConfig = RoundConfig(drafters: [Slot(codexA)], synthesizer: nil, reviewer: Slot(codexA),
                                    integrator: ModelChoice(agent: .claude, model: "B", effort: "medium"), encoder: codexA,
                                    polisher: nil, refinementCap: 1, polishCap: 0, freshEyesAndDedup: false,
                                    defaultPlay: .toReview, customized: false)
        try IntakeStore(root: intakes).save(i)
        _ = try tapeStore(i.id).appendCommand(.toReview)
        let status = await run(i.id) { Self.sketch($0) }
        XCTAssertEqual(status, .reachedReview)
        let svc = makeService()
        await svc.launchRecovery?.value
        svc.pollTapes()
        XCTAssertEqual(svc.intake(i.id)?.state, .review)
        return (svc, i.id)
    }

    /// The Revise round's seat (Sketch: the encoder, which `ScriptedHarnessRunner` reads as the polisher).
    private nonisolated static func reviser(_ patch: ChangeSetPatch) -> @Sendable (ScriptedHarnessRunner.Call) -> CommandResult {
        { call in
            ["polisher", "correction"].contains(call.role) ? ok(call, "rvs", json(ChangeSetPatchOutput(patch: patch, summary: "revised")))
                : failed("unexpected seat \(call.role)")
        }
    }

    private nonisolated static func sketch(_ call: ScriptedHarnessRunner.Call) -> CommandResult {
        switch call.role {
        case "drafter":
            return ok(call, "d", json(DraftOutput(plan: "# Plan\n\n## Scope\nOne\n")))
        case "reviewer":
            return ok(call, "rev", json(ReviewOutput(changes: [ProposedChange(section: "## Scope", rationale: "r", edit: "e")],
                                                     summary: "found 1")))
        case "integrator":
            let plan = call.cwd.appendingPathComponent("plan.md")
            let before = (try? String(contentsOf: plan, encoding: .utf8)) ?? ""
            try? (before + "\n## Added\nline\n").write(to: plan, atomically: true, encoding: .utf8)
            return ok(call, "int", json(IntegrateOutput(agree: 1, somewhat: 0, disagree: 0, notes: "applied")))
        case "encoder":
            return ok(call, "enc", json(ChangeSetOutput(changeSet: encoded, summary: "encoded")))
        default:
            return failed("unexpected agent \(call.role)")
        }
    }

    // MARK: Sending back

    func testSendBackWritesRevisionAndCommand() async throws {
        let (svc, id) = try await reviewed()
        XCTAssertNil(svc.setField(id, op: 0, .title, "First, edited"))
        XCTAssertNotNil(svc.dropTask(id, op: 1), "t2 and the dependency naming it")
        XCTAssertNil(svc.addEdge(id, from: .new("t1"), to: .existing("fd-1"), kind: .blocks))
        let amended = try XCTUnwrap(svc.amendments(id)).amended
        let before = commands(id).count

        XCTAssertNil(svc.sendBack(id, note: "  Split it in two.\n", chosen: ["new:t1"]))

        let dir = tapeStore(id).revisionDirectory(1)
        XCTAssertEqual(try ChangeSet.decode(Data(contentsOf: dir.appendingPathComponent("changeset.json"))), amended)
        let triageGraph = IntakeStore(root: intakes).directory(for: id).appendingPathComponent("triage/graph.json")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("graph.json")), try Data(contentsOf: triageGraph))
        // Amended: 0 t1 (edited, stable 0), 1 fd-1's edit (stable 3), 2 the added edge (stable 4).
        let expected = Revision(number: 1, note: "Split it in two.", chosen: ["new:t1"], locked: [0, 2],
                                droppedSignatures: [Self.encoded.ops[1], Self.encoded.ops[2]])
        XCTAssertEqual(commands(id).count, before + 1)
        XCTAssertEqual(commands(id).last, .revise(expected))
        XCTAssertEqual(svc.intake(id)?.state, .shaping)
        XCTAssertEqual(try onDisk(id).state, .shaping)
        XCTAssertNotNil(try onDisk(id).reviewPatch, "kept until the next review replaces it; the review checkpoint holds it too")
        XCTAssertEqual(runner.ensured.last, id)
    }

    func testSendBackRefusesEmptyNote() async throws {
        let (svc, id) = try await reviewed()
        let before = commands(id)
        XCTAssertEqual(svc.sendBack(id, note: "  \n ", chosen: ["new:t1"]), "Write a note saying what to change.")
        XCTAssertEqual(svc.sendBack(id, note: "More", chosen: []), "Select the tasks to send back.")
        XCTAssertNotNil(svc.dropTask(id, op: 1))
        let dropped = try XCTUnwrap(svc.sendBack(id, note: "More", chosen: ["new:t1", "new:t2"]))
        XCTAssertTrue(dropped.contains("“Second”") && dropped.contains("Restore it first"), dropped)
        let unknown = try XCTUnwrap(svc.sendBack(id, note: "More", chosen: ["new:nope"]))
        XCTAssertTrue(unknown.contains("“nope”") && !unknown.contains("new:"), unknown)
        XCTAssertEqual(commands(id), before)
        XCTAssertEqual(svc.intake(id)?.state, .review)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tapeStore(id).revisionDirectory(1).path))
        for refusal in [svc.sendBack(id, note: "", chosen: [])] { XCTAssertFalse(refusal?.lowercased().contains("bead") ?? false) }
    }

    func testSendBackRefusedForSingleTask() throws {
        var i = Intake(projectPath: "/p", intent: "One thing")
        i.state = .review
        i.chosenPreset = .bead
        i.changeSet = ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 0),
                                ops: [.createBead(NewBead(tempId: "t1", title: "First", description: "d"))])
        try IntakeStore(root: intakes).save(i)
        let svc = makeService()
        let refusal = try XCTUnwrap(svc.sendBack(i.id, note: "More", chosen: ["new:t1"]))
        XCTAssertFalse(refusal.lowercased().contains("bead"), refusal)
        XCTAssertEqual(svc.intake(i.id)?.state, .review)
        XCTAssertTrue(commands(i.id).isEmpty)
        XCTAssertTrue(runner.ensured.isEmpty)
    }

    func testSendBackOutsideReviewIsRefused() async throws {
        let (svc, id) = try await reviewed()
        XCTAssertNil(svc.sendBack(id, note: "More", chosen: ["new:t1"]))
        XCTAssertNotNil(svc.sendBack(id, note: "Again", chosen: ["new:t1"]), "shaping now")
        XCTAssertEqual(commands(id).filter { if case .revise = $0 { true } else { false } }.count, 1)
    }

    /// The first ticks after a send-back read a tape the runner hasn't folded `.revise` into yet
    /// (`.reachedReview`, or `.failed` after a failed round): they must leave the send-back alone,
    /// and bring a runner back for the queued command.
    private func assertPollBeforeTheRunnerKeepsTheSendBack(_ svc: IntakeService, _ id: UUID,
                                                           file: StaticString = #filePath, line: UInt = #line) throws {
        let sent = try XCTUnwrap(svc.intake(id))
        let queued = commands(id)
        let ensured = runner.ensured.count
        svc.pollTapes()
        svc.pollTapes()
        XCTAssertEqual(svc.intake(id)?.state, .shaping, file: file, line: line)
        XCTAssertEqual(svc.intake(id)?.reviewPatch, sent.reviewPatch, file: file, line: line)
        XCTAssertEqual(svc.intake(id)?.changeSet, sent.changeSet, file: file, line: line)
        XCTAssertEqual(try onDisk(id).state, .shaping, file: file, line: line)
        XCTAssertEqual(commands(id), queued, "the command is still queued", file: file, line: line)
        XCTAssertGreaterThan(runner.ensured.count, ensured, "a runner is brought back for it", file: file, line: line)
    }

    /// A tape whose head the planner no longer finds would run no Revise round and finish review
    /// again, losing the edits: the send-back is refused before anything is written.
    func testSendBackRefusedWhenThePlannerLostTheHead() async throws {
        let (svc, id) = try await reviewed()
        XCTAssertNil(svc.setField(id, op: 0, .title, "First, edited"))
        var tape = tapeStore(id).loadTape()
        tape.checkpoints.append(Checkpoint(id: tape.checkpoints.count + 1, parent: tape.head?.id, stage: .polish, round: 7,
                                           major: false, createdAt: Date()))
        try tapeStore(id).saveTape(tape)
        svc.pollTapes()
        let before = commands(id)

        let refusal = svc.sendBack(id, note: "Split it.", chosen: ["new:t1"])

        XCTAssertEqual(refusal?.contains("can't be sent back"), true, refusal ?? "nil")
        XCTAssertEqual(commands(id), before, "nothing queued")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tapeStore(id).revisionDirectory(1).path), "nothing written")
        XCTAssertEqual(svc.intake(id)?.state, .review)
        XCTAssertEqual(svc.amendments(id)?.amended.ops.first.flatMap { op -> String? in
            if case .createBead(let b) = op { return b.title } else { return nil } }, "First, edited", "the edits are kept")
    }

    /// A `.revise` no runner has acked yet (the app quit before one started) is counted: the next
    /// send-back is numbered past it.
    func testANumberQueuedButUnackedIsNotReused() async throws {
        let (svc, id) = try await reviewed()
        let review = try onDisk(id)
        XCTAssertNil(svc.sendBack(id, note: "Tighten it.", chosen: ["new:t1"]))
        // Back in review with the command still unacked, as after a crash and a hand-edited intake.
        var back = try onDisk(id)
        back.state = .review
        try IntakeStore(root: intakes).save(back)
        let relaunched = makeService()
        XCTAssertEqual(relaunched.intake(id)?.changeSet, review.changeSet)
        XCTAssertNil(relaunched.sendBack(id, note: "Again.", chosen: ["new:t1"]))
        guard case .revise(let second)? = commands(id).last else { return XCTFail("no second send-back") }
        XCTAssertEqual(second.number, 2)
    }

    // MARK: The round trip

    func testEditsSurviveRoundTrip() async throws {
        let (svc, id) = try await reviewed()
        XCTAssertNil(svc.setField(id, op: 0, .title, "First, edited"))
        let amended = try XCTUnwrap(svc.amendments(id)).amended
        XCTAssertNil(svc.sendBack(id, note: "Tighten it.", chosen: ["new:t1"]))
        try assertPollBeforeTheRunnerKeepsTheSendBack(svc, id)

        let status = await run(id, Self.reviser(ChangeSetPatch()))
        XCTAssertEqual(status, .reachedReview)
        svc.pollTapes()

        let i = try XCTUnwrap(svc.intake(id))
        XCTAssertEqual(i.state, .review)
        XCTAssertEqual(i.changeSet, amended, "the edit is in the new change set")
        XCTAssertNil(i.reviewPatch)
        XCTAssertTrue(i.reviewDrops.isEmpty)
        let tape = tapeStore(id).loadTape()
        XCTAssertEqual(tape.checkpoints.suffix(2).map(\.stage), [.yourReview, .revise])
        // Task Changes compares a round with the checkpoint before it that has tasks: for the
        // Revise round, the review checkpoint, so it shows only what the round changed.
        let revise = try XCTUnwrap(tape.head), review = tape.checkpoints[tape.checkpoints.count - 2]
        XCTAssertEqual(TaskSet.previousWithChangeSet(before: revise.id, tape: tape,
                                                     loadFile: { svc.checkpointFile(id, checkpoint: $0, $1) }), review.id)
        XCTAssertNotNil(svc.reviseDiff(id))
        XCTAssertEqual(svc.reviseDiff(id)?.entries, [], "an empty patch revises nothing")
    }

    func testRevisedToneOnChangedTasks() async throws {
        let (svc, id) = try await reviewed()
        XCTAssertNil(svc.reviseDiff(id), "no Revise round yet")
        XCTAssertNil(svc.sendBack(id, note: "Say more about First, and split out a third.", chosen: ["new:t1"]))
        let patch = ChangeSetPatch(
            replace: [.init(index: 0, op: .createBead(NewBead(tempId: "t1", title: "First", description: "d1, in full")))],
            add: [.createBead(NewBead(tempId: "t3", title: "Third", description: "d3")),
                  .addEdge(from: .new("t3"), to: .new("t1"), kind: .blocks)])
        let status = await run(id, Self.reviser(patch))
        XCTAssertEqual(status, .reachedReview)
        svc.pollTapes()
        XCTAssertEqual(svc.intake(id)?.state, .review)

        let am = try XCTUnwrap(svc.amendments(id))
        let set = IntakeService.markingRevised(TaskSet.review(amendments: am, graph: svc.triageGraph(id)), by: try XCTUnwrap(svc.reviseDiff(id)))
        XCTAssertEqual(set.node("new:t1")?.tone, .revised)
        XCTAssertEqual(set.node("new:t3")?.tone, .added)
        XCTAssertEqual(set.node("new:t2")?.tone, TaskSet.Tone.none)
        XCTAssertEqual(set.node("fd-1")?.tone, TaskSet.Tone.none)
    }

    /// A Revise patch that touches a locked op twice fails the round. The intake returns to review
    /// with its edits, says why, and can be sent back again under the next number.
    func testAFailedReviseReturnsToReviewWithTheEditsIntact() async throws {
        let (svc, id) = try await reviewed()
        XCTAssertNil(svc.setField(id, op: 0, .title, "First, edited"))
        let edited = try onDisk(id)
        XCTAssertNil(svc.sendBack(id, note: "Tighten it.", chosen: ["new:t1"]))
        let touchLocked = ChangeSetPatch(replace: [.init(index: 0, op: .createBead(NewBead(tempId: "t1", title: "Mine", description: "d")))])
        let status = await run(id, Self.reviser(touchLocked))
        XCTAssertEqual(status, .failed)
        svc.pollTapes()

        let i = try XCTUnwrap(svc.intake(id))
        XCTAssertEqual(i.state, .review)
        XCTAssertEqual(i.changeSet, edited.changeSet)
        XCTAssertEqual(i.reviewPatch, edited.reviewPatch)
        let failure = try XCTUnwrap(i.failure)
        XCTAssertTrue(failure.hasPrefix("Send Back didn't finish"), failure)
        XCTAssertFalse(failure.lowercased().contains("bead"), failure)
        XCTAssertNil(svc.reviseDiff(id), "no round revised this review")

        XCTAssertNil(svc.sendBack(id, note: "Try again.", chosen: ["new:t1"]))
        guard case .revise(let again)? = commands(id).last else { return XCTFail("no second send-back") }
        XCTAssertEqual(again.number, 2)
        XCTAssertNil(svc.intake(id)?.failure)
        // The tape on disk still reads `.failed` until the runner folds `.revise(2)`.
        try assertPollBeforeTheRunnerKeepsTheSendBack(svc, id)
        XCTAssertNil(svc.intake(id)?.failure)
        let second = await run(id, Self.reviser(ChangeSetPatch()))
        XCTAssertEqual(second, .reachedReview)
        svc.pollTapes()
        XCTAssertEqual(svc.intake(id)?.state, .review)
        XCTAssertEqual(svc.intake(id)?.changeSet, try XCTUnwrap(ReviewAmendments(base: edited.changeSet!, patch: edited.reviewPatch).amended))
        XCTAssertNotNil(svc.reviseDiff(id), "the new review's round is read, not the answer kept for the last one")
    }

    /// Revise 1 changes t1; Revise 2 changes nothing, so the review's change set is the same one.
    /// Its marks are Revise 2's — none — not the ones read for Revise 1.
    func testAnEmptyLaterReviseClearsTheRevisedMarks() async throws {
        let (svc, id) = try await reviewed()
        XCTAssertNil(svc.sendBack(id, note: "Say more.", chosen: ["new:t1"]))
        let patch = ChangeSetPatch(replace: [.init(index: 0, op: .createBead(NewBead(tempId: "t1", title: "First", description: "d1, in full")))])
        _ = await run(id, Self.reviser(patch))
        svc.pollTapes()
        XCTAssertEqual(svc.reviseDiff(id)?.entries.map(\.id), ["new:t1"])

        XCTAssertNil(svc.sendBack(id, note: "Nothing more.", chosen: ["new:t1"]))
        let status = await run(id, Self.reviser(ChangeSetPatch()))
        XCTAssertEqual(status, .reachedReview)
        svc.pollTapes()
        XCTAssertEqual(svc.intake(id)?.state, .review)
        let am = try XCTUnwrap(svc.amendments(id))
        let set = IntakeService.markingRevised(TaskSet.review(amendments: am, graph: svc.triageGraph(id)),
                                               by: try XCTUnwrap(svc.reviseDiff(id)))
        XCTAssertEqual(set.node("new:t1")?.tone, TaskSet.Tone.none, "t1 is not marked revised")
    }

    /// Revise 1 lands and is reviewed; send-back 2's round fails and the intake returns to that
    /// review. Its change set is still revise 1's, so its marks stay.
    func testRevisedMarksSurviveAFailedLaterSendBack() async throws {
        let (svc, id) = try await reviewed()
        XCTAssertNil(svc.sendBack(id, note: "Say more.", chosen: ["new:t1"]))
        let patch = ChangeSetPatch(replace: [.init(index: 0, op: .createBead(NewBead(tempId: "t1", title: "First", description: "d1, in full")))])
        _ = await run(id, Self.reviser(patch))
        svc.pollTapes()
        let first = try XCTUnwrap(svc.reviseDiff(id))
        XCTAssertEqual(first.entries.map(\.id), ["new:t1"])

        XCTAssertNil(svc.setField(id, op: 0, .title, "First, edited"))
        XCTAssertNil(svc.sendBack(id, note: "Again.", chosen: ["new:t1"]))
        let touchLocked = ChangeSetPatch(replace: [.init(index: 0, op: .createBead(NewBead(tempId: "t1", title: "Mine", description: "d")))])
        let status = await run(id, Self.reviser(touchLocked))
        XCTAssertEqual(status, .failed)
        svc.pollTapes()
        XCTAssertEqual(svc.intake(id)?.state, .review)
        XCTAssertEqual(tapeStore(id).loadTape().head?.stage, .yourReview, "the failed send-back's review checkpoint is the head")
        XCTAssertEqual(svc.reviseDiff(id), first)
    }

    /// Task 12's deferred check: an undo step from before a send-back cannot reach the review the
    /// Revise round brought back.
    func testUndoAfterARoundTripLeavesTheNewReviewAlone() async throws {
        let (svc, id) = try await reviewed()
        let undo = UndoManager()
        undo.groupsByEvent = false
        let edit = TaskEditActions(service: svc, intakeID: id, undo: undo)
        XCTAssertNil(edit.setField(0, .title, "First, edited"))
        XCTAssertTrue(undo.canUndo)
        XCTAssertNil(svc.sendBack(id, note: "Tighten it.", chosen: ["new:t1"]))
        let status = await run(id, Self.reviser(ChangeSetPatch()))
        XCTAssertEqual(status, .reachedReview)
        svc.pollTapes()
        let reviewed = try XCTUnwrap(svc.intake(id))
        XCTAssertEqual(reviewed.state, .review)

        undo.undo()
        XCTAssertEqual(svc.intake(id), reviewed, "the undo is a no-op on the new review")
        XCTAssertEqual(try onDisk(id).changeSet, reviewed.changeSet)
        XCTAssertFalse(undo.canRedo, "a refused step registers no redo")
    }
}
