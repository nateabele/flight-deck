import Foundation
import IntakeKit

/// Planning on a server: the app's own rounds (`IntakeRunner`), from an intent to a change set, and that change
/// set to tasks in br. What the app asks a person between the two, `release` does when it is called.
struct FactoryPlan {
    enum Seats {
        /// Each turn is a job in the mailbox: a prompt, and a file for the answer.
        case mailbox
        /// Each turn is a process of the agent's own CLI, with nothing around it.
        case processes
    }

    let project: String
    let state: URL
    let br: String
    var intakes: IntakeStore { IntakeStore(root: state.appendingPathComponent("intakes", isDirectory: true)) }

    // MARK: plan

    func newIntake(intent: String, preset: Preset, models: AvailableModels, refinements: Int?, polishes: Int?) throws -> UUID {
        guard var config = PresetExpansion.config(for: preset, available: models) else { throw Factory.Failure("this preset has no planning rounds") }
        if let refinements { config.refinementCap = refinements }
        if let polishes { config.polishCap = polishes }
        var intake = Intake(projectPath: project, intent: intent)
        intake.chosenPreset = preset
        intake.roundConfig = config
        intake.state = .shaping
        try intakes.save(intake)
        return intake.id
    }

    func newest(_ states: Set<IntakeState>) -> UUID? { intakes.all().first { states.contains($0.state) }?.id }

