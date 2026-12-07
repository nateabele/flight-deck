import Foundation

/// Everything one round needs from outside: the intake (intent, Q&A), its round config, the
/// tape as it stands (to find the current plan / change set and number the checkpoint), where
/// the intake's files live, and the COMPLETE child environment (PATH already resolved — see
/// `CommandRunner.run`). `now` is injected so a test can pin `graphObservedAt`.
public struct RoundInputs: Sendable {
    public var intake: Intake
    public var config: RoundConfig
    public var tape: Tape
    public var store: TapeStore
    public var project: URL
    public var environment: [String: String]
    public var now: @Sendable () -> Date
    /// The accounts the app resolved for this runner (`<intake>/accounts.json`). nil — no file,
    /// from a runner a build before R9 spawned — runs every seat on its built-in home, as such
    /// a runner always did.
    public var accounts: RunnerAccounts?
    public init(intake: Intake, config: RoundConfig, tape: Tape, store: TapeStore, project: URL,
                environment: [String: String], accounts: RunnerAccounts? = nil,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.intake = intake; self.config = config; self.tape = tape; self.store = store
        self.project = project; self.environment = environment; self.accounts = accounts; self.now = now
    }
}

public enum RoundResult: Sendable {
    /// `files` are keyed by relative path inside `checkpoints/<id>/` (e.g. `drafts/0.md`); the
    /// runner writes them and appends the checkpoint — `RoundExecutor` never touches the tape.
    case checkpoint(Checkpoint, files: [String: Data])
    case paused(Diagnosis, partialRecord: RoundRecord)
}

/// `runs/<name>/run.json`: written before the child spawns (pid nil), rewritten with the pid
/// the moment it exists, and again on exit — so a runner that crashed mid-round leaves behind
/// a pid a restart can check for (and reap) instead of an orphan nobody knows about. Its
/// siblings (`stdout`, `stderr`, `activity.json`) are described on `TapeStore`.
public struct RunRecord: Codable, Equatable, Sendable {
    public var pid: Int32?
    public var sessionID: String?
    public var started: Date
    public var finished: Date?
    public var exitCode: Int32?
    /// Where the seat ran (stream F); nil on records written before containers.
    public var confinement: AgentConfinement?
    /// Why it ran sandboxed when a container was wanted.
    public var confinementNote: String?
    public init(pid: Int32? = nil, sessionID: String? = nil, started: Date, finished: Date? = nil, exitCode: Int32? = nil,
                confinement: AgentConfinement? = nil, confinementNote: String? = nil) {
        self.pid = pid; self.sessionID = sessionID; self.started = started
        self.finished = finished; self.exitCode = exitCode
        self.confinement = confinement; self.confinementNote = confinementNote
    }

    enum CodingKeys: String, CodingKey { case pid, sessionID, started, finished, exitCode, confinement, confinementNote }

    /// A confinement this build doesn't know (a later one's) reads as nil, never a failed record.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pid = try c.decodeIfPresent(Int32.self, forKey: .pid)
        sessionID = try c.decodeIfPresent(String.self, forKey: .sessionID)
        started = try c.decode(Date.self, forKey: .started)
        finished = try c.decodeIfPresent(Date.self, forKey: .finished)
        exitCode = try c.decodeIfPresent(Int32.self, forKey: .exitCode)
        confinement = try? c.decodeIfPresent(AgentConfinement.self, forKey: .confinement)
        confinementNote = try c.decodeIfPresent(String.self, forKey: .confinementNote)
    }

    /// This record with where `launch` runs.
    func confined(_ launch: AgentLaunch) -> RunRecord {
        var record = self
        record.confinement = launch.confinement
        record.confinementNote = launch.confinementNote
        return record
    }
}

/// Runs one planned round end to end — harness children, integrator edits, validation and its
/// single correction turn — and hands back either a checkpoint to append or a diagnosis to
/// pause on. Deliberately free of tape writes: the runner (Task 8) owns `tape.json` and
/// `checkpoints/`, this only writes scratch under `runs/` and `work/`, so a round that pauses
/// or is cancelled halfway leaves the tape exactly as it was.
public struct RoundExecutor: Sendable {
    private let runner: CommandRunner
    private let graphReader: GraphReader
    private let userHome: URL
    private let bvPath: String
    private let sandbox: AgentSandbox
    /// The visual kinds the providers offer for a project (spec §11, wave 2): `ProviderHost.kinds`
    /// in the `flightdeck` process, which links ProviderKit; none by default.
    private let visualKinds: @Sendable (URL) -> [VisualKindOffer]
    /// Each agent's model list for an account (an Accounts-list UUID, nil: the default list), which
    /// a seat on Auto picks its model from and a retired model is caught by (`AutoModel.resolve`).
    /// The app's stored lists by default; a test passes its own.
    private let modelLists: @Sendable (AgentID, String?) -> [ModelOption]

    /// `userHome` is where `ClaudeUserEnv` looks for `.claude/settings.json` and
    /// `CodexUserConfig` for `.codex/config.toml` — injectable so a test never depends on (or
    /// leaks) the operator's own settings. `bvPath` mirrors `GraphReader`/`ShadowGraph`'s
    /// `brPath`: FD runs `bv` itself against a polish round's shadow (never the agent — see
    /// `ShadowAnalytics`'s doc comment), so the same injectability that already covers `br` and
    /// the harnesses covers it too.
    /// `sandbox` confines every seat's CLI to the repo, the intake files it reads and (for the
    /// integrator) its work dir (stream C); only a test with a scripted runner passes `.disabled`.
    public init(runner: CommandRunner, graphReader: GraphReader,
                userHome: URL = FileManager.default.homeDirectoryForCurrentUser, bvPath: String = "bv",
                sandbox: AgentSandbox = .system,
                visualKinds: @escaping @Sendable (URL) -> [VisualKindOffer] = { _ in [] },
                modelLists: @escaping @Sendable (AgentID, String?) -> [ModelOption] = AutoModel.options) {
        self.modelLists = modelLists
        self.runner = runner
        self.graphReader = graphReader
        self.userHome = userHome
        self.bvPath = bvPath
        self.sandbox = sandbox
        self.visualKinds = visualKinds
    }

    /// Throws only `CancellationError` (⏹); every other failure — a harness that died, prose
    /// where JSON belonged, a disk error — comes back as `.paused` so the human sees why.
    public func run(_ planned: PlannedRound, _ given: RoundInputs) async throws -> RoundResult {
        // Every stage's prompt carries the pending notes (see `context`), so every stage
        // consumes them, and the runner can clear exactly what the checkpoint records.
        var record = RoundRecord(annotations: given.tape.pendingNotes)
        // Each seat's real model, picked as the round starts: Auto becomes its agent's top model
        // and a retired model becomes Auto's pick, so every seat below (and its `SlotOutcome`)
        // names the model that actually ran. Why a seat changed goes on the round's note.
        let (inputs, modelNotes) = resolvingModels(given)
        let files: [String: Data]
        do {
            try FileManager.default.createDirectory(at: inputs.store.workDirectory(), withIntermediateDirectories: true)
            switch planned.stage {
            case .draft: files = try await draft(planned, inputs, &record)
            case .synthesis: files = try await synthesis(planned, inputs, &record)
            case .refine: files = try await refine(planned, inputs, &record)
            case .encode: files = try await encode(planned, inputs, &record)
            case .polish, .freshEyes, .dedup: files = try await polish(planned, inputs, &record)
            case .yourReview: files = try yourReview(planned, inputs, &record)
            case .revise: files = try await revise(planned, inputs, &record)
            }
        } catch let pause as Pause {
            note(modelNotes, &record)
            return .paused(pause.diagnosis, partialRecord: record)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            note(modelNotes, &record)
            return .paused(Diagnosis(category: .harnessError, detail: "\(error)", action: "Retry the round."),
                           partialRecord: record)
        }
        note(modelNotes, &record)
        let head = inputs.tape.head
        let cp = Checkpoint(id: (head?.id ?? 0) + 1, parent: head?.id, stage: planned.stage, round: planned.round,
                            major: planned.major, createdAt: inputs.now(), record: record)
        return .checkpoint(cp, files: files)
    }

    /// `inputs` with every seat of its config on the model it will really run
    /// (`AutoModel.resolve`, against the list for the account that seat bills), and the notes for
    /// the seats that changed, each once.
    private func resolvingModels(_ inputs: RoundInputs) -> (RoundInputs, [String]) {
        var notes: [String] = []
        var resolved = inputs
        resolved.config = inputs.config.mappingChoices { choice in
            let account = inputs.accounts?.entry(for: choice)?.accountID?.uuidString
            let (real, note) = AutoModel.resolve(choice, options: modelLists(choice.agent, account))
            if let note, !notes.contains(note) { notes.append(note) }
            return real
        }
        return (resolved, notes)
    }

    // MARK: - Stages

