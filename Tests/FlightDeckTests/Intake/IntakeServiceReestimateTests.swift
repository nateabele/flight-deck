import XCTest
import IntakeKit
@testable import FlightDeck

/// The estimator's run after a wave (spec §8.2–8.4): one headless turn on the intake's encoder
/// seat, at most one repair turn, then only the changed estimates written.
@MainActor
final class IntakeServiceReestimateTests: XCTestCase {
    /// Hands back canned codex answers in order and records every command.
    private final class ScriptedHeadless: HeadlessRunner, @unchecked Sendable {
        private(set) var commands: [[String]] = []
        var answers: [String]
        init(_ answers: [String]) { self.answers = answers }
        func run(_ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
                 cwd: URL) async throws -> (stdout: Data, stderr: String, exitCode: Int32) {
            commands.append(command.arguments)
            let answer = answers.count > 1 ? answers.removeFirst() : (answers.first ?? "{}")
            return (codexOK("T1", answer).stdout, "", 0)
        }
    }

    /// `git log` for the files a finished task changed; everything else fails.
    private final class GitRunner: FlywheelProcessRunner, @unchecked Sendable {
        private(set) var calls: [[String]] = []
        func run(_ executable: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
            calls.append([executable] + args)
            guard executable == "git" else { return ("", 1) }
            return ("Sources/A.swift\n\nSources/B.swift\nSources/A.swift\n", 0)
        }
    }

    @MainActor
    private final class LeaseResolver: AccountResolving {
        var result: Result<ResolvedAccount, AccountResolutionError>
        private(set) var released: [AccountLease] = []
        /// Called on each acquire, before it answers.
        var onAcquire: () -> Void = {}
        init(_ result: Result<ResolvedAccount, AccountResolutionError>) { self.result = result }
        func billing(_ agent: AgentID, project: String) -> AccountBilling { AccountBilling(text: "stub") }
        func acquire(_ agent: AgentID, project: String) -> Result<ResolvedAccount, AccountResolutionError> { onAcquire(); return result }
        func acquire(_ choice: AccountChoice, agent: AgentID) -> Result<ResolvedAccount, AccountResolutionError> { onAcquire(); return result }
        func release(_ lease: AccountLease) { released.append(lease) }
        func adopt(_ lease: AccountLease) {}
    }