    /// Runs the rounds that are left. The diagnosis when they stopped short.
    func run(_ id: UUID, seats: Seats, staleAfter: TimeInterval, say: @escaping @Sendable (String) -> Void) async throws -> Diagnosis? {
        try await FactoryGit.prepare(project)
        if !FileManager.default.fileExists(atPath: project + "/.beads") {
            let out = try await SystemFlywheelProcessRunner().run(br, ["init"], cwd: project)
            guard out.exitCode == 0 else { throw Factory.Failure("br init failed: \(out.stdout.prefix(300))") }
        }
        let tapes = TapeStore(intakeDirectory: intakes.directory(for: id))
        // Also what makes a round that failed run again.
        _ = try tapes.appendCommand(.toReview)
        var environment = ProcessInfo.processInfo.environment
        if br.contains("/") { environment["PATH"] = (br as NSString).deletingLastPathComponent + ":" + (environment["PATH"] ?? "") }
        let runner: any CommandRunner
        switch seats {
        case .mailbox: runner = MailboxSeats(mailbox: try Mailbox(state: state), project: project, staleAfter: staleAfter, say: say)
        case .processes: runner = SystemCommandRunner()
        }
        let executor = RoundExecutor(runner: runner, graphReader: GraphReader(runner: SystemCommandRunner(), brPath: br, environment: environment),
                                     // Nothing to confine with the mailbox, whose workers are not our processes; for the
                                     // other one the caller had to say so (`--unconfined`).
                                     sandbox: .disabled)
        let rounds = Task { await IntakeRunner(root: intakes.root, intakeID: id, executor: executor, environment: environment).run() }
        let watch = Task {
            var known = tapes.loadTape().checkpoints.count, current = ""
            var isLast = false
            while !isLast {
                // Once more after the rounds ended, for the last of them.
                isLast = Task.isCancelled
                if FactorySignals.isStopping { rounds.cancel() }
                let tape = tapes.loadTape()
                for cp in tape.checkpoints.dropFirst(known) {
                    let note = cp.record.note.map { ": " + $0.split(whereSeparator: \.isNewline).joined(separator: " · ").prefix(300) } ?? ""
                    say("\(cp.stage.rawValue) \(cp.round) is done\(note)")
                }
                known = max(known, tape.checkpoints.count)
                if let round = tape.roundInProgress, "\(round.stage.rawValue) \(round.round)" != current { current = "\(round.stage.rawValue) \(round.round)"; say("\(current) begins") }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        let status = await rounds.value
        watch.cancel()
        await watch.value
        let tape = tapes.loadTape()
        guard status == .reachedReview else {
            return tape.pauseDiagnosis ?? Diagnosis(category: .harnessError, detail: "planning ended as \(status.rawValue)", action: "Run it again with --resume.")
        }
        guard let found = plan(id) else { throw Factory.Failure("the rounds are done, but no checkpoint has a change set") }
        var intake = try intakes.load(id: id)
        intake.changeSet = found.changeSet
        intake.state = .review
        try intakes.save(intake)
        return nil
    }

    /// The change set of the newest checkpoint that has one, and the graph it was checked against.
    private func plan(_ id: UUID) -> (changeSet: ChangeSet, graph: GraphSnapshot, checkpoint: URL)? {
        let tapes = TapeStore(intakeDirectory: intakes.directory(for: id))
        for checkpoint in tapes.loadTape().checkpoints.reversed() {
            let folder = tapes.checkpointDirectory(checkpoint.id)
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("changeset.json")) else { continue }
            guard let changeSet = try? ChangeSet.decode(data), let graph = try? Data(contentsOf: folder.appendingPathComponent("graph.json")),
                  let snapshot = try? IntakeJSON.decoder.decode(GraphSnapshot.self, from: graph) else { return nil }
            return (changeSet, snapshot, folder)
        }
        return nil
    }

    func checkpoint(_ id: UUID) -> URL? { plan(id)?.checkpoint }

    // MARK: release

    struct Released { var ids: [String: String], warnings: [String], folder: String? }

    /// Writes the change set to br: all of it, or up to the step that failed, which a second release goes on from.
    func release(_ id: UUID) async throws -> Released {
        try await FactoryGit.prepare(project)
        var intake = try intakes.load(id: id)
        guard [.review, .partiallyReleased].contains(intake.state), let changeSet = intake.changeSet, let known = plan(id) else {
            throw Factory.Failure("intake \(id) is \(intake.state.rawValue): there is nothing to release")
        }
        let tapes = TapeStore(intakeDirectory: intakes.directory(for: id)), visuals = DiskVisualStore(tape: tapes)
        let markdown = tapes.headPlanCheckpoint(in: tapes.loadTape()).flatMap(tapes.effectivePlan(checkpoint:)) ?? ""
        let ids = visuals.visuals()
        func validate(_ graph: GraphSnapshot) throws -> ValidatedChangeSet {
            switch ChangeSetValidator.validate(changeSet, against: graph, knownVisuals: Set(ids.map(\.rawValue))) {
            case .success(let good): return good
            case .failure(let bad): throw Factory.Failure("the change set does not fit the tasks: " + bad.errors.map(\.userMessage).joined(separator: "; "))
            }
        }
        let current = try await GraphReader(runner: SystemCommandRunner(), brPath: br, environment: ProcessInfo.processInfo.environment).read(project: project)
        let drift = DriftClassifier.classify(try validate(known.graph), current: current).compactMap { (drift: OpDrift) -> String? in
            switch drift { case .holds: nil; case .drifted(let why, _), .impossible(let why): why }
        }
        // In the app a person confirms each. Nobody is asked here, and a task that changed since the plan was made
        // may be another plan's by now.
        guard drift.isEmpty else { throw Factory.Failure("tasks changed since this was planned: \(drift.joined(separator: "; ")). Plan again") }
        let validated = try validate(current)
        let refused = BeadFieldRules.problems(in: validated.changeSet)
        guard refused.isEmpty else { throw Factory.Failure("br would refuse: " + refused.map(\.message).joined(separator: "; ")) }

        // The plan goes to main first, so that every worktree has it when its tasks point to it.
        var slug: String?, warnings = validated.warnings
        if !markdown.isEmpty {
            let repo = URL(fileURLWithPath: project, isDirectory: true)
            let name = PlanExporter.resolveSlug(title: String(intake.intent.prefix(60)), intakeID: id.uuidString) { RepoCommitter.owner(of: $0, repo: repo) }
            var states: [VisualID: BlockState] = [:]
            for block in PlanVisualFence.blocks(in: markdown) { states[block.id] = visuals.blockState(block.id) }
            let export = try PlanExporter.export(plan: markdown, slug: name, intakeID: id.uuidString, store: visuals, blockStates: states)
            _ = try await RepoCommitter().commit(export, repo: repo)
            slug = export.slug
            warnings += export.warnings
        }
        let outcome = await BeadWriter(brPath: br, actor: "flightdeck-intake:\(id.uuidString)", planSlug: slug, stampIntake: id)
            .apply(ApplyPlanner.plan(validated, skipping: []), project: project, created: intake.release?.idMap ?? [:])
        intake.release = ReleaseRecord(releasedAt: Date(), appliedSteps: outcome.applied, idMap: outcome.idMap, error: outcome.error, warnings: warnings)
        intake.state = outcome.error == nil ? .released : .partiallyReleased
        try intakes.save(intake)
        if let error = outcome.error { throw Factory.Failure("only \(outcome.applied) steps were written: \(error). Run release again to go on") }
        return Released(ids: outcome.idMap, warnings: warnings, folder: slug.map { "\(PlanExporter.plansRoot)/\($0)" })
    }
}

/// Runs a planning turn by asking a worker. `RoundExecutor` believes it starts claude: this reads the command line
/// that `HeadlessCommand` built, and answers with the output that claude would have written. So the rounds, their
/// checks and their corrections are the app's, unchanged.
struct MailboxSeats: CommandRunner {
    let mailbox: Mailbox
    let project: String
    let staleAfter: TimeInterval
    let say: @Sendable (String) -> Void