    /// Every drafter at once; a drafter that fails gets its slot's fallback exactly once, and
    /// one that still fails is recorded and skipped — a draft round only pauses when there is
    /// no draft at all to carry forward.
    private func draft(_ planned: PlannedRound, _ inputs: RoundInputs, _ record: inout RoundRecord) async throws -> [String: Data] {
        guard !inputs.config.drafters.isEmpty else { throw Pause.config("no drafters") }
        let (_, graphFile, observedAt) = try await readGraph(inputs)
        let ctx = context(inputs, graphFile: graphFile, observedAt: observedAt)
        let work = inputs.store.workDirectory()

        let results = try await withThrowingTaskGroup(of: (Int, SlotOutcome, String?).self) { group in
            for (i, slot) in inputs.config.drafters.enumerated() {
                group.addTask {
                    let prompt = RoundPrompts.draft(ctx, persona: slot.persona)
                    let name = runName(planned, "drafter", i)
                    func attemptDraft(_ choice: ModelChoice, _ name: String) async throws -> Attempt<DraftOutput> {
                        try await attempt(DraftOutput.self, name, choice, prompt: prompt, schema: RoundSchemas.draft,
                                          cwd: inputs.project, readable: [work], inputs: inputs)
                    }
                    switch try await attemptDraft(slot.choice, name) {
                    case .ok(let out, let session):
                        let plan = MarkdownUnwrap.unwrap(out.plan)
                        publish(SeatResult(kind: .draft, linesAdded: lineCount(plan)), run: name, inputs)
                        return (i, SlotOutcome(role: "drafter", persona: slot.persona, used: slot.choice, requested: slot.choice,
                                               status: .ok, sessionID: session), plan)
                    case .failed(let firstDiagnosis, _):
                        guard let fallback = slot.fallback else {
                            return (i, SlotOutcome(role: "drafter", persona: slot.persona, used: slot.choice,
                                                   requested: slot.choice, status: .failed, diagnosis: firstDiagnosis), nil)
                        }
                        switch try await attemptDraft(fallback, name + "-fallback") {
                        case .ok(let out, let session):
                            let plan = MarkdownUnwrap.unwrap(out.plan)
                            publish(SeatResult(kind: .draft, linesAdded: lineCount(plan)), run: name + "-fallback", inputs)
                            // The primary's diagnosis rides along: why the slot was substituted is
                            // what the round's record says about it ("fell back to Claude · …").
                            return (i, SlotOutcome(role: "drafter", persona: slot.persona, used: fallback, requested: slot.choice,
                                                   status: .substituted, diagnosis: firstDiagnosis, sessionID: session), plan)
                        case .failed(let diagnosis, _):
                            return (i, SlotOutcome(role: "drafter", persona: slot.persona, used: fallback,
                                                   requested: slot.choice, status: .failed, diagnosis: diagnosis), nil)
                        }
                    }
                }
            }
            var all: [(Int, SlotOutcome, String?)] = []
            for try await r in group { all.append(r) }
            return all.sorted { $0.0 < $1.0 }
        }

        record.slots = results.map(\.1)
        let drafts = results.compactMap { i, _, plan in plan.map { (i, $0) } }
        guard !drafts.isEmpty else {
            throw Pause(diagnosis: results[0].1.diagnosis
                        ?? Diagnosis(category: .harnessError, detail: "every drafter failed", action: "Retry, or change the drafters."))
        }
        return Dictionary(uniqueKeysWithValues: drafts.map { ("drafts/\($0.0).md", Data($0.1.utf8)) })
    }

    /// The synthesizer proposes edits to the first surviving draft in light of the others; the
    /// integrator applies them. Its base is drafter 0's draft whenever drafter 0 succeeded.
    private func synthesis(_ planned: PlannedRound, _ inputs: RoundInputs, _ record: inout RoundRecord) async throws -> [String: Data] {
        guard let synthesizer = inputs.config.synthesizer else { throw Pause.config("no synthesizer") }
        let drafts = try draftFiles(inputs)
        // The draft checkpoint's effective plan: drafter 0's draft, or the human's edit of it.
        let base = try currentPlan(inputs)
        let work = inputs.store.workDirectory()
        let ctx = context(inputs, graphFile: work.appendingPathComponent("graph.json"), observedAt: inputs.now())
        let visuals = roundVisuals(inputs, plan: base, planned: planned)
        let prompt = RoundPrompts.synthesis(ctx, ownDraft: base.path, otherDrafts: drafts.dropFirst().map(\.path))
            + (visuals?.review(synthesizer.choice.agent) ?? "")
        let review = try await seat(ReviewOutput.self, planned, "synthesizer", persona: synthesizer.persona,
                                    synthesizer.choice, prompt: prompt, schema: visuals?.reviewSchema ?? RoundSchemas.review,
                                    cwd: inputs.project,
                                    readable: [base.deletingLastPathComponent(), work] + (visuals?.readable(inputs) ?? []),
                                    inputs: inputs, &record)
        publishReview(review, run: runName(planned, "synthesizer"), inputs)
        return try await integrate(review, base: base, ctx: ctx, planned, inputs, &record, visuals: visuals).files
    }

    /// A fresh reviewer every round — never a resume — so round N isn't anchored on what the
    /// same session already said in round N-1; that independence is the point of refining.
    private func refine(_ planned: PlannedRound, _ inputs: RoundInputs, _ record: inout RoundRecord) async throws -> [String: Data] {
        guard let reviewer = inputs.config.reviewer(rotation: planned.rotation) else { throw Pause.config("no reviewer") }
        if planned.crossCheck, let cross = inputs.config.crossReviewer(rotation: planned.rotation) {
            return try await crossCheckRefine(planned, reviewer, cross, inputs, &record)
        }
        let plan = try currentPlan(inputs)
        let work = inputs.store.workDirectory()
        let ctx = context(inputs, graphFile: work.appendingPathComponent("graph.json"), observedAt: inputs.now())
        let visuals = roundVisuals(inputs, plan: plan, planned: planned)
        let review = try await seat(ReviewOutput.self, planned, "reviewer", reviewer.choice,
                                    prompt: RoundPrompts.review(ctx, planFile: plan.path, round: planned.round)
                                        + (visuals?.review(reviewer.choice.agent) ?? ""),
                                    schema: visuals?.reviewSchema ?? RoundSchemas.review, cwd: inputs.project,
                                    readable: [plan.deletingLastPathComponent(), work] + (visuals?.readable(inputs) ?? []),
                                    inputs: inputs, &record)
        publishReview(review, run: runName(planned, "reviewer"), inputs)
        return try await integrate(review, base: plan, ctx: ctx, planned, inputs, &record, visuals: visuals).files
    }

    /// Coverage spec §4: two families review the same plan at once, each in its own fresh
    /// session, and the integrator sees their proposals blind and says which are one issue. The
    /// cross-reviewer never has a fallback and never pauses the round: its fallback would be the
    /// primary's family, and a lost cross-check only costs this round's coverage reading — the
    /// round still refines the plan with the primary's review alone.
    private func crossCheckRefine(_ planned: PlannedRound, _ reviewer: Slot, _ cross: Slot, _ inputs: RoundInputs,
                                  _ record: inout RoundRecord) async throws -> [String: Data] {
        let plan = try currentPlan(inputs)
        let work = inputs.store.workDirectory()
        let ctx = context(inputs, graphFile: work.appendingPathComponent("graph.json"), observedAt: inputs.now())
        let visuals = roundVisuals(inputs, plan: plan, planned: planned)
        let prompt = RoundPrompts.review(ctx, planFile: plan.path, round: planned.round)
        let readable = [plan.deletingLastPathComponent(), work] + (visuals?.readable(inputs) ?? [])
        @Sendable func review(_ choice: ModelChoice, _ name: String) async throws -> Attempt<ReviewOutput> {
            try await attempt(ReviewOutput.self, name, choice, prompt: prompt + (visuals?.review(choice.agent) ?? ""),
                              schema: visuals?.reviewSchema ?? RoundSchemas.review,
                              cwd: inputs.project, readable: readable, inputs: inputs)
        }
        let crossName = runName(planned, "crossReviewer")
        // Started before the primary so the two turns overlap. Every `throw` below leaves this
        // scope with it un-awaited, and an un-awaited `async let` is cancelled and then awaited
        // on the way out — so a paused round kills the cross-reviewer's child rather than
        // leaving it running (and billing) behind a round that has already stopped.
        async let crossAttempt = review(cross.choice, crossName)
        // The primary, exactly as a drafter: its slot's fallback once, then a pause.
        let primaryName = runName(planned, "reviewer")
        let primary: (review: ReviewOutput, outcome: SlotOutcome)
        switch try await review(reviewer.choice, primaryName) {
        case .ok(let out, let session):
            primary = (out, SlotOutcome(role: "reviewer", used: reviewer.choice, requested: reviewer.choice,
                                        status: .ok, sessionID: session))
            publishReview(out, run: primaryName, inputs)
        case .failed(let first, let firstSession):
            guard let fallback = reviewer.fallback else {
                record.slots.append(SlotOutcome(role: "reviewer", used: reviewer.choice, requested: reviewer.choice,
                                                status: .failed, diagnosis: first, sessionID: firstSession))
                throw Pause(diagnosis: first)
            }
            switch try await review(fallback, primaryName + "-fallback") {
            case .ok(let out, let session):
                primary = (out, SlotOutcome(role: "reviewer", used: fallback, requested: reviewer.choice,
                                            status: .substituted, sessionID: session))
                publishReview(out, run: primaryName + "-fallback", inputs)
            case .failed(let diagnosis, let session):
                record.slots.append(SlotOutcome(role: "reviewer", used: fallback, requested: reviewer.choice,
                                                status: .failed, diagnosis: diagnosis, sessionID: session))
                throw Pause(diagnosis: diagnosis)
            }
        }
        record.slots.append(primary.outcome)
        switch try await crossAttempt {
        case .failed(let diagnosis, let session):
            record.slots.append(SlotOutcome(role: "crossReviewer", used: cross.choice, requested: cross.choice,
                                            status: .failed, diagnosis: diagnosis, sessionID: session))
            return try await integrate(primary.review, base: plan, ctx: ctx, planned, inputs, &record, visuals: visuals).files
        case .ok(let out, let session):
            record.slots.append(SlotOutcome(role: "crossReviewer", used: cross.choice, requested: cross.choice,
                                            status: .ok, sessionID: session))
            publishReview(out, run: crossName, inputs)
            // The id `run` gives this round's checkpoint: the order is reproducible from the
            // tape alone, without storing the shuffle's state anywhere else.
            let seed = (inputs.tape.head?.id ?? 0) + 1
            let (merged, proposers) = BlindOrder.interleave(primary.review.changes, out.changes, seed: seed)
            let summary = [primary.review.summary, out.summary].filter { !$0.isEmpty }.joined(separator: "\n\n")
            let result = try await integrate(ReviewOutput(changes: merged, summary: summary), base: plan, ctx: ctx,
                                             planned, inputs, &record, clustered: true, visuals: visuals)
            // Families from what actually ran: a primary that fell back to the cross-reviewer's
            // family makes this a same-family round, and coverage must not count it as two.
            let crossRecord = CrossCheckRecord(
                proposers: proposers,
                families: [primary.outcome.used.agent, cross.choice.agent],
                clusters: result.integrated?.clusters(forChanges: merged.count), blindOrderSeed: seed)
            var files = result.files
            files[CrossCheckRecord.fileName] = try IntakeJSON.encoder.encode(crossRecord)
            return files
        }
    }

