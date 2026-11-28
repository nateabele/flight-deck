import XCTest
import FleetKit
import IntakeKit
@testable import FlightDeck

private final class NoHeadless: HeadlessRunner, @unchecked Sendable {
    func run(_ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
             cwd: URL) async throws -> (stdout: Data, stderr: String, exitCode: Int32) { (Data(), "", 1) }
}

/// A `br` that answers by verb (`"br create"`), records every call, and can be told the graph moved.
private final class ReplyRunner: FlywheelProcessRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [[String]] = []
    private var _replies: [String: (String, Int32)]
    init(_ replies: [String: (String, Int32)]) { _replies = replies }
    var calls: [[String]] { lock.withLock { _calls } }
    func set(_ key: String, _ reply: (String, Int32)) { lock.withLock { _replies[key] = reply } }
    func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
        lock.withLock { _calls.append([exe] + args) }
        return lock.withLock { _replies[([exe] + args.prefix(1)).joined(separator: " ")] } ?? ("", 127)
    }
}

/// Records the runner start instead of spawning `fd-abduco`; a send-back asks for one.
@MainActor
private final class FakeRunnerController: IntakeRunnerControlling {
    var running: Set<UUID> = []
    var socketDirectory: URL = FileManager.default.temporaryDirectory
    func ensureRunning(_ id: UUID) -> Result<Void, RunnerStartError> { .success(()) }
    func isRunning(_ id: UUID, tape: Tape?) -> Bool { running.contains(id) }
    func reap(_ id: UUID) {}
    func socketPath(for id: UUID) -> String {
        socketDirectory.appendingPathComponent("intake-\(id.uuidString.lowercased()).sock").path
    }
}