    private var root: URL!
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private var logged: [SwarmLogEntry] = []
    private var closedDuringRun: Set<String> = []
    /// How many runs got as far as their first turn (`onStart`).
    private var started = 0

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("IntakeServiceReestimateTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private static let valid = #"{"estimates":[{"id":"fd-2","minutes":40,"reason":"slower than planned"},{"id":"fd-3","minutes":30,"reason":"no change"}]}"#
    /// fd-1 is done: not a task to re-estimate.
    private static let invalid = #"{"estimates":[{"id":"fd-1","minutes":40,"reason":"r"}]}"#

    /// fd-1 done (32 min against 25), fd-2 in progress, fd-3 ready at 30.
    private func rig(encoder: Bool = true, headless: ScriptedHeadless, git: GitRunner = GitRunner())
        throws -> (IntakeService, UUID, TaskSet, TaskActuals) {
        let store = IntakeStore(root: root)
        var intake = Intake(projectPath: root.appendingPathComponent("project").path, intent: "Ship it")
        intake.state = .released
        if encoder {
            var config = try XCTUnwrap(PresetExpansion.config(for: .fullPlan, available: .defaults))
            config.encoder = ModelChoice(agent: .codex, model: "gpt-test", effort: "high")
            intake.roundConfig = config
        }
        let ops: [ChangeOp] = (1...3).map { .createBead(NewBead(tempId: "n\($0)", title: "Task \($0)", description: "d\($0)", taskKind: "ui")) }
        let idMap = ["n1": "fd-1", "n2": "fd-2", "n3": "fd-3"]
        intake.changeSet = ChangeSet(graphObservedAt: t0, ops: ops)
        intake.release = ReleaseRecord(releasedAt: t0, appliedSteps: 3, idMap: idMap)
        try store.save(intake)
        try EstimateHistory(intakeDirectory: store.directory(for: intake.id)).append([
            EstimateChange(task: "fd-1", from: nil, to: 25, source: "plan", at: t0),
            EstimateChange(task: "fd-2", from: nil, to: 25, source: "plan", at: t0),
            EstimateChange(task: "fd-3", from: nil, to: 30, source: "plan", at: t0),
        ])
        let live = [
            "fd-1": BeadSnapshot(id: "fd-1", title: "Task 1", status: "closed", estimatedMinutes: 25,
                                 closeReason: "Shipped with the editor"),
            "fd-2": BeadSnapshot(id: "fd-2", title: "Task 2", status: "in_progress", assignee: "Agent2", estimatedMinutes: 25),
            "fd-3": BeadSnapshot(id: "fd-3", title: "Task 3", status: "open", estimatedMinutes: 30),
        ]
        let set = TaskSet(changeSet: intake.changeSet!, graph: nil, live: live, idMap: idMap)
        let actuals = TaskActuals(byTask: [
            "fd-1": .init(closedMinutes: 32, firstClaim: t0.addingTimeInterval(60), isClosed: true),
            "fd-2": .init(closedMinutes: 0, runningSince: t0.addingTimeInterval(3600), firstClaim: t0.addingTimeInterval(3600)),
        ])
        let service = IntakeService(store: store, headless: headless, processRunner: git,
                                    inject: { _, _, _, _ in true }, hasSession: { _, _ in false },
                                    now: { [t0] in t0.addingTimeInterval(7200) })
        return (service, intake.id, set, actuals)
    }

    private func run(_ service: IntakeService, _ id: UUID, _ set: TaskSet, _ actuals: TaskActuals,
                     backend: FakeSwarmBackend, wave: Int = 0, label: Int = 1) async -> IntakeService.ReestimateOutcome {
        await service.reestimate(id, wave: wave, label: label, set: set, actuals: actuals, now: t0.addingTimeInterval(7200),
                                 backend: backend, onStart: { [unowned self] in self.started += 1 },
                                 isOpen: { [closedDuringRun] in !closedDuringRun.contains($0) },
                                 log: { [unowned self] in self.logged.append($0) })
    }

    /// The prompt the last run wrote for the estimator to read: the argument holds only its path.
    private func promptFile(_ service: IntakeService, _ id: UUID) throws -> String {
        try String(contentsOf: service.directory(id).appendingPathComponent("reestimate-prompt.md"), encoding: .utf8)
    }

    private func history(_ service: IntakeService, _ id: UUID) -> [EstimateChange] {
        EstimateHistory(intakeDirectory: service.directory(id)).read()
    }

    func testAValidAnswerWritesChangedEstimatesHistoryAndOneLogEntry() async throws {
        let headless = ScriptedHeadless([Self.valid])
        let git = GitRunner()
        let (service, id, set, actuals) = try rig(headless: headless, git: git)
        let backend = FakeSwarmBackend(log: SwarmCallLog())

        let outcome = await run(service, id, set, actuals, backend: backend)

        XCTAssertEqual(outcome, .applied(changed: 1))
        XCTAssertEqual(backend.estimates.map(\.0), ["fd-2"])
        XCTAssertEqual(backend.estimates.map(\.1), [40])
        let written = history(service, id).filter { $0.source == "reestimate:1" }
        XCTAssertEqual(written, [EstimateChange(task: "fd-2", from: 25, to: 40, source: "reestimate:1",
                                                reason: "slower than planned", at: t0.addingTimeInterval(7200),
                                                basis: .agentWallTime)])
        XCTAssertEqual(logged.map(\.kind), [.reestimate])
        XCTAssertEqual(logged.first?.detail, "wave 1: 1 changed")
        XCTAssertEqual(started, 1)

        XCTAssertEqual(headless.commands.count, 1)
        let prompt = try promptFile(service, id)
        XCTAssertTrue(prompt.contains("took 32 min (estimate 25)"), prompt)
        XCTAssertTrue(prompt.contains("Sources/A.swift, Sources/B.swift"), "the done task's files, unique")
        XCTAssertTrue(prompt.contains("Close reason: Shipped with the editor."))
        XCTAssertFalse(headless.commands[0].contains("resume"))
        XCTAssertEqual(git.calls, [["git", "log", "--all", "--name-only", "--format=", "-E",
                                    "--grep=" + Reestimate.commitGrepPattern("fd-1")]],
                       "git runs for the done task only, matching its whole id")
    }

    func testAFailedEstimateWriteSkipsThatTaskAndLogsAnError() async throws {
        let headless = ScriptedHeadless([#"{"estimates":[{"id":"fd-2","minutes":40,"reason":"r"},{"id":"fd-3","minutes":45,"reason":"r"}]}"#])
        let (service, id, set, actuals) = try rig(headless: headless)
        let backend = FakeSwarmBackend(log: SwarmCallLog())
        backend.estimateFails = ["fd-2"]

        let outcome = await run(service, id, set, actuals, backend: backend)

        XCTAssertEqual(outcome, .applied(changed: 1))
        XCTAssertEqual(backend.estimates.map(\.0), ["fd-3"])
        XCTAssertEqual(history(service, id).filter { $0.source == "reestimate:1" }.map(\.task), ["fd-3"])
        XCTAssertEqual(logged.map(\.kind), [.error, .reestimate])
        XCTAssertEqual(logged.first?.task, "fd-2")
        XCTAssertEqual(logged.last?.detail, "wave 1: 1 changed")
    }

    func testATaskThatClosedDuringTheRunKeepsItsEstimate() async throws {
        let headless = ScriptedHeadless([#"{"estimates":[{"id":"fd-2","minutes":40,"reason":"r"},{"id":"fd-3","minutes":45,"reason":"r"}]}"#])
        let (service, id, set, actuals) = try rig(headless: headless)
        let backend = FakeSwarmBackend(log: SwarmCallLog())
        closedDuringRun = ["fd-3"]

        let outcome = await run(service, id, set, actuals, backend: backend)

        XCTAssertEqual(outcome, .applied(changed: 1))
        XCTAssertEqual(backend.estimates.map(\.0), ["fd-2"])
    }

    func testABadAnswerGetsOneRepairTurnOnTheSameSession() async throws {
        let headless = ScriptedHeadless([Self.invalid, Self.valid])
        let (service, id, set, actuals) = try rig(headless: headless)
        let backend = FakeSwarmBackend(log: SwarmCallLog())

        let outcome = await run(service, id, set, actuals, backend: backend)

        XCTAssertEqual(outcome, .applied(changed: 1))
        XCTAssertEqual(headless.commands.count, 2)
        let repair = headless.commands[1]
        XCTAssertTrue(repair.contains("resume"), "the repair turn resumes: \(repair)")
        XCTAssertTrue(repair.contains("T1"))
        XCTAssertTrue(repair.last?.contains(Reestimate.Problem.unknownTask("fd-1").message) ?? false)
    }

    func testAnUnreadableAnswerCountsAsARejection() async throws {
        let headless = ScriptedHeadless([#"{"estimates":"soon"}"#, Self.valid])
        let (service, id, set, actuals) = try rig(headless: headless)
        let backend = FakeSwarmBackend(log: SwarmCallLog())

        let outcome = await run(service, id, set, actuals, backend: backend)

        XCTAssertEqual(outcome, .applied(changed: 1))
        XCTAssertEqual(headless.commands.count, 2)
        XCTAssertTrue(headless.commands[1].contains("resume"))
    }

    func testTwoBadAnswersKeepTheOldEstimates() async throws {
        let headless = ScriptedHeadless([Self.invalid, Self.invalid])
        let (service, id, set, actuals) = try rig(headless: headless)
        let backend = FakeSwarmBackend(log: SwarmCallLog())

        let outcome = await run(service, id, set, actuals, backend: backend)

        let problem = Reestimate.Problem.unknownTask("fd-1")
        XCTAssertEqual(outcome, .failed(problem.message))
        XCTAssertTrue(backend.estimates.isEmpty)
        XCTAssertEqual(logged.map(\.kind), [.error])
        XCTAssertEqual(logged.first?.detail, "re-estimate: " + problem.message)
        XCTAssertTrue(history(service, id).allSatisfy { !$0.source.hasPrefix("reestimate") })
        XCTAssertEqual(headless.commands.count, 2, "one repair turn, no more")
    }

    func testNoEncoderSeatDefers() async throws {
        let headless = ScriptedHeadless([Self.valid])
        let (service, id, set, actuals) = try rig(encoder: false, headless: headless)
        let backend = FakeSwarmBackend(log: SwarmCallLog())

        let outcome = await run(service, id, set, actuals, backend: backend)

        XCTAssertEqual(outcome, .deferred("no estimator agent"))
        XCTAssertEqual(started, 0, "a deferred run never started")
        XCTAssertTrue(headless.commands.isEmpty)
        XCTAssertTrue(backend.estimates.isEmpty)
        XCTAssertTrue(logged.isEmpty)
    }

    func testNoAccountDefersAndATakenLeaseIsReleased() async throws {
        let headless = ScriptedHeadless([Self.valid])
        let (service, id, set, actuals) = try rig(headless: headless)
        let backend = FakeSwarmBackend(log: SwarmCallLog())

        let refused = LeaseResolver(.failure(.poolUnavailable("codex-subs", .codex)))
        service.accountResolver = refused
        let deferred = await run(service, id, set, actuals, backend: backend)
        XCTAssertEqual(deferred, .deferred("no capacity"))
        XCTAssertEqual(started, 0)
        XCTAssertTrue(headless.commands.isEmpty)

        let lease = SwarmFixtures.lease("codex-subs", "Acct 1")
        let leasing = LeaseResolver(.success(ResolvedAccount(agent: .codex, account: nil, lease: lease, label: "Acct 1")))
        service.accountResolver = leasing
        let applied = await run(service, id, set, actuals, backend: backend)
        XCTAssertEqual(applied, .applied(changed: 1))
        XCTAssertEqual(started, 1)
        XCTAssertEqual(leasing.released, [lease])
    }

    /// The prompt names the plan's own wave; the history and the log name it as a person counts
    /// it, as the released bar does.
    func testTheHistoryAndLogUseTheLabelThePromptTheWave() async throws {
        let headless = ScriptedHeadless([Self.valid])
        let (service, id, set, actuals) = try rig(headless: headless)
        let backend = FakeSwarmBackend(log: SwarmCallLog())

        let outcome = await run(service, id, set, actuals, backend: backend, wave: 1, label: 1)

        XCTAssertEqual(outcome, .applied(changed: 1))
        XCTAssertEqual(history(service, id).filter { $0.source.hasPrefix("reestimate") }.map(\.source), ["reestimate:1"])
        XCTAssertEqual(logged.last?.detail, "wave 1: 1 changed")
        let prompt = try promptFile(service, id)
        XCTAssertTrue(prompt.contains("wave 2 has"), prompt)
    }

    /// The Quarry plan (175 KB) went to Codex as one argument, past Linux's 128 KiB limit for it:
    /// "exec /sbin/docker-init: argument list too long". The argument is a pointer to a file now.
    func testThePromptTravelsInAFileAndTheArgumentIsAPointer() async throws {
        let headless = ScriptedHeadless([Self.valid])
        let (service, id, set, actuals) = try rig(headless: headless)
        _ = await run(service, id, set, actuals, backend: FakeSwarmBackend(log: SwarmCallLog()))

        let file = service.directory(id).appendingPathComponent("reestimate-prompt.md")
        let argument = try XCTUnwrap(headless.commands.first?.last)
        XCTAssertEqual(argument, Reestimate.pointerPrompt(file: file.path))
        XCTAssertLessThan(argument.utf8.count, 1_000)
        XCTAssertGreaterThan(try promptFile(service, id).utf8.count, argument.utf8.count)
        XCTAssertTrue(try promptFile(service, id).contains("## Tasks to re-estimate"))
    }

    /// The facts, `git log` included, are gathered before the lease is taken, so the lease is held
    /// only for the estimator's turns; a done task's files are read once, not on every run.
    func testFactsAreGatheredBeforeTheLeaseAndEachTasksFilesAreReadOnce() async throws {
        let headless = ScriptedHeadless([Self.valid])
        let git = GitRunner()
        let (service, id, set, actuals) = try rig(headless: headless, git: git)
        let lease = SwarmFixtures.lease("codex-subs", "Acct 1")
        let leasing = LeaseResolver(.success(ResolvedAccount(agent: .codex, account: nil, lease: lease, label: "Acct 1")))
        var gitCallsAtLease: [Int] = []
        leasing.onAcquire = { gitCallsAtLease.append(git.calls.count) }
        service.accountResolver = leasing

        _ = await run(service, id, set, actuals, backend: FakeSwarmBackend(log: SwarmCallLog()))
        _ = await run(service, id, set, actuals, backend: FakeSwarmBackend(log: SwarmCallLog()))

        XCTAssertEqual(gitCallsAtLease, [1, 1], "git ran before the first lease, and not again")
        XCTAssertEqual(git.calls.count, 1)
        XCTAssertTrue(try promptFile(service, id).contains("Sources/A.swift, Sources/B.swift"),
                      "the second prompt has the files from the cache")
    }

    /// Every member over its hard limit and nothing leased: the estimate waits.
    func testAnOverLimitAccountWithNoLeaseDefers() async throws {
        let headless = ScriptedHeadless([Self.valid])
        let (service, id, set, actuals) = try rig(headless: headless)
        let backend = FakeSwarmBackend(log: SwarmCallLog())
        service.accountResolver = LeaseResolver(.success(ResolvedAccount(
            agent: .codex, account: nil, lease: nil, label: "Work pool",
            notice: AccountNotice(title: "Over the limit", body: "Every account is over its hard limit."))))

        let outcome = await run(service, id, set, actuals, backend: backend)

        XCTAssertEqual(outcome, .deferred("no capacity"))
        XCTAssertTrue(headless.commands.isEmpty)
        XCTAssertTrue(backend.estimates.isEmpty)
    }

    /// The failure path hands the lease back too, and its log line is short: the decoder's words
    /// went to the repair turn only.
    func testTheLeaseIsReleasedWhenTheAnswerIsRejectedTwice() async throws {
        let headless = ScriptedHeadless([#"{"estimates":"soon"}"#, #"{"estimates":"later"}"#])
        let (service, id, set, actuals) = try rig(headless: headless)
        let backend = FakeSwarmBackend(log: SwarmCallLog())
        let lease = SwarmFixtures.lease("codex-subs", "Acct 1")
        let leasing = LeaseResolver(.success(ResolvedAccount(agent: .codex, account: nil, lease: lease, label: "Acct 1")))
        service.accountResolver = leasing

        let outcome = await run(service, id, set, actuals, backend: backend)

        XCTAssertEqual(outcome, .failed("the estimator's answer could not be read"))
        XCTAssertEqual(leasing.released, [lease])
        XCTAssertEqual(logged.map(\.detail), ["re-estimate: the estimator's answer could not be read"])
        XCTAssertTrue(headless.commands[1].last?.contains("could not be read as the JSON the schema asks for (") ?? false,
                      "the repair turn carries the decoder's words")
    }
}