    /// Shared tail of synthesis and refine: stage `base` and the proposed changes in `work/`,
    /// let the integrator edit `work/plan.md` in place, and measure what it actually did.
    ///
    /// Both ends are unwrapped (`MarkdownUnwrap`): the integrator is handed the unwrapped plan
    /// even when the checkpoint it came from was recorded wrapped, and whatever it writes back
    /// is joined again before it is measured or kept. Measured raw, the first round over a
    /// wrapped checkpoint would count every reflowed paragraph as its own churn — and an
    /// integrator that only reflowed would pass the did-it-edit check below.
    ///
    /// `clustered` swaps in the cross-check schema and prompt. The integrator's answer is
    /// returned alongside the files because a cross-check caller needs the clusters it named,
    /// which no checkpoint file carries; it is nil when nothing was proposed and no integrator ran.
    private func integrate(_ review: ReviewOutput, base: URL, ctx: RoundContext, _ planned: PlannedRound,
                           _ inputs: RoundInputs, _ record: inout RoundRecord,
                           clustered: Bool = false, visuals: RoundVisuals? = nil) async throws -> (files: [String: Data], integrated: IntegrateOutput?) {
        let work = inputs.store.workDirectory()
        let planFile = work.appendingPathComponent("plan.md"), changesFile = work.appendingPathComponent("changes.json")
        let before = try unwrappedPlan(base)
        // Nothing proposed means nothing to apply: running an integrator anyway costs a model
        // turn and can only drift the plan. The round still lands, so the tape shows a
        // reviewer that found nothing — the signal refinement has converged.
        // The proposals go into the checkpoint as well as `work/`: the next round overwrites
        // `work/changes.json`, and "is this round repeating the last one" (`ConvergenceSeries`)
        // can only be answered from the text of both rounds' proposals.
        let changes = try IntakeJSON.encoder.encode(review.changes)
        guard !review.changes.isEmpty else {
            record.changeCount = 0
            record.note = review.summary.isEmpty ? nil : review.summary
            return (["plan.md": before, "changes.json": changes], nil)
        }
        try changes.write(to: changesFile, options: .atomic)
        try before.write(to: planFile, options: .atomic)

        // cwd IS the work dir — never the project: codex's workspace-write sandbox is rooted at
        // cwd, so a project cwd would let the integrator edit the user's repo.
        let integrated = try await seat(IntegrateOutput.self, planned, "integrator", inputs.config.integrator(rotation: planned.rotation),
                                   prompt: RoundPrompts.integrate(planFile: planFile.path, changesFile: changesFile.path,
                                                                  humanEdits: ctx.humanEdits, clustered: clustered,
                                                                  visuals: visuals?.integrate ?? ""),
                                   schema: RoundSchemas.integrateSchema(clustered: clustered, visuals: visuals != nil), cwd: work,
                                   readable: [], access: .writeInWork(work),
                                   inputs: inputs, &record)
        let after = try unwrappedPlan(planFile)
        record.changeCount = review.changes.count
        let tally = integrated.tally(forChanges: review.changes.count)
        record.tally = tally
        var notes = [review.summary, integrated.notes]
        // A tally that doesn't add up is worth showing, not worth pausing over: the plan edit is
        // what matters, and the integrator's arithmetic is only a summary of it.
        let verdicts = tally.agree + tally.somewhat + tally.disagree
        if verdicts != review.changes.count {
            notes.append("The integrator tallied \(verdicts) verdicts for \(review.changes.count) proposed changes.")
        }
        // The human's edits were declared authoritative; a round that rewrote them anyway is
        // worth a warning on the card, not a pause — the human decides whether to re-apply.
        if let edits = userEdits(inputs) {
            let lost = PlanLayers.lostEditedLines(generated: edits.generated, edited: edits.edited,
                                                  in: String(decoding: after, as: UTF8.self))
            if lost > 0 {
                notes.append("\(lost) of your edited lines \(lost == 1 ? "was" : "were") changed by this round.")
            }
        }
        record.note = notes.filter { !$0.isEmpty }.joined(separator: "\n\n")
        // An integrator that claims it applied changes but left the file untouched has either
        // edited some other path or hallucinated its report — either way the next round would
        // silently build on a plan that never moved.
        if after == before, tally.agree + tally.somewhat > 0 {
            record.slots[record.slots.count - 1].status = .failed
            let diagnosis = Diagnosis(category: .invalidOutput, detail: "integrator reported changes but did not edit the plan",
                                      action: "Retry the round, or switch the integrator's model.")
            record.slots[record.slots.count - 1].diagnosis = diagnosis
            throw Pause(diagnosis: diagnosis)
        }
        let delta = PlanMetrics.delta(from: String(decoding: before, as: UTF8.self), to: String(decoding: after, as: UTF8.self))
        record.linesAdded = delta.added
        record.linesRemoved = delta.removed
        record.sectionsChanged = delta.sectionsChanged
        // Written after the did-it-edit check above: an integrator that claimed changes it never
        // made has paused the round, and its row must not report a tally it didn't apply.
        publish(SeatResult(kind: .integrator, sections: delta.sectionsChanged, agree: tally.agree, somewhat: tally.somewhat,
                           disagree: tally.disagree, linesAdded: delta.added, linesRemoved: delta.removed),
                run: runName(planned, "integrator"), inputs)
        var files = ["plan.md": after, "changes.json": changes]
        // D16: a round may ask for visuals and propose alternates, never delete a block, replace
        // a visual or change a primary. A deleted block refuses the plan; a request that breaks
        // the rule is dropped with its reason, on the record and the round's note.
        if let visuals {
            let outcome = RoundVisualRules.check(before: String(decoding: before, as: UTF8.self),
                                                 after: String(decoding: after, as: UTF8.self),
                                                 requests: integrated.visualRequests ?? [], alternates: integrated.alternates ?? [],
                                                 made: visuals.made, requested: visuals.requested)
            if !outcome.deleted.isEmpty {
                record.slots[record.slots.count - 1].status = .failed
                let diagnosis = Diagnosis(category: .invalidOutput,
                                          detail: "the integrator removed the visual block \(outcome.deleted.joined(separator: ", ")); a round may not delete a visual",
                                          action: "Retry the round, or switch the integrator's model.")
                record.slots[record.slots.count - 1].diagnosis = diagnosis
                throw Pause(diagnosis: diagnosis)
            }
            var visualRecord = outcome.record
            visualRecord.maker = visualRecord.requests.isEmpty && visualRecord.alternates.isEmpty ? nil : visuals.maker
            // A placeholder this round added with no request kept would wait forever and block
            // release (A2-4): it comes out of the plan, and the note says so.
            if !outcome.orphans.isEmpty {
                files["plan.md"] = Data(PlanVisualFence.removingBlocks(outcome.orphans, from: String(decoding: after, as: UTF8.self)).utf8)
                record.note = ([record.note].compactMap { $0 }.filter { !$0.isEmpty }
                               + outcome.orphans.map { "Took out the placeholder \($0): nothing was asked for it." })
                    .joined(separator: "\n\n")
            }
            if !visuals.entries.isEmpty {
                let sourceOnly = record.slots.filter { ["reviewer", "crossReviewer", "synthesizer"].contains($0.role) }
                    .filter { !HeadlessCommand.readsImages($0.used.agent) }.map { "\($0.used.agent.displayName) \($0.role)" }
                visualRecord.sourceOnly = sourceOnly.isEmpty ? nil : sourceOnly
            }
            if !visualRecord.isEmpty { files[RoundVisualRecord.fileName] = try IntakeJSON.encoder.encode(visualRecord) }
            let said = visualRecord.refused.map { "Visual refused: \($0)" }
                + (visualRecord.sourceOnly.map { ["Read the visuals as source only (no image reading): \($0.joined(separator: ", "))."] } ?? [])
            if !said.isEmpty { record.note = ([record.note].compactMap { $0 }.filter { !$0.isEmpty } + said).joined(separator: "\n\n") }
        }
        // Only a real list is kept: an integrator that answered in the counts-only shape has no
        // verdict per change, and an empty file would read as "judged nothing".
        if let list = integrated.verdicts(forChanges: review.changes.count) {
            files["verdicts.json"] = try IntakeJSON.encoder.encode(list)
        }
        return (files, integrated)
    }

    private func encode(_ planned: PlannedRound, _ inputs: RoundInputs, _ record: inout RoundRecord) async throws -> [String: Data] {
        let plan = try currentPlan(inputs)
        let (graph, graphFile, observedAt) = try await readGraph(inputs)
        var ctx = context(inputs, graphFile: graphFile, observedAt: observedAt)
        // The visuals catalogue (spec §12): the plan's visuals a task may cite, with their files.
        ctx.visuals = visualCatalogue(inputs, plan: plan)
        ctx.archKeys = archKeys(plan: plan)
        var readable = [plan.deletingLastPathComponent(), inputs.store.workDirectory()]
        if !ctx.visuals.isEmpty { readable.append(inputs.store.visualsRoot) }
        let (cs, run) = try await changeSetSeat(planned, "encoder", inputs.config.encoder,
                                         prompt: RoundPrompts.encode(ctx, planFile: plan.path),
                                         readable: readable,
                                         graph: graph, observedAt: observedAt, inputs: inputs, &record)
        record.changeCount = cs.ops.count
        publish(SeatResult(kind: .changeSet, ops: cs.ops.count), run: run, inputs)
        return ["changeset.json": try cs.encoded(), "plan.md": try unwrappedPlan(plan),
                "graph.json": try IntakeJSON.encoder.encode(graph)]
    }