    func run(executable: String, arguments: [String], cwd: URL, environment: [String: String], processGroup: Bool,
             onSpawn: (@Sendable (Int32) -> Void)?) async throws -> CommandResult {
        try await run(executable: executable, arguments: arguments, cwd: cwd, environment: environment, processGroup: processGroup, onSpawn: onSpawn, onStdout: nil)
    }

    func run(executable: String, arguments: [String], cwd: URL, environment: [String: String], processGroup: Bool,
             onSpawn: (@Sendable (Int32) -> Void)?, onStdout: (@Sendable (Data) -> Void)?) async throws -> CommandResult {
        guard (executable as NSString).lastPathComponent == "claude", let prompt = Self.value("-p", arguments), let schema = Self.value("--json-schema", arguments) else {
            return try await SystemCommandRunner().run(executable: executable, arguments: arguments, cwd: cwd, environment: environment,
                                                       processGroup: processGroup, onSpawn: onSpawn, onStdout: onStdout)
        }
        let id = "seat-\(UUID().uuidString.prefix(8).lowercased())", session = Self.value("--resume", arguments) ?? id
        let answers = mailbox.root.appendingPathComponent("answers", isDirectory: true)
        try FileManager.default.createDirectory(at: answers, withIntermediateDirectories: true)
        let answer = answers.appendingPathComponent(id + ".json"), history = answers.appendingPathComponent(session + ".md")
        // Another worker may get the correction, and has not seen what it corrects.
        let before = (try? String(contentsOf: history, encoding: .utf8)).map { "Earlier in this conversation:\n\n\($0)\n\n---\n\nNow:\n\n" } ?? ""
        let writes = Self.value("--tools", arguments) == HeadlessCommand.claudeWriteTools
        let text = """
            \(before)\(prompt)

            ---
            How to answer: write ONE JSON object that fits this JSON schema, and nothing else, to \(answer.path)
            \(schema)
            \(writes ? "Edit files only in \(cwd.path)." : "Change no other file: this turn only reads.")
            Then run `fd-factory worker done \(id)`. If you cannot answer, run `fd-factory worker fail \(id) --reason "<why>"`.
            """
        let title = prompt.split(separator: "\n").first.map { String($0.prefix(100)) } ?? "planning turn"
        try mailbox.post(.init(id: id, kind: .seat, task: id, title: title, project: project, worktree: cwd.path, prompt: text, answerFile: answer.path,
                               agent: "claude", model: Self.value("--model", arguments), knobs: Self.value("--effort", arguments).map { ["effort": $0] }, createdAt: Date()))
        do {
            while true {
                try await Task.sleep(for: .milliseconds(400))
                if let taken = try? mailbox.taken(id), let sign = mailbox.lastSign(taken), Date().timeIntervalSince(sign) > staleAfter {
                    say("\(taken.worker ?? "a worker") went silent on \(id): the next worker gets it")
                    mailbox.putBack(taken)
                }
                guard let done = mailbox.jobs(.finished).first(where: { $0.id == id }), let report = done.report else { continue }
                mailbox.archive(done)
                guard report.ok, let data = try? Data(contentsOf: answer), let object = try? JSONSerialization.jsonObject(with: data) else {
                    return CommandResult(stdout: Data(), stderr: report.text ?? "the answer is not JSON", exitCode: 1)
                }
                try? Data("\(before)\(prompt)\n\nYour answer was:\n\(String(decoding: data, as: UTF8.self))".utf8).write(to: history, options: .atomic)
                let line = try JSONSerialization.data(withJSONObject: ["type": "result", "subtype": "success", "is_error": false, "session_id": session, "structured_output": object])
                    + Data("\n".utf8)
                onStdout?(line)
                return CommandResult(stdout: line, stderr: "", exitCode: 0)
            }
        } catch {
            mailbox.withdraw { $0.id == id }
            throw error
        }
    }

    private static func value(_ flag: String, _ arguments: [String]) -> String? {
        arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
    }
}