/// The phone's Review and Release ops as the Mac applies them: the read is the Mac's own review
/// model projected (stable op indices, drift, the gate and its words), and each command is one
/// `IntakeService` call, refused with a named code and idempotent per token.
@MainActor
final class IntakePhoneReviewTests: XCTestCase {
    private var root: URL!
    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("IntakePhoneReviewTests-\(UUID())", isDirectory: true)
    }
    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private static func list(_ b1: String = "open", gone: Bool = false) -> String {
        let b2 = #"{"id":"b2","title":"T b2","status":"open"}"#
        let first = gone ? "" : #"{"id":"b1","title":"T b1","status":"\#(b1)"},"#
        return #"{"issues":[\#(first)\#(b2)]}"#
    }
    private func runner(b1: String = "open", gone: Bool = false) -> ReplyRunner {
        ReplyRunner(["br list": (Self.list(b1, gone: gone), 0), "br graph": (#"{"components":[{"edges":[["b2","b1"]]}]}"#, 0),
                     "br create": (#"{"id":"b9"}"#, 0), "br sync": ("", 0), "br dep": ("", 0), "br update": ("", 0)])
    }
    /// Built AFTER the intakes it is to know: a service loads what is on disk when it is made.
    private func service(_ br: ReplyRunner, clock: WatchClock? = nil, now: @escaping () -> Date = Date.init) -> IntakeService {
        let controller = FakeRunnerController()
        controller.socketDirectory = root
        return IntakeService(store: IntakeStore(root: root), headless: NoHeadless(), processRunner: br,
                             triageSettings: TriageSettings(agent: .codex, model: "m1", effort: "high"), clock: clock,
                             runner: controller, inject: { _, _, _, _ in true }, hasSession: { _, _ in false }, now: now)
    }

    /// 0 create n1, 1 create n2, 2 n2 depends on n1, 3 edit b1, 4 create n3, 5 n3 waits on nothing new.
    /// `extra` ops go after those five.
    private func reviewIntake(state: IntakeState = .review, preset: Preset = .bead, extra: [ChangeOp] = [],
                              project: String = "/p", release: ReleaseRecord? = nil) throws -> UUID {
        var i = Intake(projectPath: project, intent: "Do things")
        i.state = state
        i.release = release
        i.recommended = preset
        i.chosenPreset = preset
        if preset != .bead { i.roundConfig = PresetExpansion.config(for: preset, available: .defaults) }
        i.changeSet = ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 1_800_000_000), ops: [
            .createBead(NewBead(tempId: "n1", title: "First", description: "d", estimateMinutes: 25)),
            .createBead(NewBead(tempId: "n2", title: "Second", description: "d", estimateMinutes: 40)),
            .addEdge(from: .new("n2"), to: .new("n1"), kind: .blocks),
            .editBead(id: "b1", set: FieldSet(title: "Edited b1"), pre: Precondition(status: "open", assignee: nil), delivery: nil),
            .createBead(NewBead(tempId: "n3", title: "Third", description: "d")),
        ] + extra)
        let intakes = IntakeStore(root: root)
        try intakes.save(i)
        let triage = intakes.directory(for: i.id).appendingPathComponent("triage", isDirectory: true)
        try FileManager.default.createDirectory(at: triage, withIntermediateDirectories: true)
        let graph = GraphSnapshot(beads: ["b1": BeadSnapshot(id: "b1", title: "T b1", status: "open"),
                                          "b2": BeadSnapshot(id: "b2", title: "T b2", status: "open")])
        try IntakeJSON.encoder.encode(graph).write(to: triage.appendingPathComponent("graph.json"))
        if let config = i.roundConfig { try ranEveryRound(i.id, config: config) }
        return i.id
    }

    /// A tape that ran each round the planner plans, as a real run would leave it at review — so
    /// a send-back finds the head it continues from.
    private func ranEveryRound(_ id: UUID, config: RoundConfig) throws {
        let tapes = TapeStore(intakeDirectory: IntakeStore(root: root).directory(for: id))
        var tape = tapes.loadTape()
        while let round = TapePlanner.next(after: tape, config: config) {
            tape.checkpoints.append(Checkpoint(id: tape.checkpoints.count + 1, parent: tape.head?.id, stage: round.stage,
                                               round: round.round, major: round.major, createdAt: Date()))
        }
        try tapes.saveTape(tape)
    }

    private func read(_ svc: IntakeService, _ id: UUID, file: StaticString = #filePath, line: UInt = #line) async throws -> WireReleaseReview {
        switch await svc.phoneReview(id) {
        case .success(let review): return review
        case .failure(let refusal): XCTFail("refused: \(refusal.code)", file: file, line: line); throw refusal
        }
    }

    // MARK: - read

    /// n1 (~25m) then n2 (~40m), and n3 with no estimate (a median stand-in, ~25m): one more minute
    /// each for the agent's start, so the chain is 26 + 41 and the first wave 26 as planned. Nothing
    /// is measured here, so each estimate is scaled by the built-in prior (0.15, `EstimateScale`): 25
    /// reads 3.75 and 40 reads 6, plus the minute, and the chain is 5 + 7.
    func testTheReviewCarriesEstimatesAndTheProjectEta() async throws {
        let id = try reviewIntake()
        let review = try await read(service(runner()), id)

        let n1 = try XCTUnwrap(review.tasks.first { $0.op == 0 })
        XCTAssertEqual(n1.estimateMinutes, 25)
        XCTAssertNil(n1.estimateIsFallback)
        let n3 = try XCTUnwrap(review.tasks.first { $0.op == 4 })
        XCTAssertNil(n3.estimateMinutes)
        XCTAssertEqual(n3.estimateIsFallback, true, "its time in the total is a stand-in")
        for task in review.tasks {
            XCTAssertNil(task.elapsedMinutes)
            XCTAssertNil(task.actualMinutes)
            XCTAssertNil(task.overrun)
        }
        let eta = try XCTUnwrap(review.projectETA)
        XCTAssertEqual(eta.minutes, 12)
        XCTAssertEqual(eta.floorMinutes, 12)
        XCTAssertEqual(eta.cap, 2, "auto: n1 and n3 are the widest wave, so two agents run at once")
        XCTAssertEqual(eta.unestimated, 1)
        XCTAssertEqual(eta.waitingOutside, 0)
        XCTAssertNil(eta.etaAt)
        XCTAssertNil(eta.currentWave)
        XCTAssertEqual(review.waveSpans, [WireWaveSpan(wave: 0, minutes: 5), WireWaveSpan(wave: 1, minutes: 7)],
                       "0-based, as the rows' wave")
    }

    func testTheReadCarriesTheMacsWordsGateAndRowsUnderStableIndices() async throws {
        let id = try reviewIntake()
        let svc = service(runner())
        let review = try await read(svc, id)

        XCTAssertEqual(review.state, "review")
        XCTAssertEqual(review.summary, "3 new tasks · 1 edit · 1 dependency")
        XCTAssertEqual(review.releaseButton, "Release 3 New Tasks")
        XCTAssertTrue(review.canRelease)
        XCTAssertNil(review.releaseHelp)
        XCTAssertEqual(review.confirmation, "Writes 3 new tasks · 1 edit · 1 dependency.")
        XCTAssertFalse(review.canSendBack, "a single task has no rounds to go back to")
        XCTAssertNil(review.droppedLine)
        XCTAssertEqual(Set(review.tasks.map(\.op)), [0, 1, 3, 4], "edges are no rows")
        let first = try XCTUnwrap(review.tasks.first { $0.op == 0 })
        XCTAssertEqual(first.id, "new:n1")
        XCTAssertEqual(first.neededBy, ["Second"])
        XCTAssertEqual(first.alsoDrops, 1, "dropping the task takes the dependency naming it")
        XCTAssertEqual(try XCTUnwrap(review.tasks.first { $0.op == 1 }).dependsOn, ["First"])
        let edit = try XCTUnwrap(review.tasks.first { $0.op == 3 })
        XCTAssertEqual(edit.origin, "edit")
        XCTAssertEqual(edit.title, "T b1", "the task's own title; the edit is Mac-side")
        XCTAssertNil(edit.drift)
    }

    func testDriftDecidesTheGateAndConfirmingOpensIt() async throws {
        let id = try reviewIntake()
        let br = runner(b1: "in_progress")
        let svc = service(br)
        var review = try await read(svc, id)
        let edit = try XCTUnwrap(review.tasks.first { $0.op == 3 })
        XCTAssertEqual(edit.drift?.kind, "drifted")
        XCTAssertEqual(edit.drift?.confirmed, false)
        XCTAssertFalse(review.canRelease)
        XCTAssertEqual(review.releaseHelp, "Release is blocked: 1 task changed since triage. Confirm or drop it first.")

        XCTAssertNil(svc.phoneReviewOp(id, token: UUID(), op: 3, action: "confirm"))
        review = try await read(svc, id)
        XCTAssertEqual(review.tasks.first { $0.op == 3 }?.drift?.confirmed, true)
        XCTAssertTrue(review.canRelease)
    }

    func testATaskThatVanishedIsImpossibleAndDoesNotBlock() async throws {
        let id = try reviewIntake()
        let svc = service(runner(gone: true))
        let review = try await read(svc, id)
        XCTAssertEqual(review.tasks.first { $0.op == 3 }?.drift?.kind, "impossible")
        XCTAssertTrue(review.canRelease, "release skips what cannot be written")
        XCTAssertEqual(review.summary, "3 new tasks · 1 dependency", "the impossible edit is not counted")
    }

    func testADroppedRowStaysUnderItsIndexWithTheOpThatUndoesIt() async throws {
        let id = try reviewIntake()
        let svc = service(runner())
        XCTAssertNil(svc.phoneReviewOp(id, token: UUID(), op: 0, action: "drop"))
        let review = try await read(svc, id)
        let dropped = try XCTUnwrap(review.tasks.first { $0.op == 0 })
        XCTAssertTrue(dropped.isDropped)
        XCTAssertEqual(dropped.undoOp, 0)
        XCTAssertEqual(review.droppedLine, "2 dropped")
        XCTAssertEqual(review.summary, "2 new tasks · 1 edit")
        // The row after it keeps its index; nothing renumbered.
        XCTAssertEqual(review.tasks.first { $0.op == 1 }?.title, "Second")

        XCTAssertNil(svc.phoneReviewOp(id, token: UUID(), op: 0, action: "restore"))
        let restored = try await read(svc, id)
        XCTAssertEqual(restored.tasks.first { $0.op == 0 }?.isDropped, false)
        XCTAssertNil(restored.droppedLine)
    }

    /// The phone's wave map: each row's wave, its edges by node id beside the titles, its status,
    /// and the existing tasks only an edge names as context.
    func testTheReadCarriesWavesEdgeIDsStatusAndContextTasks() async throws {
        let id = try reviewIntake(extra: [.addEdge(from: .new("n3"), to: .existing("b2"), kind: .blocks)])
        let svc = service(runner())
        let review = try await read(svc, id)
        let first = try XCTUnwrap(review.tasks.first { $0.op == 0 })
        XCTAssertEqual(first.wave, 0)
        XCTAssertEqual(first.neededByIDs, ["new:n2"])
        XCTAssertEqual(first.dependsOnIDs, [])
        XCTAssertEqual(first.status, "ready")
        let second = try XCTUnwrap(review.tasks.first { $0.op == 1 })
        XCTAssertEqual(second.wave, 1)
        XCTAssertEqual(second.dependsOnIDs, ["new:n1"])
        XCTAssertEqual(second.dependsOn, ["First"], "the titles stay for an older phone")
        XCTAssertEqual(second.status, "blocked")
        let third = try XCTUnwrap(review.tasks.first { $0.op == 4 })
        XCTAssertEqual(third.wave, 1)
        XCTAssertEqual(third.dependsOnIDs, ["b2"])

        let context = try XCTUnwrap(review.contextTasks)
        XCTAssertEqual(context.map(\.id), ["b2"], "an op's task is a row, not context")
        XCTAssertEqual(context.first?.title, "T b2")
        XCTAssertEqual(context.first?.shownID, "b2")
        XCTAssertEqual(context.first?.wave, 0)
        XCTAssertEqual(context.first?.neededByIDs, ["new:n3"])
        XCTAssertNotNil(context.first.map(\.status))
    }

    /// A dropped task's edges go with it, so the set puts it first; the map draws it where its
    /// dropped edges had it.
    func testADroppedTaskKeepsTheWaveItsDroppedEdgesGaveIt() async throws {
        let id = try reviewIntake()
        let svc = service(runner())
        XCTAssertNil(svc.phoneReviewOp(id, token: UUID(), op: 1, action: "drop"))
        let review = try await read(svc, id)
        let second = try XCTUnwrap(review.tasks.first { $0.op == 1 })
        XCTAssertTrue(second.isDropped)
        XCTAssertEqual(second.wave, 1)
        XCTAssertEqual(second.dependsOnIDs, [], "a dropped edge draws no line")
        XCTAssertEqual(review.tasks.first { $0.op == 0 }?.neededByIDs, [])
    }

    func testTheShownIDIsTheRealIDNeverATempOne() async throws {
        let id = try reviewIntake()
        let review = try await read(service(runner()), id)
        XCTAssertNil(review.tasks.first { $0.op == 0 }?.shownID, "a task not yet created has no id to show")
        XCTAssertEqual(review.tasks.first { $0.op == 3 }?.shownID, "b1")
        XCTAssertFalse(review.tasks.contains { $0.shownID?.hasPrefix("new:") == true })
    }

    func testADroppedEditReadsAsDroppedAndUndoesThroughItsOwnOp() async throws {
        let id = try reviewIntake()
        let svc = service(runner())
        XCTAssertNil(svc.phoneReviewOp(id, token: UUID(), op: 3, action: "drop"))
        let review = try await read(svc, id)
        let edit = try XCTUnwrap(review.tasks.first { $0.op == 3 })
        XCTAssertTrue(edit.isDropped)
        XCTAssertEqual(edit.undoOp, 3, "Undo restores the dropped edit, as the inspector's Restore does")
        XCTAssertNil(svc.phoneReviewOp(id, token: UUID(), op: try XCTUnwrap(edit.undoOp), action: "restore"))
        let restored = try await read(svc, id)
        XCTAssertEqual(restored.tasks.first { $0.op == 3 }?.isDropped, false)
    }

    func testTheReviewTagMovesWithAnEditMadeAnywhere() throws {
        let id = try reviewIntake()
        let svc = service(runner())
        let before = svc.phoneReviewTag(svc.intake(id)!)
        XCTAssertNotNil(before)
        svc.dropTask(id, op: 4)
        let after = svc.phoneReviewTag(svc.intake(id)!)
        XCTAssertNotEqual(before, after)
        XCTAssertEqual(after, svc.phoneReviewTag(svc.intake(id)!), "stable while nothing changes")
        svc.restore(id, op: 4)
        XCTAssertEqual(svc.phoneReviewTag(svc.intake(id)!), before)
    }

    func testOutsideReviewTheReadRefusesAndAReleasedIntakeReadsItsResult() async throws {
        let id = try reviewIntake(state: .shaping)
        let done = try reviewIntake(state: .review)
        let svc = service(runner())
        guard case .failure(let refusal) = await svc.phoneReview(id) else { return XCTFail("a shaping intake has no review") }
        XCTAssertEqual(refusal.code, "intake_moved_on")
        guard case .failure(let unknown) = await svc.phoneReview(UUID()) else { return XCTFail() }
        XCTAssertEqual(unknown.code, "unknown_intake")

        // The edit of an existing task needs a `br` this fake does not play; the creates are the point.
        svc.dropTask(done, op: 3)
        await svc.release(done)
        let released = try await read(svc, done)
        XCTAssertEqual(released.state, "released")
        XCTAssertEqual(released.result?.taskCount, 3)
        XCTAssertFalse(released.tasks.isEmpty, "a released plan shows its tasks, read-only")
        XCTAssertFalse(released.canRelease)
    }

    // MARK: - ops

    func testReviewOpRefusesOutOfRangeUnknownActionAndMovedOn() throws {
        let id = try reviewIntake()
        let shaping = try reviewIntake(state: .shaping)
        let svc = service(runner())
        XCTAssertEqual(svc.phoneReviewOp(id, token: UUID(), op: 99, action: "drop"), "unknown_op")
        XCTAssertEqual(svc.phoneReviewOp(id, token: UUID(), op: -1, action: "drop"), "unknown_op")
        XCTAssertEqual(svc.phoneReviewOp(id, token: UUID(), op: 0, action: "explode"), "unknown_action")
        XCTAssertEqual(svc.phoneReviewOp(UUID(), token: UUID(), op: 0, action: "drop"), "unknown_intake")
        XCTAssertTrue(svc.intake(id)!.droppedOps.isEmpty, "a refusal changes nothing")

        XCTAssertEqual(svc.phoneReviewOp(shaping, token: UUID(), op: 0, action: "drop"), "intake_moved_on")
    }

    func testAReplayedTokenIsAckedWithoutApplyingTwice() throws {
        let id = try reviewIntake()
        let svc = service(runner())
        let token = UUID()
        XCTAssertNil(svc.phoneReviewOp(id, token: token, op: 0, action: "drop"))
        XCTAssertNil(svc.phoneReviewOp(id, token: UUID(), op: 0, action: "restore"))
        // The lost-ack retry of the first press arrives after the Undo: it must not drop again.
        XCTAssertNil(svc.phoneReviewOp(id, token: token, op: 0, action: "drop"))
        XCTAssertTrue(svc.intake(id)!.droppedOps.isEmpty)
    }

    // MARK: - release

    func testReleaseIsBlockedWhileDriftIsUndecidedAndStartsOnceItIsNot() async throws {
        let id = try reviewIntake()
        let br = runner(b1: "in_progress")
        let svc = service(br)
        let blocked = await svc.phoneRelease(id, token: UUID())
        XCTAssertEqual(blocked, "release_blocked")
        XCTAssertEqual(svc.intake(id)?.state, .review)
        XCTAssertFalse(br.calls.contains { $0.prefix(2) == ["br", "create"] }, "nothing written")

        XCTAssertNil(svc.phoneReviewOp(id, token: UUID(), op: 3, action: "drop"))
        let token = UUID()
        let started = await svc.phoneRelease(id, token: token)
        XCTAssertNil(started)
        XCTAssertNotEqual(svc.intake(id)?.state, .review, "acked once the release has started")
        // The ack did not wait for the release; it finishes on its own.
        for _ in 0..<400 where svc.intake(id)?.state == .releasing { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(svc.intake(id)?.state, .released)
        XCTAssertEqual(br.calls.filter { $0.prefix(2) == ["br", "create"] }.count, 3)

        // The retry of a press whose ack was lost is acked, not refused as moved on.
        let again = await svc.phoneRelease(id, token: token)
        XCTAssertNil(again)
        let late = await svc.phoneRelease(id, token: UUID())
        XCTAssertEqual(late, "intake_moved_on")
    }

    func testReleaseWithNothingLeftToWriteIsBlocked() async throws {
        let id = try reviewIntake()
        let svc = service(runner())
        for op in [0, 1, 3, 4] { XCTAssertNil(svc.phoneReviewOp(id, token: UUID(), op: op, action: "drop")) }
        let review = try await read(svc, id)
        XCTAssertFalse(review.canRelease)
        XCTAssertEqual(review.releaseHelp, "Release is blocked: there is nothing left to write.")
        let blocked = await svc.phoneRelease(id, token: UUID())
        XCTAssertEqual(blocked, "release_blocked")
    }

    func testReleaseWhenTheGraphCannotBeReadIsBlockedNotStarted() async throws {
        let id = try reviewIntake()
        let br = runner()
        br.set("br list", ("", 1))
        let svc = service(br)
        let blocked = await svc.phoneRelease(id, token: UUID())
        XCTAssertEqual(blocked, "release_blocked")
        XCTAssertEqual(svc.intake(id)?.state, .review)
        guard case .failure(let refusal) = await svc.phoneReview(id) else { return XCTFail("no review without the drift check") }
        XCTAssertEqual(refusal.code, "review_unavailable")
    }

    // MARK: - send back

    func testSendBackRefusalsComeAsTheMacsOwnSentence() throws {
        let id = try reviewIntake(preset: .fullPlan)
        let single = try reviewIntake()
        let shaping = try reviewIntake(state: .shaping, preset: .fullPlan)
        let svc = service(runner())
        let blank = svc.phoneSendBack(id, token: UUID(), note: "  ", chosen: ["new:n1"])
        XCTAssertEqual(blank, RoundsRefusal.prefix + "Write a note saying what to change.")
        let none = svc.phoneSendBack(id, token: UUID(), note: "Split it", chosen: [])
        XCTAssertEqual(none, RoundsRefusal.prefix + "Select the tasks to send back.")
        let gone = svc.phoneSendBack(id, token: UUID(), note: "Split it", chosen: ["new:zzz"])
        XCTAssertEqual(gone, RoundsRefusal.prefix + "“zzz” is no longer in this plan.")
        svc.dropTask(id, op: 4)
        let dropped = svc.phoneSendBack(id, token: UUID(), note: "Split it", chosen: ["new:n3"])
        XCTAssertEqual(dropped, RoundsRefusal.prefix + "“Third” was dropped in review. Restore it first.")
        XCTAssertEqual(svc.intake(id)?.state, .review, "nothing was sent")

        XCTAssertEqual(svc.phoneSendBack(single, token: UUID(), note: "x", chosen: ["new:n1"]),
                       RoundsRefusal.prefix + "A single task has no planning rounds to send it back to.")
        XCTAssertEqual(svc.phoneSendBack(UUID(), token: UUID(), note: "x", chosen: []), "unknown_intake")
        XCTAssertEqual(svc.phoneSendBack(shaping, token: UUID(), note: "x", chosen: ["new:n1"]), "intake_moved_on")
    }

    func testSendBackQueuesTheRevisionAndReplaysByToken() throws {
        let id = try reviewIntake(preset: .fullPlan)
        let svc = service(runner())
        let token = UUID()
        let sent = svc.phoneSendBack(id, token: token, note: "Split the first task", chosen: ["new:n1"])
        XCTAssertNil(sent, "\(String(describing: sent))")
        XCTAssertEqual(svc.intake(id)?.state, .shaping)
        // The lost-ack retry finds the intake already back in shaping: acked, not moved on.
        XCTAssertNil(svc.phoneSendBack(id, token: token, note: "Split the first task", chosen: ["new:n1"]))
    }

    // MARK: - intake.tasks

    /// The full task view in review: the review's own rows (drift, ETA) and the estimate history,
    /// with no live status asked for.
    func testTheTasksViewCarriesDriftEtaAndEstimateHistory() async throws {
        let id = try reviewIntake()
        let svc = service(runner(b1: "in_progress"))
        try EstimateHistory(intakeDirectory: IntakeStore(root: root).directory(for: id)).append([
            EstimateChange(task: "fd-1", from: nil, to: 25, source: "plan", at: Date(timeIntervalSince1970: 1_800_000_000)),
            EstimateChange(task: "fd-1", from: 25, to: 40, source: "reestimate:1", reason: "bigger", at: Date(timeIntervalSince1970: 1_800_000_900)),
        ])
        guard case .success(let tasks) = await svc.phoneTasks(id, fresh: true) else { return XCTFail("no tasks") }
        XCTAssertEqual(tasks.review.tasks.first { $0.op == 3 }?.drift?.kind, "drifted")
        XCTAssertEqual(tasks.review.projectETA?.minutes, 12, "scaled by the built-in prior")
        XCTAssertNotNil(tasks.review.waveSpans)
        XCTAssertEqual(tasks.estimateHistory.map(\.to), [25, 40])
        XCTAssertEqual(tasks.estimateHistory.last?.reason, "bigger")
        XCTAssertNil(tasks.liveStatus, "in review the drift check is a fresh read already; there is no watcher to wait for")
    }

    func testTheTasksViewRefusesAsTheReviewDoes() async throws {
        guard case .failure(let refusal) = await service(runner()).phoneTasks(UUID(), fresh: false) else { return XCTFail("refused") }
        XCTAssertEqual(refusal.code, "unknown_intake")
    }

    // MARK: - review edits

    private func title(_ svc: IntakeService, _ id: UUID, op: Int = 0) -> String? {
        if case .createBead(let b) = svc.reviewOps(id)[op] { return b.title }
        return nil
    }

    private func edit(_ svc: IntakeService, _ id: UUID, _ action: String, task: String? = nil, fields: [String: String]? = nil,
                      other: String? = nil, token: UUID = UUID()) -> String? {
        svc.phoneReviewEdit(id, token: token, action: action, task: task, fields: fields, other: other)
    }

    func testReviewEditSetsFieldsAsTheDesktopsAmendmentAndReplaysByToken() throws {
        let id = try reviewIntake()
        let svc = service(runner())
        let token = UUID()
        XCTAssertNil(edit(svc, id, "set", task: "new:n1", fields: ["title": "Renamed", "estimate": "55"], token: token))
        XCTAssertEqual(title(svc, id), "Renamed")
        guard case .createBead(let b) = svc.reviewOps(id)[0] else { return XCTFail() }
        XCTAssertEqual(b.estimateMinutes, 55)
        XCTAssertEqual(svc.amendments(id)?.editedFields[0], [.title, .estimate], "marked as edited in review, as the inspector's edit is")
        XCTAssertNil(edit(svc, id, "set", task: "new:n1", fields: ["title": "Other"], token: token), "a replay is acked")
        XCTAssertEqual(title(svc, id), "Renamed")
        // An empty estimate clears it, as the inspector's empty field does.
        XCTAssertNil(edit(svc, id, "set", task: "new:n1", fields: ["estimate": ""]))
        guard case .createBead(let cleared) = svc.reviewOps(id)[0] else { return XCTFail() }
        XCTAssertNil(cleared.estimateMinutes)
    }

    func testReviewEditOfSeveralFieldsIsAllOrNone() throws {
        let id = try reviewIntake()
        let svc = service(runner())
        XCTAssertEqual(edit(svc, id, "set", task: "new:n1", fields: ["title": "Renamed", "estimate": "abc"]), "bad_estimate")
        XCTAssertEqual(title(svc, id), "First")
        XCTAssertEqual(edit(svc, id, "set", task: "new:n1", fields: ["title": "Renamed", "estimate": "0"]),
                       RoundsRefusal.prefix + ValidationError.estimateOutOfRange(op: 0, minutes: 0).userMessage)
        XCTAssertEqual(title(svc, id), "First")
        // The title lands before the type is refused (they are taken in name order): it is put back.
        XCTAssertEqual(edit(svc, id, "set", task: "b1", fields: ["title": "Z", "type": "bug"]), "not_editable")
        guard case .editBead(_, let set, _, _) = svc.reviewOps(id)[3] else { return XCTFail() }
        XCTAssertEqual(set.title, "Edited b1")
        XCTAssertNil(svc.intake(id)?.reviewPatch.flatMap { $0.replace.isEmpty ? nil : $0 }, "nothing was left behind")
        XCTAssertEqual(edit(svc, id, "undo"), "nothing_to_undo", "a refused edit leaves no step")
    }

    func testReviewEditRefusalsNameTheirCause() throws {
        let id = try reviewIntake()
        let shaping = try reviewIntake(state: .shaping)
        let svc = service(runner())
        XCTAssertEqual(edit(svc, UUID(), "undo"), "unknown_intake")
        XCTAssertEqual(edit(svc, shaping, "set", task: "new:n1", fields: ["title": "x"]), "not_in_review")
        XCTAssertEqual(edit(svc, id, "explode"), "unknown_action")
        XCTAssertEqual(edit(svc, id, "set", task: "new:nope", fields: ["title": "x"]), "unknown_task")
        XCTAssertEqual(edit(svc, id, "set", task: nil, fields: ["title": "x"]), "unknown_task")
        XCTAssertEqual(edit(svc, id, "set", task: "new:n1", fields: ["colour": "x"]), "unknown_field")
        XCTAssertEqual(edit(svc, id, "set", task: "new:n1", fields: [:]), "no_fields")
        XCTAssertEqual(edit(svc, id, "set", task: "new:n1", fields: ["title": "  "]), "empty_title")
        XCTAssertEqual(edit(svc, id, "set", task: "b1", fields: ["labels": "a"]), "not_editable", "an edit of an existing task takes no labels")
        XCTAssertEqual(edit(svc, id, "set", task: "b2", fields: ["title": "x"]), "unknown_task", "no edge of the plan names it yet")
        XCTAssertNil(edit(svc, id, "link", task: "new:n3", other: "b2"))
        XCTAssertEqual(edit(svc, id, "set", task: "b2", fields: ["title": "x"]), "not_editable", "a task only an edge names has no fields")
        svc.dropTask(id, op: 4)
        XCTAssertEqual(edit(svc, id, "set", task: "new:n3", fields: ["title": "x"]), "not_editable", "a dropped task")
        XCTAssertEqual(title(svc, id), "First", "a refusal changes nothing")
    }

    func testReviewLinkAndUnlinkGoThroughTheAmendmentsAndRefuseWhatBreaksThePlan() throws {
        let id = try reviewIntake()
        let svc = service(runner())
        XCTAssertNil(edit(svc, id, "link", task: "new:n3", other: "new:n1"))
        XCTAssertTrue(svc.reviewOps(id).contains(.addEdge(from: .new("n3"), to: .new("n1"), kind: .blocks)))
        XCTAssertNil(edit(svc, id, "link", task: "new:n3", other: "b2"), "an existing task outside the plan's own is a candidate too")
        XCTAssertEqual(edit(svc, id, "link", task: "new:n3", other: "new:n1"), "duplicate_link")
        XCTAssertEqual(edit(svc, id, "link", task: "new:n1", other: "new:n2"), "cycle", "n2 already waits on n1")
        XCTAssertEqual(edit(svc, id, "link", task: "new:n1", other: "new:n1"), "same_task")
        XCTAssertEqual(edit(svc, id, "link", task: "new:n1", other: "new:ghost"), "unknown_task")
        XCTAssertEqual(edit(svc, id, "link", task: "new:n1", other: nil), "unknown_task")

        XCTAssertNil(edit(svc, id, "unlink", task: "new:n3", other: "new:n1"))
        XCTAssertFalse(svc.reviewOps(id).contains(.addEdge(from: .new("n3"), to: .new("n1"), kind: .blocks)))
        XCTAssertEqual(edit(svc, id, "unlink", task: "new:n3", other: "new:n1"), "no_such_link")
        // The plan's own dependency comes out the same way the graph's Delete removes it.
        XCTAssertNil(edit(svc, id, "unlink", task: "new:n2", other: "new:n1"))
        XCTAssertNil(svc.amendments(id)?.amended.ops.first { $0 == .addEdge(from: .new("n2"), to: .new("n1"), kind: .blocks) })
    }

    func testReviewUndoPutsBackTheLastEditTheMacsOwnIncluded() throws {
        let id = try reviewIntake()
        let svc = service(runner())
        XCTAssertEqual(edit(svc, id, "undo"), "nothing_to_undo")
        XCTAssertNil(edit(svc, id, "set", task: "new:n1", fields: ["title": "Renamed"]))
        XCTAssertNil(edit(svc, id, "link", task: "new:n3", other: "new:n1"))
        let token = UUID()
        XCTAssertNil(edit(svc, id, "undo", token: token))
        XCTAssertFalse(svc.reviewOps(id).contains(.addEdge(from: .new("n3"), to: .new("n1"), kind: .blocks)))
        XCTAssertEqual(title(svc, id), "Renamed", "one edit back, not two")
        XCTAssertNil(edit(svc, id, "undo", token: token), "a replayed undo is acked, not applied again")
        XCTAssertEqual(title(svc, id), "Renamed")
        XCTAssertNil(edit(svc, id, "undo"))
        XCTAssertEqual(title(svc, id), "First")
        XCTAssertNil(svc.intake(id)?.reviewPatch.flatMap { $0.replace.isEmpty ? nil : $0 })

        // An edit made on the Mac's task views is on the same history.
        TaskEditActions(service: svc, intakeID: id, undo: nil).drop(4)
        XCTAssertEqual(svc.intake(id)?.droppedOps, [4])
        XCTAssertNil(edit(svc, id, "undo"))
        XCTAssertTrue(svc.intake(id)!.droppedOps.isEmpty)
    }

    /// An undo puts back its own step only: a change made behind the history's back, to what the
    /// step changed, is not overwritten.
    func testReviewUndoRefusesAStepALaterChangeOvertook() throws {
        let id = try reviewIntake()
        let svc = service(runner())
        XCTAssertNil(edit(svc, id, "set", task: "new:n1", fields: ["title": "Renamed"]))
        XCTAssertNil(svc.setField(id, op: 0, .title, "Other"))  // not recorded
        XCTAssertEqual(edit(svc, id, "undo"), "stale")
        XCTAssertEqual(title(svc, id), "Other", "nothing was overwritten")
    }

    func testReviewUndoSkipsAStepTheWindowAlreadyUndidAndRedoFollowsEitherDoor() throws {
        let id = try reviewIntake()
        let svc = service(runner())
        let undo = UndoManager()
        undo.groupsByEvent = false
        TaskEditActions(service: svc, intakeID: id, undo: undo).setField(0, .title, "Renamed")
        undo.undo()
        XCTAssertEqual(title(svc, id), "First")
        XCTAssertEqual(edit(svc, id, "undo"), "nothing_to_undo")
        XCTAssertNil(edit(svc, id, "redo"), "the socket redoes what the window undid")
        XCTAssertEqual(title(svc, id), "Renamed")
        XCTAssertEqual(edit(svc, id, "redo"), "nothing_to_redo")
        undo.redo()
        XCTAssertEqual(title(svc, id), "Renamed", "the window's own redo of a step the socket redid changes nothing")
        // A window undo then redo on its own.
        TaskEditActions(service: svc, intakeID: id, undo: undo).setField(1, .title, "Second!")
        undo.undo()
        XCTAssertEqual(title(svc, id, op: 1), "Second")
        undo.redo()
        XCTAssertEqual(title(svc, id, op: 1), "Second!", "window redo after window undo")
        XCTAssertEqual(title(svc, id), "Renamed")
    }

    /// One history: the window's ⌘Z of its own earlier edit leaves a socket edit made since.
    func testAWindowUndoOfAnEarlierWindowEditKeepsALaterSocketEdit() throws {
        let id = try reviewIntake()
        let svc = service(runner())
        let undo = UndoManager()
        undo.groupsByEvent = false
        TaskEditActions(service: svc, intakeID: id, undo: undo).setField(0, .title, "FromWindow")
        XCTAssertNil(edit(svc, id, "link", task: "new:n3", other: "new:n1"))
        XCTAssertNil(edit(svc, id, "set", task: "new:n2", fields: ["title": "FromSocket"]))
        undo.undo()
        XCTAssertEqual(title(svc, id), "First", "the window's edit is undone")
        XCTAssertEqual(title(svc, id, op: 1), "FromSocket", "the socket's edits stay")
        XCTAssertTrue(svc.reviewOps(id).contains(.addEdge(from: .new("n3"), to: .new("n1"), kind: .blocks)))
        undo.redo()
        XCTAssertEqual(title(svc, id), "FromWindow")
        XCTAssertEqual(title(svc, id, op: 1), "FromSocket")
        XCTAssertTrue(svc.reviewOps(id).contains(.addEdge(from: .new("n3"), to: .new("n1"), kind: .blocks)))
    }

    /// And the socket's undo of a window edit, then its redo.
    func testSocketUndoUndoesAWindowEditAndRedoPutsItBack() throws {
        let id = try reviewIntake()
        let svc = service(runner())
        let undo = UndoManager()
        undo.groupsByEvent = false
        TaskEditActions(service: svc, intakeID: id, undo: undo).setField(0, .title, "FromWindow")
        XCTAssertNil(edit(svc, id, "undo"))
        XCTAssertEqual(title(svc, id), "First")
        XCTAssertNil(edit(svc, id, "redo"))
        XCTAssertEqual(title(svc, id), "FromWindow")
        // A new edit ends what was undone.
        XCTAssertNil(edit(svc, id, "undo"))
        XCTAssertNil(edit(svc, id, "set", task: "new:n2", fields: ["title": "Later"]))
        XCTAssertEqual(edit(svc, id, "redo"), "nothing_to_redo")
        XCTAssertEqual(title(svc, id), "First")
    }

    /// Two edits to the same field: the earlier one cannot be undone from under the later.
    func testAnEarlierEditsUndoIsStaleOnceALaterEditChangedTheSameThing() throws {
        let id = try reviewIntake()
        let svc = service(runner())
        let undo = UndoManager()
        undo.groupsByEvent = false
        TaskEditActions(service: svc, intakeID: id, undo: undo).setField(0, .title, "FromWindow")
        XCTAssertNil(edit(svc, id, "set", task: "new:n1", fields: ["title": "FromSocket"]))
        undo.undo()
        XCTAssertEqual(title(svc, id), "FromSocket", "the later edit is not wiped")
        XCTAssertNil(edit(svc, id, "undo"))
        XCTAssertEqual(title(svc, id), "FromWindow", "its own undo puts back what it found")
    }

    // MARK: - undo and redo are validated over later edits

    private func noProblems(_ svc: IntakeService, _ id: UUID) -> Bool {
        guard let am = svc.amendments(id), let graph = svc.triageGraph(id) else { return false }
        if case .failure = ChangeSetValidator.validate(am.amended, against: graph) { return false }
        return true
    }

    /// The window removes n2 -> n1, the socket links n1 -> n2, and the window's cmd-Z of the first would
    /// put n2 -> n1 back: a cycle. It does nothing, and the step stays.
    func testAWindowUndoThatWouldCloseACycleIsRefused() throws {
        let id = try reviewIntake()
        let svc = service(runner())
        let undo = UndoManager()
        undo.groupsByEvent = false
        TaskEditActions(service: svc, intakeID: id, undo: undo).removeEdge(2)
        XCTAssertNil(edit(svc, id, "link", task: "new:n1", other: "new:n2"))
        let first = try XCTUnwrap(svc.reviewHistory[id]?.first?.id)
        undo.undo()
        XCTAssertEqual(svc.undoReviewStep(id, step: first), .stale)
        let ops = svc.reviewOps(id)
        XCTAssertTrue(svc.amendments(id)!.amended.ops.contains(.addEdge(from: .new("n1"), to: .new("n2"), kind: .blocks)))
        XCTAssertFalse(svc.amendments(id)!.amended.ops.contains(.addEdge(from: .new("n2"), to: .new("n1"), kind: .blocks)), "\(ops)")
        XCTAssertTrue(noProblems(svc, id), "the review still loads and validates")
        XCTAssertNotNil(svc.reviewHistory[id]?.first { $0.id == first }, "the step stays")
    }

    func testAnUndoThatWouldDuplicateAnEdgeIsRefused() throws {
        let id = try reviewIntake()
        let svc = service(runner())
        XCTAssertNil(edit(svc, id, "link", task: "new:n3", other: "new:n1"))
        XCTAssertNil(edit(svc, id, "unlink", task: "new:n3", other: "new:n1"))
        let unlink = try XCTUnwrap(svc.reviewHistory[id]?.last?.id)
        XCTAssertNil(edit(svc, id, "link", task: "new:n3", other: "new:n1"))
        XCTAssertEqual(svc.undoReviewStep(id, step: unlink), .stale, "undoing the unlink would hold the edge twice")
        let edges = svc.amendments(id)!.amended.ops.filter { $0 == .addEdge(from: .new("n3"), to: .new("n1"), kind: .blocks) }
        XCTAssertEqual(edges.count, 1)
    }

    /// A stale step from another round is dropped; this round's steps are not wiped with it.
    func testAStaleStepOfAnotherRoundKeepsThisRoundsHistory() throws {
        let id = try reviewIntake()
        let svc = service(runner())
        XCTAssertNil(edit(svc, id, "set", task: "new:n1", fields: ["title": "Round one"]))
        let roundOne = try XCTUnwrap(svc.reviewHistory[id]?.first?.id)
        // A new round replaces the plan; its edits are recorded over it.
        var next = try XCTUnwrap(svc.intake(id)?.changeSet)
        next.graphObservedAt = Date(timeIntervalSince1970: 1_800_001_000)
        svc.replaceReviewRoundForTesting(id, next)
        XCTAssertNil(edit(svc, id, "set", task: "new:n2", fields: ["title": "Round two A"]))
        XCTAssertNil(edit(svc, id, "set", task: "new:n3", fields: ["title": "Round two B"]))
        XCTAssertEqual(svc.undoReviewStep(id, step: roundOne), .stale)
        XCTAssertEqual(svc.reviewHistory[id]?.count, 2, "only the old round's step went")
        XCTAssertNil(edit(svc, id, "undo"))
        XCTAssertEqual(title(svc, id, op: 4), "Third")
        XCTAssertNil(edit(svc, id, "redo"))
        XCTAssertEqual(title(svc, id, op: 4), "Round two B")
    }
}