    /// Polish, fresh-eyes and dedup: each hands back a patch to the change set (`ChangeSetPatch`),
    /// which FD applies and holds to the same validation (and single correction turn) encode
    /// is — but against the graph ENCODE
    /// saw, carried forward in every checkpoint since (read fresh only when no checkpoint has
    /// one). A bead that moves after encode is drift, and drift is release's job (it rechecks every `pre`); validating
    /// against a fresh graph here would instead pause polish on a `pre` the polisher was told
    /// to keep exactly as it was. `graphObservedAt` stays that snapshot's time for the same
    /// reason: release measures drift from when the graph was read, not from the last polish.
    private func polish(_ planned: PlannedRound, _ inputs: RoundInputs, _ record: inout RoundRecord) async throws -> [String: Data] {
        guard let polisher = inputs.config.polisher(rotation: planned.rotation) else { throw Pause.config("no polisher") }
        let plan = try currentPlan(inputs)
        guard let current = latestFile("changeset.json", inputs) else {
            throw Pause(diagnosis: Diagnosis(category: .harnessError, detail: "no change set to \(planned.stage.rawValue)",
                                             action: "Run the encode round first."))
        }
        let old = try ChangeSet.decode(Data(contentsOf: current))
        let graph: GraphSnapshot, graphData: Data, observedAt: Date
        var fallbackNote: String?
        if let snapshot = latestFile("graph.json", inputs) {
            graphData = try Data(contentsOf: snapshot)
            graph = try IntakeJSON.decoder.decode(GraphSnapshot.self, from: graphData)
            observedAt = old.graphObservedAt
        } else {
            // No snapshot to carry (an encode from before snapshots were saved). Never pause
            // here: a pause writes no checkpoint, so the planner would hand back this same
            // round and ⏯ would loop on it forever. Read once, and this round's graph.json
            // becomes the snapshot every later round carries.
            (graph, _, observedAt) = try await readGraph(inputs)
            graphData = try IntakeJSON.encoder.encode(graph)
            fallbackNote = "no encode graph snapshot; read the graph fresh"
        }
        let work = inputs.store.workDirectory()
        let changeSetFile = work.appendingPathComponent("changeset.json"), graphFile = work.appendingPathComponent("graph.json")
        // Numbered: the patch names ops by the `index` this file shows on each one.
        try ChangeSetPatch.numbered(old).write(to: changeSetFile, options: .atomic)
        try graphData.write(to: graphFile, options: .atomic)
        var ctx = context(inputs, graphFile: graphFile, observedAt: observedAt)
        // The same catalogue encode reads, so a polisher keeps (or adds) fidelity references.
        ctx.visuals = visualCatalogue(inputs, plan: plan)
        ctx.archKeys = archKeys(plan: plan)

        // A shadow copy of `old` — the change set THIS round starts from, never whatever the
        // polisher goes on to propose — so FD can run `bv`'s robot reports against the graph as
        // if it had already landed and hand the agent the resulting files. Both the shadow and
        // the `bv` runs are aids, not gates: either one failing only drops the analytics
        // guidance from the prompt and folds a note into `record.note` below, never a `Pause`.
        let (analytics, shadowNote) = await buildShadowAnalytics(project: inputs.project, changeSet: old, in: work, inputs: inputs)
        let prompt: String
        switch planned.stage {
        case .freshEyes:
            prompt = RoundPrompts.freshEyes(ctx, planFile: plan.path, changeSetFile: changeSetFile.path, analytics: analytics)
        case .dedup:
            prompt = RoundPrompts.dedup(ctx, changeSetFile: changeSetFile.path, analytics: analytics)
        default:
            prompt = RoundPrompts.polish(ctx, planFile: plan.path, changeSetFile: changeSetFile.path, round: planned.round,
                                         analytics: analytics)
        }
        let (cs, run) = try await patchSeat(planned, "polisher", polisher, prompt: prompt,
                                            readable: [plan.deletingLastPathComponent(), work]
                                                + (ctx.visuals.isEmpty ? [] : [inputs.store.visualsRoot]), base: old,
                                            changeSetFile: changeSetFile, graph: graph, observedAt: observedAt,
                                            inputs: inputs, &record)
        record.changeCount = PlanMetrics.opsChanged(from: old, to: cs)
        publish(SeatResult(kind: .changeSet, ops: record.changeCount), run: run, inputs)
        record.edgesChanged = PlanMetrics.edgesChanged(from: old, to: cs)
        // Both notes are independent aids, not gates, and either or both can be nil: the graph
        // snapshot fallback (no encode checkpoint to carry one) and the shadow/bv analytics
        // failure note (Task 7b) can each fire on their own round.
        record.note = [fallbackNote, record.note, shadowNote].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        return ["changeset.json": try cs.encoded(), "plan.md": try unwrappedPlan(plan), "graph.json": graphData]
    }

    /// The review checkpoint (spec §7.5): no agent, only the reviewer's amended change set and
    /// its graph, copied from where the app left them (`TapeStore.revisionDirectory`), with the
    /// head plan carried as every later checkpoint carries it. The note is the record's note. It
    /// consumes no pending notes: those are for the Revise round's agent, which runs next.
    private func yourReview(_ planned: PlannedRound, _ inputs: RoundInputs, _ record: inout RoundRecord) throws -> [String: Data] {
        guard let revision = inputs.tape.revisions.first(where: { $0.number == planned.round }) else {
            throw Pause(diagnosis: Diagnosis(category: .harnessError, detail: "no revision \(planned.round) on the tape",
                                             action: "Send the tasks back from review again."))
        }
        let dir = inputs.store.revisionDirectory(revision.number)
        let changeSetURL = dir.appendingPathComponent("changeset.json"), graphURL = dir.appendingPathComponent("graph.json")
        guard FileManager.default.fileExists(atPath: changeSetURL.path), FileManager.default.fileExists(atPath: graphURL.path) else {
            throw Pause(diagnosis: Diagnosis(category: .harnessError, detail: "the reviewed tasks for revision \(revision.number) are missing",
                                             action: "Send the tasks back from review again."))
        }
        let amended = try ChangeSet.decode(Data(contentsOf: changeSetURL))
        let graphData = try Data(contentsOf: graphURL)
        _ = try IntakeJSON.decoder.decode(GraphSnapshot.self, from: graphData)
        record.annotations = []
        record.note = revision.note
        if let previous = latestFile("changeset.json", inputs).flatMap({ try? ChangeSet.decode(Data(contentsOf: $0)) }) {
            record.changeCount = PlanMetrics.opsChanged(from: previous, to: amended)
            record.edgesChanged = PlanMetrics.edgesChanged(from: previous, to: amended)
        }
        return ["changeset.json": try amended.encoded(), "graph.json": graphData,
                "plan.md": try unwrappedPlan(try currentPlan(inputs))]
    }

    /// The Revise round (spec §7.5): one patch against the review checkpoint's change set, held
    /// to `ReviseScope` (the chosen tasks only, the reviewer's edits locked) through the same
    /// single correction turn a polish patch gets. Seated by the polisher, or by the encoder when
    /// there is none (Sketch). Validated against the review checkpoint's graph, which is encode's
    /// carried forward, for the reason `polish` gives.
    private func revise(_ planned: PlannedRound, _ inputs: RoundInputs, _ record: inout RoundRecord) async throws -> [String: Data] {
        guard let revision = inputs.tape.revisions.first(where: { $0.number == planned.round }),
              let review = inputs.tape.checkpoints.last(where: { $0.stage == .yourReview && $0.round == planned.round }) else {
            throw Pause(diagnosis: Diagnosis(category: .harnessError, detail: "no review checkpoint for revision \(planned.round)",
                                             action: "Send the tasks back from review again."))
        }
        let (role, seat) = inputs.config.polisher(rotation: planned.rotation).map { ("polisher", $0) }
            ?? ("encoder", inputs.config.encoder)
        let plan = try currentPlan(inputs)
        let reviewDir = inputs.store.checkpointDirectory(review.id)
        let old = try ChangeSet.decode(Data(contentsOf: reviewDir.appendingPathComponent("changeset.json")))
        let graphData = try Data(contentsOf: reviewDir.appendingPathComponent("graph.json"))
        let graph = try IntakeJSON.decoder.decode(GraphSnapshot.self, from: graphData)
        let observedAt = old.graphObservedAt
        let work = inputs.store.workDirectory()
        let changeSetFile = work.appendingPathComponent("changeset.json"), graphFile = work.appendingPathComponent("graph.json")
        try ChangeSetPatch.numbered(old).write(to: changeSetFile, options: .atomic)
        try graphData.write(to: graphFile, options: .atomic)
        var ctx = context(inputs, graphFile: graphFile, observedAt: observedAt)
        ctx.visuals = visualCatalogue(inputs, plan: plan)
        ctx.archKeys = archKeys(plan: plan)
        let prompt = RoundPrompts.revise(ctx, planFile: plan.path, changeSetFile: changeSetFile.path, revision: revision,
                                         base: old, graph: graph)
        let (cs, run) = try await patchSeat(planned, role, seat, prompt: prompt,
                                            readable: [plan.deletingLastPathComponent(), work]
                                                + (ctx.visuals.isEmpty ? [] : [inputs.store.visualsRoot]), base: old,
                                            changeSetFile: changeSetFile, graph: graph, observedAt: observedAt,
                                            scope: ReviseScope(revision: revision, base: old), inputs: inputs, &record)
        record.changeCount = PlanMetrics.opsChanged(from: old, to: cs)
        publish(SeatResult(kind: .changeSet, ops: record.changeCount), run: run, inputs)
        record.edgesChanged = PlanMetrics.edgesChanged(from: old, to: cs)
        return ["changeset.json": try cs.encoded(), "plan.md": try unwrappedPlan(plan), "graph.json": graphData]
    }

