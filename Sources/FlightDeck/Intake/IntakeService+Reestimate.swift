import Foundation
import IntakeKit

/// Re-estimation after a wave (spec §8.2–8.4): the intake's encoder seat, read-only, re-estimates
/// the swarm's open tasks from what the finished ones really took. Only the estimates it changes
/// are written, each with an `estimate-history` line.
extension IntakeService {
    enum ReestimateOutcome: Equatable { case applied(changed: Int), deferred(String), failed(String) }

    /// Runs one estimator turn (plus at most one repair turn), then applies the result. `wave` is
    /// the `TaskSet` wave the prompt names; `label` is the same wave as a person counts it (its
    /// planned wave, `wave + 1`), which the history and the log show. The facts (`git log` per done
    /// task included) are gathered before the lease is taken, so the lease is held only for the
    /// turns. `onStart` is called once a seat and a lease are in hand, just before the first turn: a
    /// deferred run never started. `isOpen` reads the coordinator's latest live status when the
    /// answer arrives.
    func reestimate(_ id: UUID, wave: Int, label: Int, set: TaskSet, actuals: TaskActuals, now: Date,
                    backend: SwarmBackend, onStart: @MainActor () -> Void, isOpen: @MainActor (String) -> Bool,
                    log: @MainActor (SwarmLogEntry) -> Void) async -> ReestimateOutcome {
        guard let intake = intake(id), let seat = intake.roundConfig?.encoder else { return .deferred("no estimator agent") }
        let project = URL(fileURLWithPath: intake.projectPath, isDirectory: true)

        let history = EstimateHistory(intakeDirectory: directory(id))
        let changes = history.read()
        let swarm = set.swarmNodes(released: true)
        var facts: [Reestimate.TaskFacts] = []
        for node in swarm {
            facts.append(await reestimateFacts(node, changes: changes, actuals: actuals, now: now, project: project))
        }
        let open = Set(facts.filter { !$0.isClosed }.map(\.id))
        let prompt = Reestimate.prompt(plan: finalPlanText(id), wave: wave, tasks: facts,
                                       calibration: cachedCalibration(project: intake.projectPath),
                                       swarmRatio: Reestimate.swarmRatio(facts))

        // A lease like any planning seat's (§8.2), held only while the run lasts. With none to
        // be had the coordinator asks again on its next event.
        var lease: AccountLease?
        defer { if let lease { accountResolver?.release(lease) } }
        var billing: RunnerAccounts.Entry?
        if let accountResolver {
            let acquired = seat.account.map { accountResolver.acquire($0, agent: seat.agent) }
                ?? accountResolver.acquire(seat.agent, project: project.path)
            guard case .success(let resolved) = acquired else { return .deferred("no capacity") }
            lease = resolved.lease
            // Every member over its hard limit and nothing leased: an estimate can wait.
            guard resolved.notice == nil || resolved.lease != nil else { return .deferred("no capacity") }
            billing = resolved.entry
        }
        onStart()

        func fail(_ message: String) -> ReestimateOutcome {
            log(SwarmLogEntry(at: self.now(), kind: .error, detail: "re-estimate: " + message))
            return .failed(message)
        }
        let schema = directory(id).appendingPathComponent("reestimate-schema.json")
        // The prompt (the whole plan in it) goes in a file the seat reads, as the encode round's
        // plan does; as an argument it was past Linux's 128 KiB limit for one.
        let promptFile = directory(id).appendingPathComponent("reestimate-prompt.md")
        do {
            try FileManager.default.createDirectory(at: directory(id), withIntermediateDirectories: true)
            try Data(Reestimate.schemaJSON.utf8).write(to: schema, options: .atomic)
            try Data(prompt.utf8).write(to: promptFile, options: .atomic)
        } catch {
            Self.logger.error("check=reestimate_schema_write_failed intake=\(id, privacy: .public) error=\(String(describing: error), privacy: .public)")
            return fail("the estimator's prompt or answer schema could not be written")
        }
        let turn = EstimatorTurn(seat: seat, project: project, schema: schema, promptFile: promptFile,
                                 account: billing?.ref, open: open, namedPaths: intake.namedPaths)
        let pointer = Reestimate.pointerPrompt(file: promptFile.path)

        var reply: EstimatorReply
        switch await estimatorTurn(turn, prompt: pointer, resume: nil) {
        case .failure(let failure): return fail(failure.message)
        case .success(let first): reply = first
        }
        if case .failure(let problem) = reply.verdict {
            // One repair turn on the same session, as polish gets (§8.4). A reply too broken to
            // name its session is asked afresh, with the correction after the prompt.
            let correction = Reestimate.correction(problem)
            let repair = await estimatorTurn(turn, prompt: reply.session == nil ? pointer + "\n\n" + correction : correction,
                                             resume: reply.session)
            switch repair {
            case .failure(let failure): return fail(failure.message)
            case .success(let second): reply = second
            }
        }
        let estimates: [Reestimate.Estimate]
        switch reply.verdict {
        case .failure(let problem): return fail(problem.message)
        case .success(let valid): estimates = valid
        }

        let nodes = Dictionary(swarm.map { ($0.taskID, $0) }, uniquingKeysWith: { first, _ in first })
        var written: [EstimateChange] = []
        for estimate in estimates {
            let before = nodes[estimate.id]?.estimateMinutes
            // A task that closed while the estimator ran is ignored (§8.4).
            guard estimate.minutes != before, isOpen(estimate.id) else { continue }
            guard await backend.setEstimate(estimate.id, minutes: estimate.minutes, project: project) else {
                log(SwarmLogEntry(at: self.now(), kind: .error, task: estimate.id,
                                  detail: "re-estimate: the new estimate could not be saved"))
                continue
            }
            written.append(EstimateChange(task: estimate.id, from: before, to: estimate.minutes,
                                          source: "reestimate:\(label)", reason: estimate.reason, at: self.now(),
                                          basis: .agentWallTime))
        }
        do {
            try history.append(written)
        } catch {
            Self.logger.error("check=estimate_history_write_failed intake=\(id, privacy: .public) error=\(String(describing: error), privacy: .public)")
        }
        log(SwarmLogEntry(at: self.now(), kind: .reestimate, detail: "wave \(label): \(written.count) changed"))
        return .applied(changed: written.count)
    }