    /// `bv`'s three robot reports, run by FD ITSELF against a fresh shadow of `changeSet` and
    /// written under `work/` as plain files for the polisher to read. No claude seat is ever
    /// granted `bv` (see `ShadowAnalytics`'s doc comment for why a scoped `--db` allow still
    /// isn't safe), so this is the only way the guidance reaches the prompt. Returns `nil` with
    /// a "… unavailable: …" note on any failure — building the shadow, running `bv`, or writing
    /// its output — since the analytics are an aid, not a gate; nothing here ever throws.
    private func buildShadowAnalytics(project: URL, changeSet: ChangeSet, in work: URL,
                                      inputs: RoundInputs) async -> (ShadowAnalytics?, String?) {
        let shadow = ShadowGraph(runner: runner, environment: inputs.environment)
        let shadowDir = work.appendingPathComponent("shadow", isDirectory: true)
        let shadowBeads: URL
        do {
            shadowBeads = try await shadow.build(project: project, changeSet: changeSet, in: shadowDir)
        } catch let failure as ShadowGraphBuildFailed {
            return (nil, "shadow graph unavailable: \(failure.detail)")
        } catch {
            return (nil, "shadow graph unavailable: \(error)")
        }

        // Every `bv` call runs with `cwd` = `shadowDir`, never `project`, for the same reason
        // `ShadowGraph` never lets `br` run with `cwd` = `project`: `bv` also auto-discovers a
        // `.beads` from `cwd` when `--db` is absent, and a call that fell back to that here
        // would silently read the real graph instead of the shadow.
        let runs: [(flag: String, filename: String)] = [("--robot-insights", "bv-insights.json"),
                                                        ("--robot-plan", "bv-plan.json"),
                                                        ("--robot-priority", "bv-priority.json")]
        var paths: [String: String] = [:]
        for run in runs {
            let result: CommandResult
            do {
                result = try await runner.run(executable: bvPath,
                    arguments: ["--db", shadowBeads.path, run.flag, "--format", "json", "--no-hooks"],
                    cwd: shadowDir, environment: inputs.environment)
            } catch {
                return (nil, "bv analytics unavailable: \(run.flag): \(error)")
            }
            guard result.exitCode == 0 else {
                let stderr = String(decoding: result.stdout, as: UTF8.self).prefix(200)
                return (nil, "bv analytics unavailable: \(run.flag) exit \(result.exitCode): \(stderr)")
            }
            let path = work.appendingPathComponent(run.filename)
            do {
                try result.stdout.write(to: path, options: .atomic)
            } catch {
                return (nil, "bv analytics unavailable: could not write \(run.filename): \(error)")
            }
            paths[run.filename] = path.path
        }
        return (ShadowAnalytics(insights: paths["bv-insights.json"]!, plan: paths["bv-plan.json"]!,
                                priority: paths["bv-priority.json"]!), nil)
    }

    /// One change-set seat: run it, stamp FD's own `graphObservedAt` (the agent's clock is not
    /// the one release drift-checks against), validate, and on failure resume the SAME session
    /// once with the errors listed — the same one-retry rule triage follows (spec §11), in
    /// words that ask for a `{changeSet, summary}` rather than triage's "recommendation".
    private func changeSetSeat(_ planned: PlannedRound, _ role: String, _ choice: ModelChoice, prompt: String,
                               readable: [URL], graph: GraphSnapshot, observedAt: Date,
                               inputs: RoundInputs, _ record: inout RoundRecord) async throws -> (ChangeSet, run: String) {
        var first = try await seat(ChangeSetOutput.self, planned, role, choice, prompt: prompt, schema: RoundSchemas.changeSet,
                                   cwd: inputs.project, readable: readable, inputs: inputs, &record)
        first.changeSet.graphObservedAt = observedAt
        record.note = first.summary
        let (known, states) = knownVisuals(inputs)
        let arch = knownArchKeys(inputs)
        let errors: ValidationErrors
        switch ChangeSetValidator.validate(first.changeSet, against: graph, knownVisuals: known, visualStates: states, knownArchKeys: arch) {
        case .success(let v):
            note(v.warnings, &record)
            return (v.changeSet, run: runName(planned, role))
        case .failure(let found): errors = found
        }
        let slot = record.slots.count - 1
        let correction = RoundPrompts.changeSetCorrection(errors: errors.errors, observedAt: observedAt)
        switch try await attempt(ChangeSetOutput.self, runName(planned, role) + "-correction", choice, prompt: correction,
                                 schema: RoundSchemas.changeSet, cwd: inputs.project, readable: readable,
                                 resume: record.slots[slot].sessionID, inputs: inputs) {
        case .failed(let diagnosis, _):
            record.slots[slot].status = .failed
            record.slots[slot].diagnosis = diagnosis
            throw Pause(diagnosis: diagnosis)
        case .ok(var second, let session):
            record.slots[slot].sessionID = session
            second.changeSet.graphObservedAt = observedAt
            record.note = second.summary
            switch ChangeSetValidator.validate(second.changeSet, against: graph, knownVisuals: known, visualStates: states, knownArchKeys: arch) {
            case .failure(let again):
                let diagnosis = Diagnosis(
                    category: .invalidOutput,
                    detail: "The change set failed validation twice: " + again.errors.map(\.userMessage).joined(separator: "; "),
                    action: "Retry the round, or switch this slot's model.")
                record.slots[slot].status = .failed
                record.slots[slot].diagnosis = diagnosis
                throw Pause(diagnosis: diagnosis)
            case .success(let v):
                note(v.warnings, &record)
                return (v.changeSet, run: runName(planned, role) + "-correction")
            }
        }
    }

    /// A polish-family seat: run it, apply its patch to `base`, validate what that makes, and
    /// on either failing resume the SAME session once with the problems listed — the rule
    /// `changeSetSeat` follows, for a patch. The correction is a whole patch again, applied to
    /// the same `base`. A Revise round's `scope` is checked first, and refused the same way.
    private func patchSeat(_ planned: PlannedRound, _ role: String, _ choice: ModelChoice, prompt: String,
                           readable: [URL], base: ChangeSet, changeSetFile: URL, graph: GraphSnapshot, observedAt: Date,
                           scope: ReviseScope? = nil,
                           inputs: RoundInputs, _ record: inout RoundRecord) async throws -> (ChangeSet, run: String) {
        /// What the agent (`messages`) and the human (`userMessages`) are told is wrong.
        struct Rejected: Error { var messages: [String]; var userMessages: [String] }
        let (known, states) = knownVisuals(inputs)
        let arch = knownArchKeys(inputs)
        /// The change set the patch makes, or why it can't be taken.
        func resolve(_ output: ChangeSetPatchOutput) -> Result<ValidatedChangeSet, Rejected> {
            // A Revise round's scope problems and the patch's own come back together, so the one
            // correction turn sees all of them.
            let outside = scope?.problems(output.patch) ?? []
            switch output.patch.apply(to: base) {
            case .failure(let found):
                return .failure(Rejected(messages: outside.map(\.message) + found.problems.map(\.message),
                                         userMessages: outside.map(\.userMessage) + found.problems.map(\.userMessage)))
            case .success(var cs):
                // The check after apply catches a locked op the per-entry rules missed.
                let refused = outside.isEmpty ? scope?.lockedChanges(in: cs) ?? [] : outside
                guard refused.isEmpty else {
                    return .failure(Rejected(messages: refused.map(\.message), userMessages: refused.map(\.userMessage)))
                }
                cs.graphObservedAt = observedAt
                switch ChangeSetValidator.validate(cs, against: graph, knownVisuals: known, visualStates: states, knownArchKeys: arch,
                                                   accepted: base) {
                case .failure(let errors):
                    return .failure(Rejected(messages: errors.errors.map(\.message), userMessages: errors.errors.map(\.userMessage)))
                case .success(let v): return .success(v)
                }
            }
        }
        let first = try await seat(ChangeSetPatchOutput.self, planned, role, choice, prompt: prompt, schema: RoundSchemas.patch,
                                   cwd: inputs.project, readable: readable, inputs: inputs, &record)
        record.note = first.summary
        let rejected: Rejected
        switch resolve(first) {
        case .success(let v):
            note(v.warnings, &record)
            return (v.changeSet, run: runName(planned, role))
        case .failure(let found): rejected = found
        }
        let slot = record.slots.count - 1
        let correction = RoundPrompts.patchCorrection(problems: rejected.messages, changeSetFile: changeSetFile.path)
        switch try await attempt(ChangeSetPatchOutput.self, runName(planned, role) + "-correction", choice, prompt: correction,
                                 schema: RoundSchemas.patch, cwd: inputs.project, readable: readable,
                                 resume: record.slots[slot].sessionID, inputs: inputs) {
        case .failed(let diagnosis, _):
            record.slots[slot].status = .failed
            record.slots[slot].diagnosis = diagnosis
            throw Pause(diagnosis: diagnosis)
        case .ok(let second, let session):
            record.slots[slot].sessionID = session
            record.note = second.summary
            switch resolve(second) {
            case .success(let v):
                note(v.warnings, &record)
                return (v.changeSet, run: runName(planned, role) + "-correction")
            case .failure(let again):
                let diagnosis = Diagnosis(
                    category: .invalidOutput,
                    detail: "The round's changes failed twice: " + again.userMessages.joined(separator: "; "),
                    action: "Retry the round, or switch this slot's model.")
                record.slots[slot].status = .failed
                record.slots[slot].diagnosis = diagnosis
                throw Pause(diagnosis: diagnosis)
            }
        }
    }

    // MARK: - Seat results

    /// `runs/<run>/result.json` — what the seat's row says the moment it finishes (`SeatResult`).
    /// Best effort: the checkpoint is the durable record, and a result that couldn't be written
    /// only leaves the row saying what files it touched until the round lands.
    private func publish(_ result: SeatResult, run: String, _ inputs: RoundInputs) {
        try? inputs.store.writeSeatResult(result, run: run)
    }

    /// The proposals and the sections they touch, each section once, in the order proposed.
    private func publishReview(_ review: ReviewOutput, run: String, _ inputs: RoundInputs) {
        var seen = Set<String>()
        let sections = review.changes.map(\.section).filter { seen.insert($0).inserted }
        publish(SeatResult(kind: .reviewer, changeCount: review.changes.count, sections: sections), run: run, inputs)
    }

    // MARK: - Seats

    private enum Attempt<T: Sendable>: Sendable {
        case ok(T, sessionID: String)
        case failed(Diagnosis, sessionID: String?)
    }

    /// A non-drafter seat: records its `SlotOutcome` either way, and pauses the round on
    /// failure — only drafters get a fallback, every other role is a single point the human
    /// has to look at.
    private func seat<T: Decodable & Sendable>(_ type: T.Type, _ planned: PlannedRound, _ role: String,
                                               persona: DrafterPersona? = nil, _ choice: ModelChoice, prompt: String,
                                               schema: String, cwd: URL, readable: [URL],
                                               access: HeadlessAccess = .readOnly,
                                               inputs: RoundInputs, _ record: inout RoundRecord) async throws -> T {
        switch try await attempt(type, runName(planned, role), choice, prompt: prompt, schema: schema, cwd: cwd,
                                 readable: readable, access: access, inputs: inputs) {
        case .ok(let value, let session):
            record.slots.append(SlotOutcome(role: role, persona: persona, used: choice, requested: choice,
                                            status: .ok, sessionID: session))
            return value
        case .failed(let diagnosis, let session):
            record.slots.append(SlotOutcome(role: role, persona: persona, used: choice, requested: choice,
                                            status: .failed, diagnosis: diagnosis, sessionID: session))
            throw Pause(diagnosis: diagnosis)
        }
    }