    private func reestimateFacts(_ node: TaskSet.Node, changes: [EstimateChange], actuals: TaskActuals,
                                 now: Date, project: URL) async -> Reestimate.TaskFacts {
        let task = node.taskID
        let own = changes.filter { $0.task == task }
        let files = node.status == .done ? await changedFiles(task, project: project) : []
        return Reestimate.TaskFacts(
            id: task, title: node.title, description: node.description, acceptance: node.acceptance,
            kind: node.taskKind, wave: node.wave, status: node.status.rawValue,
            original: own.first { $0.source == "plan" || $0.source == "review" }?.to,
            current: node.estimateMinutes, history: own, actual: actuals.actual(task),
            estimateAtClaim: actuals.byTask[task]?.firstClaim.flatMap { EstimateHistory.estimate(of: task, at: $0, in: changes) },
            closeReason: node.closeReason, files: files,
            elapsed: node.status == .inProgress ? actuals.elapsed(task, now: now) : nil,
            holder: node.holder)
    }

    /// The files the commits citing `task` (the whole id) changed, unique, at most 30. Flight Deck
    /// runs `git`: the estimator cannot. None when git fails, and then asked again next run; an
    /// answer is kept (`changedFilesCache`), since a done task's commits are made.
    private func changedFiles(_ task: String, project: URL) async -> [String] {
        let key = "\(project.path)|\(task)"
        if let known = changedFilesCache[key] { return known }
        let args = ["log", "--all", "--name-only", "--format=", "-E", "--grep=" + Reestimate.commitGrepPattern(task)]
        guard let out = try? await processRunner.run("git", args, cwd: project.path),
              out.exitCode == 0 else { return [] }
        var seen = Set<String>()
        let files = Array(out.stdout.split(separator: "\n").map(String.init).filter { seen.insert($0).inserted }.prefix(30))
        changedFilesCache[key] = files
        return files
    }