    /// One harness turn in its own `runs/<name>/`, parsed and decoded. Model and effort are
    /// always passed explicitly (a codex resume otherwise falls back to its config default).
    private func attempt<T: Decodable & Sendable>(_ type: T.Type, _ name: String, _ choice: ModelChoice, prompt: String,
                                                  schema: String, cwd: URL, readable: [URL],
                                                  access: HeadlessAccess = .readOnly,
                                                  resume: String? = nil, isRepair: Bool = false,
                                                  inputs: RoundInputs) async throws -> Attempt<T> {
        try Task.checkCancellation()
        let dir = inputs.store.runDirectory(name)
        let fm = FileManager.default
        // A retried round reuses its run names; the dead attempt's streams must not be mistaken
        // for this one's.
        if fm.fileExists(atPath: dir.path) { try fm.removeItem(at: dir) }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let schemaFile = dir.appendingPathComponent("schema.json")
        try Data(schema.utf8).write(to: schemaFile, options: .atomic)
        // A seat that fails before its CLI spawns (no account, no builder, signed out, a runtime
        // that refuses the agent) still leaves a finished `activity.json` with the reason, so its
        // row says why and a Stop after it keeps it (intake 2F3E8975: a gemini primary the
        // container refused left only `schema.json`, and its failure was seen nowhere).
        func notStarted(_ diagnosis: Diagnosis) -> Attempt<T> {
            ActivityPublisher(agent: choice.agent, project: inputs.project, cwd: cwd,
                              destination: dir.appendingPathComponent("activity.json"), now: inputs.now)
                .finish(exitCode: nil, error: diagnosis.detail)
            return .failed(diagnosis, sessionID: nil)
        }

        // The seat's account — its own override's, else the project's for this agent — as the app
        // resolved it at this runner's start.
        // An agent the file leaves out was added to the config after the runner started (only
        // a hand edit can do that): running it on the built-in home would bill an account the
        // project never chose, so the seat pauses and the next ▶ re-resolves.
        let billing: RunnerAccounts.Entry?
        if let accounts = inputs.accounts {
            guard let entry = accounts.entry(for: choice) else {
                return notStarted(Diagnosis(category: .harnessError,
                                         detail: "No account was resolved for \(choice.agent.displayName) when planning started",
                                         action: choice.account == nil
                                             ? "Press play again so Flight Deck picks this project's \(choice.agent.displayName) account."
                                             : "Press play again so Flight Deck picks the account chosen for this \(choice.agent.displayName) role."))
            }
            billing = entry
        } else {
            billing = nil
        }
        // Every seat of an intake reads what its request named outside the project, read-only.
        let named = NamedPaths.split(inputs.intake.namedPaths)
        let request = HeadlessRequest(agent: choice.agent, model: choice.model, effort: choice.effort, cwd: cwd,
                                     readableDirs: readable + named.folders,
                                     prompt: prompt + NamedPaths.promptSection(inputs.intake.namedPaths),
                                     schemaFile: schemaFile, schemaJSON: schema,
                                     resumeSessionID: resume, access: access, account: billing?.ref,
                                     readableFiles: named.files, namedFolders: named.folders)
        // `build` traps on an invalid write-mode request; checking first turns a wiring bug
        // into a paused round instead of a crashed runner.
        if let invalid = HeadlessCommand.validate(request) {
            return notStarted(Diagnosis(category: .harnessError, detail: "invalid headless request: \(invalid)",
                                     action: "This is a Flight Deck bug — report it."))
        }
        // A harness with no builder yet (grok/gemini until Tracks G/M) pauses the round with the
        // reason rather than crashing it or guessing an argv. `AvailableModels` keeps such a
        // harness out of every config, so reaching this means a hand-edited or newer intake.
        let command: (executable: String, arguments: [String], unsetEnvironment: [String])
        do { command = try HeadlessCommand.build(request, home: userHome) }
        catch .modelOutsideFamily(let agent, let model) {
            return notStarted(Diagnosis(category: .harnessError,
                                     detail: "\(model) is not a \(agent.displayName) model",
                                     action: "Pick a \(agent.displayName) model for this slot."))
        }
        catch {
            return notStarted(Diagnosis(category: .harnessError, detail: "\(choice.agent.rawValue) cannot run in planning rounds yet: \(error)",
                                     action: "Switch this slot to another agent."))
        }
        // The project's account for the seat's agent (`billing`): nil is the built-in home.
        // The seat's CLI is no one on the control socket: the runner's environment carries the
        // runner's own token, and no token at all would read as the unscoped human (a codex
        // shell can reach the socket). So it carries the value the socket refuses as invalid,
        // as a thread's agent does (`ThreadTurnExecutor.agentCaller`).
        var base = inputs.environment
        base[ThreadTurnExecutor.callerVariable] = ThreadTurnExecutor.agentCaller
        let environment = HeadlessCommand.environment(for: command, base: base, home: userHome,
                                                     account: request.account, namedPaths: named.folders + named.files)
        let profile = AgentProfiles.profile(for: choice.agent)
        if profile.headlessSignInPreflight, let signedOut = await signedOutDiagnosis(profile, cwd: cwd, environment: environment) {
            return notStarted(signedOut)
        }
        let launch: AgentLaunch
        do { launch = try await sandbox.confine(command, environment: environment, cwd: cwd, policy: AgentSandboxPolicy(request)) }
        catch {
            return notStarted(Diagnosis(category: .harnessError, detail: "\(choice.agent.displayName) can't run: \(error)",
                                     action: error.action(for: command.executable)))
        }
        defer { launch.cleanup() }

        // stdout is appended live, chunk by chunk as the child writes it, so the stream on disk
        // is never more than a pipe read behind the child — the runner's reader thread is the
        // file's single writer, and nothing ever rewrites it. The same chunks feed the seat's
        // `activity.json` (see `ActivityPublisher`).
        let stdoutFile = dir.appendingPathComponent("stdout")
        guard fm.createFile(atPath: stdoutFile.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: stdoutFile.path])
        }
        let stream = try FileHandle(forWritingTo: stdoutFile)
        defer { try? stream.close() }
        let activity = ActivityPublisher(agent: choice.agent, project: inputs.project, cwd: cwd,
                                         accountID: billing?.accountID, destination: dir.appendingPathComponent("activity.json"), now: inputs.now)
        activity.start()

        let runFile = dir.appendingPathComponent("run.json")
        let started = inputs.now()
        let pid = PIDBox()
        // agy can run on after its answer (`AgentResultWatch`): its result line ends the turn.
        let watch = AgentResultWatch(agent: choice.agent, label: "\(inputs.intake.id.uuidString.prefix(8)) \(name)")
        try Self.write(RunRecord(started: started).confined(launch), to: runFile)
        let result: CommandResult
        do {
            let ran = try await runner.run(executable: launch.executable, arguments: launch.arguments, cwd: cwd,
                                           environment: launch.environment, processGroup: true,
                                           onSpawn: { spawned in
                                               pid.set(spawned)
                                               watch?.spawned(spawned)
                                               try? Self.write(RunRecord(pid: spawned, started: started).confined(launch), to: runFile)
                                           },
                                           onStdout: { chunk in
                                               try? stream.write(contentsOf: chunk)
                                               activity.feed(chunk)
                                               watch?.feed(chunk)
                                           })
            result = watch?.settle(ran) ?? ran
        } catch is CancellationError {
            watch?.finished()
            try? Self.write(RunRecord(pid: pid.value, started: started, finished: inputs.now()).confined(launch), to: runFile)
            activity.finish(exitCode: nil)
            throw CancellationError()
        } catch {
            watch?.finished()
            try? Self.write(RunRecord(pid: pid.value, started: started, finished: inputs.now()).confined(launch), to: runFile)
            activity.finish(exitCode: nil, error: "Could not run \(command.executable)")
            return .failed(Diagnosis(category: .harnessError, detail: "Could not run \(command.executable): \(error)",
                                     action: "Check that \(command.executable) is installed, then retry."), sessionID: nil)
        }
        activity.finish(exitCode: result.exitCode, stderr: result.stderr)
        var session: String?
        var outcome: Attempt<T>
        do {
            guard result.exitCode == 0 else { throw NonZeroExit() }
            let parsed = try HeadlessOutput.parse(choice.agent, stdout: result.stdout)
            session = parsed.sessionID
            do {
                outcome = .ok(try RoundPrompts.decode(type, parsed.structured), sessionID: parsed.sessionID)
            } catch {
                // Classified against the error alone, not stdout: a plan that merely MENTIONS
                // "401" or "rate limit" must not read as an auth or quota failure.
                outcome = .failed(FailureDiagnosis.classify(exitCode: 0, stdout: Data(), stderr: "", parseError: error,
                                                            agent: choice.agent), sessionID: parsed.sessionID)
            }
        } catch {
            // agy reports its conversation even on a turn that produced no answer, and that
            // turn is resumable (`SchemaRepair`); every other harness still reports none here.
            let diagnosis = FailureDiagnosis.classify(exitCode: result.exitCode, stdout: result.stdout, stderr: result.stderr,
                                                      parseError: error is NonZeroExit ? nil : error, agent: choice.agent)
            outcome = .failed(FailureDiagnosis.explainingWithheldLogins(diagnosis, withheld: launch.withheldLogins, agent: choice.agent),
                              sessionID: error is NonZeroExit ? nil : HeadlessOutput.reportedSession(choice.agent, stdout: result.stdout))
        }
        // The finished record goes down BEFORE stderr: a write that fails would otherwise
        // leave a pid with no `finished`, which a restart's reaper reads as a child still
        // alive — and might signal whatever process has since reused that pid.
        try Self.write(RunRecord(pid: pid.value, sessionID: session, started: started, finished: inputs.now(),
                                 exitCode: result.exitCode).confined(launch), to: runFile)
        try Data(result.stderr.utf8).write(to: dir.appendingPathComponent("stderr"), options: .atomic)
        // The schema-repair hook (spec §3.4): a harness without a native schema flag gets ONE
        // resumed retry of an answer that failed to validate. `SchemaRepair.retry` decides
        // (Track M); it is nil for every native-schema harness, so claude/codex never get here.
        // The repair runs in its own `-repair` run dir so the failed answer stays on disk.
        if case .failed(let diagnosis, let failedSession) = outcome,
           let repair = SchemaRepair.retry(profile: AgentProfiles.profile(for: choice.agent), failure: diagnosis,
                                           sessionID: failedSession, access: access, isRepair: isRepair) {
            return try await attempt(type, name + "-repair", choice, prompt: repair.prompt, schema: schema, cwd: cwd,
                                     readable: readable, access: access, resume: repair.resumeSessionID,
                                     isRepair: true, inputs: inputs)
        }
        return outcome
    }

    private struct NonZeroExit: Error {}

    /// The sign-in preflight (`AgentProfile.headlessSignInPreflight`): a CLI whose headless run
    /// starts an interactive sign-in when signed out — `agy -p` opens a Google sign-in in the
    /// human's browser — is checked with its read-only `signInCheck` first, and a signed-out
    /// account pauses the seat as `authExpired` without the run ever being spawned. A check that
    /// cannot even run falls through to the real run, whose own failure is then diagnosed.
    /// Review C-5: the check is a launch of the agent's CLI in the repo, so it runs inside the
    /// sandbox too, with nothing writable; one that cannot be wrapped falls through the same way
    /// (the real run's wrap then refuses with the reason).
    private func signedOutDiagnosis(_ profile: any AgentProfile, cwd: URL, environment: [String: String]) async -> Diagnosis? {
        let check = profile.signInCheck
        guard let launch = try? await sandbox.confine((profile.binaryName, check.arguments, []), environment: environment, cwd: cwd,
                                             policy: AgentSandboxPolicy(readable: [cwd])) else { return nil }
        defer { launch.cleanup() }
        guard let result = try? await runner.run(executable: launch.executable, arguments: launch.arguments,
                                                 cwd: cwd, environment: launch.environment) else { return nil }
        let output = SignInCheckOutput(stdout: String(decoding: result.stdout, as: UTF8.self), stderr: result.stderr,
                                       exitCode: result.exitCode)
        guard case .signedOut(let hint) = check.readiness(output) else { return nil }
        return Diagnosis(category: .authExpired, detail: hint, action: hint)
    }

    private static func write(_ run: RunRecord, to url: URL) throws {
        try IntakeJSON.encoder.encode(run).write(to: url, options: .atomic)
    }

    // MARK: - Inputs

    /// Read the live graph fresh and write it to `work/graph.json` for the seat to read.
    /// `observedAt` is taken BEFORE the read, so a bead that changes during it is judged newer
    /// than the snapshot rather than silently older.
    private func readGraph(_ inputs: RoundInputs) async throws -> (GraphSnapshot, URL, Date) {
        let observedAt = inputs.now()
        let graph: GraphSnapshot
        do { graph = try await graphReader.read(project: inputs.project.path) }
        catch is CancellationError { throw CancellationError() }
        catch {
            throw Pause(diagnosis: Diagnosis(category: .harnessError, detail: "Could not read the task graph: \(error)",
                                             action: "Check that `br` works in the project, then retry the round."))
        }
        let file = inputs.store.workDirectory().appendingPathComponent("graph.json")
        try IntakeJSON.encoder.encode(graph).write(to: file, options: .atomic)
        return (graph, file, observedAt)
    }

    private func context(_ inputs: RoundInputs, graphFile: URL, observedAt: Date) -> RoundContext {
        // Only files that exist: listing a missing one sends the agent off to read it (see
        // `Triage.initialPrompt`'s doc).
        func existing(_ name: String) -> String? {
            let path = inputs.project.appendingPathComponent(name).path
            return FileManager.default.fileExists(atPath: path) ? path : nil
        }
        var context = RoundContext(intent: inputs.intake.intent, qa: inputs.intake.exchanges, graphFile: graphFile.path,
                            agentsFile: existing("AGENTS.md"), readmeFile: existing("README.md"),
                            notes: inputs.tape.pendingNotes, noteVersions: noteVersions(inputs),
                            humanEdits: userEdits(inputs).map { PlanLayers.promptDiff(generated: $0.generated, edited: $0.edited) },
                            observedAt: observedAt,
                            // Read fresh every round, like AGENTS.md: a kind proposed and released
                            // by another intake is offered to this one's next round.
                            kinds: KindRegistryStore.promptKinds(project: inputs.project),
                            threadDecisions: threadDecisions(inputs))
        // Written by Flight Deck at launch; missing or unreadable just means no calibration.
        context.calibration = (try? Data(contentsOf: inputs.store.intakeDirectory.appendingPathComponent("calibration.json")))
            .flatMap { try? IntakeJSON.decoder.decode(EstimateCalibration.self, from: $0) }
        return context
    }

    /// The ask threads' decisions since the last round STARTED (spec §11; ruling A-I2), read
    /// fresh from `threads/` (ThreadRunner's, read-only here), with the head plan's accepted
    /// diffs. Keyed on the start, not the landing: that round read its plan when it started, so
    /// a turn that ended while it ran reached no round yet, and this one is the first to hear it.
    /// A checkpoint from before rounds recorded their start falls back to its landing.
    private func threadDecisions(_ inputs: RoundInputs) -> [ThreadDecision] {
        let accepted = inputs.store.headPlanCheckpoint(in: inputs.tape).map { inputs.store.threadEditSources(checkpoint: $0) } ?? []
        let lastRound = inputs.tape.head.map { $0.startedAt ?? $0.createdAt }
        return ThreadDecisions.since(lastRound, reader: ThreadStore(intakeDirectory: inputs.store.intakeDirectory),
                                     accepted: accepted)
    }

    /// The version each pending note was written on, for those written on a plan other than the
    /// one this round reads (the head plan checkpoint).
    private func noteVersions(_ inputs: RoundInputs) -> [UUID: String] {
        let head = inputs.store.headPlanCheckpoint(in: inputs.tape)
        var out: [UUID: String] = [:]
        for entry in inputs.tape.pendingNotes.map({ TapeNote(note: $0, consumedBy: nil) }) {
            guard let id = NoteVersion.resolve(entry, checkpoints: inputs.tape.checkpoints, planText: { inputs.store.effectivePlan(checkpoint: $0) }),
                  id != head, let checkpoint = inputs.tape.checkpoints.first(where: { $0.id == id }) else { continue }
            out[entry.id] = NoteVersion.label(of: checkpoint)
        }
        return out
    }

    /// The head plan checkpoint's two layers when the human has edited it — read fresh each
    /// round, so an edit that landed between rounds is picked up by the next one. nil with no
    /// edit, and on a draft round (no plan yet).
    private func userEdits(_ inputs: RoundInputs) -> (generated: String, edited: String)? {
        guard let head = inputs.store.headPlanCheckpoint(in: inputs.tape),
              let edited = inputs.store.userEdits(checkpoint: head),
              let generated = PlanLayers.generatedPlan(inputs.store.checkpointDirectory(head)) else { return nil }
        return (generated, edited)
    }

    /// The newest checkpoint on the tape that has `relativePath` on disk.
    private func latestFile(_ relativePath: String, _ inputs: RoundInputs) -> URL? {
        inputs.tape.checkpoints.reversed().lazy
            .map { inputs.store.checkpointDirectory($0.id).appendingPathComponent(relativePath) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// The latest draft checkpoint's drafts in drafter order. A draft round records only the
    /// drafters that succeeded, so drafter 0's slot may be empty — the first surviving draft
    /// stands in for it.
    private func draftFiles(_ inputs: RoundInputs) throws -> [URL] {
        guard let cp = inputs.tape.checkpoints.last(where: { $0.stage == .draft }) else {
            throw Pause(diagnosis: Diagnosis(category: .harnessError, detail: "no draft checkpoint on the tape",
                                             action: "Run the draft round first."))
        }
        let dir = inputs.store.checkpointDirectory(cp.id).appendingPathComponent("drafts", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        let drafts = names.compactMap { name -> (Int, URL)? in
            guard name.hasSuffix(".md"), let i = Int(name.dropLast(3)) else { return nil }
            return (i, dir.appendingPathComponent(name))
        }.sorted { $0.0 < $1.0 }.map(\.1)
        guard !drafts.isEmpty else {
            throw Pause(diagnosis: Diagnosis(category: .harnessError, detail: "checkpoint \(cp.id) has no drafts",
                                             action: "Re-run the draft round."))
        }
        return drafts
    }

    /// A plan file's bytes as a new checkpoint stores them: unwrapped (`PlanLayers.readPlan`).
    /// Every plan a round records goes through here or `MarkdownUnwrap` directly — a checkpoint
    /// recorded wrapped is the awkward-to-edit text this exists to stop writing.
    private func unwrappedPlan(_ url: URL) throws -> Data {
        Data(PlanLayers.readPlan(try Data(contentsOf: url)).utf8)
    }

    /// The head plan checkpoint's EFFECTIVE plan (`PlanLayers`): its `plan.user.md` when the
    /// human edited it, else its `plan.md`, else — a draft checkpoint, with no synthesis yet
    /// (Sketch) — the first surviving draft. Only the head counts: an edit to an older
    /// checkpoint is kept on disk but feeds nothing. Encode, polish, fresh-eyes and dedup copy
    /// this file into their own checkpoint's `plan.md`, so the edits carry forward as plan.
    /// The visual ids a change set may cite: the head plan's stored visuals, pending fence or not
    /// (A2-1), as `block.json` has them now (A2-2: a Make primary after the head checkpoint is the
    /// human's current choice). `Set()`, never nil, for a plan with none.
    private func knownVisuals(_ inputs: RoundInputs) -> (Set<String>, [String: Set<String>]) {
        let text = (try? currentPlan(inputs)).flatMap { try? Data(contentsOf: $0) }.map { String(decoding: $0, as: UTF8.self) }
        let states = PlanVisualFence.knownVisualStates(plan: text, store: DiskVisualStore(tape: inputs.store))
        return (Set(states.keys), states)
    }

    /// The entry keys of the head plan's `fd-arch` blocks, sorted: what a task may cite in `archRefs`.
    /// `Set()`, never nil, for a plan with no block.
    private func knownArchKeys(_ inputs: RoundInputs) -> Set<String> {
        guard let plan = try? currentPlan(inputs) else { return [] }
        return Set(archKeys(plan: plan))
    }

    private func archKeys(plan: URL) -> [String] {
        let text = (try? Data(contentsOf: plan)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return PlanArchKeys.keys(in: text).sorted()
    }

    /// Validation's warnings (visual refs it dropped) on the round's note, after the agent's summary.
    private func note(_ warnings: [String], _ record: inout RoundRecord) {
        guard !warnings.isEmpty else { return }
        record.note = ([record.note].compactMap { $0 }.filter { !$0.isEmpty } + warnings).joined(separator: "\n")
    }

    /// What a planning round is offered about visuals (spec §11, wave 2): the plan's visuals with
    /// their files, and the kinds the integrator may ask for. nil when there is neither, so a
    /// round on a plan with no visuals and no providers runs exactly as it always did.
    /// Gated on this round's own integrator, from its rotation (A2-9), which is also recorded as
    /// the agent that makes the round's requests.
    private func roundVisuals(_ inputs: RoundInputs, plan: URL, planned: PlannedRound) -> RoundVisuals? {
        let entries = visualCatalogue(inputs, plan: plan)
        let kinds = visualKinds(inputs.project)
        let integrator = inputs.config.integrator(rotation: planned.rotation)
        let usable = kinds.filter { VisualKindCatalogue.unavailable($0, agent: integrator.agent) == nil }
        guard !entries.isEmpty || !usable.isEmpty else { return nil }
        let text = (try? Data(contentsOf: plan)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let store = DiskVisualStore(tape: inputs.store)
        let jobs = VisualJobStore(intakeDirectory: inputs.store.intakeDirectory)
        let blocks = PlanVisualFence.blocks(in: text).map(\.id)
        let made = Set(blocks.filter { store.blockState($0) != nil }.map(\.rawValue))
        // Placeholders a job is already making or offering (A2-5): asked for once, never twice.
        let requested = Set(blocks.filter { id in
            jobs.jobs(id).contains { !$0.alternate && $0.state != .failed }
        }.map(\.rawValue)).subtracting(made)
        let catalogue = usable.isEmpty ? "No visual kinds can be made for this intake, so ask for none."
            : "Kinds you may ask for:\n" + usable.map { o in
                "- `\(o.kind)` — \(o.summary)" + (o.cost.map { " (about \($0.seconds) s and \($0.tokens) tokens)" } ?? "")
            }.joined(separator: "\n")
        return RoundVisuals(entries: entries, made: made, requested: requested,
                            maker: usable.isEmpty ? nil : integrator,
                            integrate: RoundPrompts.integrateVisuals(kinds: catalogue, visuals: entries,
                                                                     requested: requested.sorted()))
    }

    /// The visuals catalogue (spec §12) for the plan at `plan`, as `block.json` has each visual
    /// now (A2-2): the same rule as `knownVisuals` and release.
    private func visualCatalogue(_ inputs: RoundInputs, plan: URL) -> [VisualCatalogueEntry] {
        let text = (try? Data(contentsOf: plan)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return VisualCatalogue.entries(plan: text, store: DiskVisualStore(tape: inputs.store), tape: inputs.store)
    }

    private func currentPlan(_ inputs: RoundInputs) throws -> URL {
        guard let head = inputs.store.headPlanCheckpoint(in: inputs.tape),
              let url = PlanLayers.effectiveURL(inputs.store.checkpointDirectory(head)) else {
            throw Pause(diagnosis: Diagnosis(category: .harnessError, detail: "no plan on the tape",
                                             action: "Run the draft round first."))
        }
        return url
    }
}

/// `<stage>-<round>-<role>[-<i>]`, the `runs/` directory name for one harness child.
/// Lines as an editor numbers them: a trailing newline ends the last line, it doesn't start another.
private func lineCount(_ text: String) -> Int {
    guard !text.isEmpty else { return 0 }
    let n = text.split(separator: "\n", omittingEmptySubsequences: false).count
    return text.hasSuffix("\n") ? n - 1 : n
}

private func runName(_ planned: PlannedRound, _ role: String, _ index: Int? = nil) -> String {
    planned.runNamePrefix + role + (index.map { "-\($0)" } ?? "")
}

extension PlannedRound {
    /// What every one of this round's `runs/` directory names starts with — shared by
    /// `runName` and `TapeStore.activities(forRound:)` so the two can't disagree. The trailing
    /// dash keeps round 1 from also matching round 10.
    var runNamePrefix: String { "\(stage.rawValue)-\(round)-" }
}

/// Internal control flow: a seat failed in a way the human has to see. Caught in `run` and
/// turned into `.paused` together with whatever the record had collected so far.
private struct Pause: Error {
    let diagnosis: Diagnosis
    static func config(_ missing: String) -> Pause {
        Pause(diagnosis: Diagnosis(category: .harnessError, detail: "the round config has \(missing)",
                                   // A `.shaping` intake's config is fixed, so "edit the
                                   // config" was an action nobody could take from here.
                                   action: "Discard this intake and capture it again with a different fidelity, or with that agent filled in the Rounds editor."))
    }
}

/// The child's pid, set from `onSpawn` (another thread) and read after the run returns.
private final class PIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: Int32?
    func set(_ p: Int32) { lock.lock(); pid = p; lock.unlock() }
    var value: Int32? { lock.lock(); defer { lock.unlock() }; return pid }
}

/// One round's visuals, as `RoundExecutor.roundVisuals` found them.
struct RoundVisuals: Sendable {
    let entries: [VisualCatalogueEntry]
    /// The visuals with a block state: a round's request for one of these is refused (D16).
    let made: Set<String>
    /// Placeholders a job is already making or offering: refused as a second request (A2-5).
    let requested: Set<String>
    /// The agent that makes this round's requests; nil when no kind is offered.
    let maker: ModelChoice?
    /// The integrator's instructions (`RoundPrompts.integrateVisuals`).
    let integrate: String

    /// The visual schema only when the plan has a visual to aim an issue at (A2-7).
    var reviewSchema: String { entries.isEmpty ? RoundSchemas.review : RoundSchemas.reviewVisual }

    /// What a reviewing seat on `agent` reads: sources, and snapshots only when it can open images.
    func review(_ agent: AgentID) -> String {
        RoundPrompts.visualsForReview(entries, readsImages: HeadlessCommand.readsImages(agent))
    }

    func readable(_ inputs: RoundInputs) -> [URL] { entries.isEmpty ? [] : [inputs.store.visualsRoot] }
}