    /// The intake's final plan, as the Tasks | Plan toggle shows it; "" when there is none.
    private func finalPlanText(_ id: UUID) -> String {
        let load: (Int, String) -> Data? = { self.checkpointFile(id, checkpoint: $0, $1) }
        let tape = storedTape(id)
        return PlanSection.planHead(tape: tape, loadFile: load)
            .flatMap { PlanSection.effectivePlan(checkpoint: $0, tape: tape, loadFile: load) } ?? ""
    }

    /// One harness invocation, parsed and checked. A reply that does not decode is a rejection,
    /// as a validator's is; a harness that did not run or exited non-zero is a failure.
    private func estimatorTurn(_ turn: EstimatorTurn, prompt: String,
                               resume: String?) async -> Result<EstimatorReply, EstimatorFailure> {
        let seat = turn.seat
        let named = NamedPaths.split(turn.namedPaths)
        let request = HeadlessRequest(agent: seat.agent, model: seat.model, effort: seat.effort, cwd: turn.project,
                                      readableDirs: named.folders, prompt: prompt + NamedPaths.promptSection(turn.namedPaths),
                                      schemaFile: turn.schema, schemaJSON: Reestimate.schemaJSON, resumeSessionID: resume,
                                      access: .readOnly, account: turn.account, readableFiles: named.files + [turn.promptFile],
                                      namedFolders: named.folders)
        let out: (stdout: Data, stderr: String, exitCode: Int32)
        do {
            out = try await headless.run(HeadlessCommand.build(request), cwd: turn.project, account: request.account,
                                         confinement: AgentSandboxPolicy(request), onStdout: nil)
        } catch {
            Self.logger.error("check=reestimate_run_failed agent=\(seat.agent.displayName, privacy: .public) error=\(String(describing: error), privacy: .public)")
            return .failure(EstimatorFailure(message: "could not run \(seat.agent.displayName)"))
        }
        guard out.exitCode == 0 else {
            let stdout = String(decoding: out.stdout, as: UTF8.self)
            let why = out.stderr.firstLine.isEmpty ? stdout.firstLine : out.stderr.firstLine
            return .failure(EstimatorFailure(message: "\(seat.agent.displayName) exited \(out.exitCode): \(why)"))
        }
        let parsed: (sessionID: String, structured: Data)
        do {
            parsed = try HeadlessOutput.parse(seat.agent, stdout: out.stdout)
        } catch {
            return .success(EstimatorReply(session: nil, verdict: .failure(.unreadable(String(describing: error)))))
        }
        do {
            let output = try JSONDecoder().decode(Reestimate.Output.self, from: parsed.structured)
            return .success(EstimatorReply(session: parsed.sessionID, verdict: Reestimate.validate(output, open: turn.open)))
        } catch {
            return .success(EstimatorReply(session: parsed.sessionID, verdict: .failure(.unreadable(String(describing: error)))))
        }
    }
}

/// What every turn of one run shares.
private struct EstimatorTurn {
    var seat: ModelChoice
    var project: URL
    var schema: URL
    /// The whole prompt, which the seat reads (`Reestimate.pointerPrompt`).
    var promptFile: URL
    var account: AgentAccountRef?
    var open: Set<String>
    /// What the intake's request named outside the project (`Intake.namedPaths`), readable.
    var namedPaths: [String]
}

private struct EstimatorReply {
    /// nil when the reply was too broken to name it.
    var session: String?
    var verdict: Result<[Reestimate.Estimate], Reestimate.Problem>
}

private struct EstimatorFailure: Error {
    var message: String
}
