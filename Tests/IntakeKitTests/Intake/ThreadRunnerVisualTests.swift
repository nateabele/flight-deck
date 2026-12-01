import XCTest
@testable import IntakeKit

/// A scripted agent for visual jobs, in the manner of `scripts/opencodeprobe/fake_llm.py`: a word
/// in the human's message picks what each turn asks for, and a job run (a request with a
/// `writable` draft) writes the files that word calls for. No token is spent.
///
///     DRAW            -> makeVisual diagram.sequence, new visual
///     DRAW_GEN        -> makeVisual diagram.rendered (a kind with a generator)
///     DRAW_BAD        -> makeVisual; every job attempt writes a diagram that loads a CDN
///     DRAW_BAD_ONCE   -> makeVisual; the first attempt loads a CDN, the retry is clean
///     ALTERNATE <id>  -> addAlternate diagram.flow for <id>
///     FILL <id>       -> makeVisual diagram.sequence for the placeholder <id>
private final class VisualAgent: ThreadTurnExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [ThreadTurnRequest] = []
    private var mode: [ThreadID: String] = [:]
    var requests: [ThreadTurnRequest] { lock.withLock { _requests } }
    var jobRequests: [ThreadTurnRequest] { requests.filter { $0.writable != nil } }

    func run(_ r: ThreadTurnRequest) async throws -> ThreadTurnOutcome {
        let attempt: Int = lock.withLock {
            _requests.append(r)
            return _requests.filter { $0.writable != nil && $0.thread == r.thread }.count
        }
        let session = "sess-\(r.thread.raw.uuidString.prefix(8))"
        if let draft = r.writable {
            let word = lock.withLock { mode[r.thread] } ?? "DRAW"
            if word == "DRAW_HUGE" {
                // A runaway agent: it keeps writing past the limit and never answers on its own.
                try Data(count: VisualStoreLimits.maxFileBytes + 1).write(to: draft.appendingPathComponent("huge.bin"))
                try await Task.sleep(nanoseconds: 30_000_000_000)
                return .answered(ThreadAnswer(reply: "never"), sessionID: session)
            }
            let bad = word == "DRAW_BAD" || (word == "DRAW_BAD_ONCE" && attempt == 1)
            let source = bad ? "%% <script src=\"https://cdn.example.com/x.js\"></script>\nsequenceDiagram\n  A->>B: hi\n"
                : "sequenceDiagram\n  Phone->>Mac: pair\n  Mac->>hostd: register\n"
            try Data(source.utf8).write(to: draft.appendingPathComponent("diagram.mmd"))
            try Data(#"{"title":"Pairing handshake","caption":"Phone, Mac and hostd","states":[]}"#.utf8)
                .write(to: draft.appendingPathComponent("visual.json"))
            return .answered(ThreadAnswer(reply: "Written."), sessionID: session)
        }
        let human = r.prompt.components(separatedBy: "The human says:").last ?? r.prompt
        let word = ["DRAW_BAD_ONCE", "DRAW_BAD", "DRAW_GEN", "DRAW_HUGE", "DRAW_FENCE", "DRAW", "ALTERNATE", "FILL"].first { human.contains($0) }
        lock.withLock { mode[r.thread] = word }
        let after = { (key: String) in
            human.components(separatedBy: key + " ").last?.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        }
        let actions: [ThreadAction]
        switch word {
        case "DRAW", "DRAW_BAD", "DRAW_BAD_ONCE", "DRAW_HUGE":
            actions = [.makeVisual(VisualAsk(kind: "diagram.sequence", brief: "The pairing handshake between phone, Mac and hostd"))]
        case "DRAW_FENCE":
            actions = [.makeVisual(VisualAsk(kind: "diagram.sequence", brief: "```\nThe handshake"))]
        case "DRAW_GEN":
            actions = [.makeVisual(VisualAsk(kind: "diagram.rendered", brief: "Rendered handshake"))]
        case "ALTERNATE":
            actions = [.addAlternate(AlternateAsk(visualID: after("ALTERNATE"), kind: "diagram.flow", brief: "As a flow",
                                                  reason: "Shows the retry loop"))]
        case "FILL":
            actions = [.makeVisual(VisualAsk(kind: "diagram.sequence", visualID: after("FILL"), brief: "Fill the placeholder"))]
        default: actions = []
        }
        return .answered(ThreadAnswer(reply: "On it.", actions: actions), sessionID: session)
    }
}

/// The provider side, faked: three kinds, one of which runs a generator that writes an SVG
/// beside the agent's source.
private final class FakeHost: VisualProviderHosting, @unchecked Sendable {
    private let lock = NSLock()
    private var _generated = 0
    var generated: Int { lock.withLock { _generated } }

    func kinds(repo: URL?) -> [VisualKindOffer] {
        [VisualKindOffer(kind: "diagram.sequence", providerID: "fd.diagram.mermaid", summary: "Message order",
                         output: "mermaid", entry: "diagram.mmd", pins: "nodes", costSeconds: 20, costTokens: 6000),
         VisualKindOffer(kind: "diagram.flow", providerID: "fd.diagram.mermaid", summary: "Flow", output: "mermaid",
                         entry: "diagram.mmd", pins: "nodes", costSeconds: 20, costTokens: 6000),
         VisualKindOffer(kind: "diagram.rendered", providerID: "acme.render", summary: "Rendered", output: "svg",
                         entry: "diagram.mmd", hasGenerator: true),
         VisualKindOffer(kind: "comp.screen", providerID: "acme.comps", summary: "A screen", output: "html",
                         entry: "index.html", unavailable: "needs approval in Settings → Flight Control")]
    }

    func generate(_ offer: VisualKindOffer, draft: URL, intake: UUID, visualID: VisualID, revision: Int,
                  attempt: CanvasCompAttempt?) async -> VisualGenerateOutcome {
        guard offer.hasGenerator else { return .nothingToRun }
        lock.withLock { _generated += 1 }
        let svg = #"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><rect width="10" height="10"/></svg>"#
        try? Data(svg.utf8).write(to: draft.appendingPathComponent("diagram.svg"))
        return .generated
    }
}

final class ThreadRunnerVisualTests: XCTestCase {
    static let plan = """
    # Plan

    ## Pairing
    The phone pairs with the Mac. Then the Mac registers with hostd.

    ## Sync
    The client syncs.
    """

    private var root: URL!
    private var intakeID: UUID!
    private var directory: URL { IntakeStore(root: root).directory(for: intakeID) }
    private var tapeStore: TapeStore { TapeStore(intakeDirectory: directory) }
    private var store: ThreadStore { ThreadStore(intakeDirectory: directory) }
    private var visuals: DiskVisualStore { DiskVisualStore(intakeDirectory: directory) }
    private var jobs: VisualJobStore { VisualJobStore(intakeDirectory: directory) }
    private var commands: ThreadCommandStore { ThreadCommandStore(intakeDirectory: directory) }
    private let created = Date(timeIntervalSince1970: 1_790_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("fd-thread-visuals-\(UUID().uuidString)")
        let project = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        var intake = Intake(projectPath: project.path, intent: "Pair the phone")
        let claude = ModelChoice(agent: .claude, model: "m", effort: "high")
        intake.roundConfig = RoundConfig(drafters: [], synthesizer: nil, reviewer: nil, integrator: claude, encoder: claude,
                                         polisher: nil, refinementCap: 1, polishCap: 0, freshEyesAndDedup: false,
                                         defaultPlay: .step, customized: false)
        intakeID = intake.id
        try IntakeStore(root: root).save(intake)
        var tape = Tape()
        try tapeStore.writeCheckpoint(Checkpoint(id: 1, stage: .refine, round: 1, major: false, createdAt: created),
                                      files: ["plan.md": Data(Self.plan.utf8)], into: &tape)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func runner(_ agent: VisualAgent, host: FakeHost? = FakeHost()) -> ThreadRunner {
        ThreadRunner(root: root, intakeID: intakeID, executor: agent, pollInterval: .milliseconds(10), now: Date.init,
                     mergeRunner: SystemCommandRunner(), hooks: .init(), visualHost: host)
    }

    private let anchor = ThreadAnchor(note: NoteAnchor(checkpoint: 1, quote: "The phone pairs with the Mac.", section: "## Pairing"))

    @discardableResult
    private func ask(_ text: String, agent: AgentID = .claude) throws -> ThreadID {
        let id = ThreadID()
        try commands.append(.open(id, anchor, title: "Pairing", agent: agent, model: "m", effort: "high"))
        try commands.append(.message(id, text: text, messageID: UUID().uuidString, source: nil, elementID: nil, subjectRevision: nil))
        return id
    }

    private func onlyVisual() throws -> VisualID {
        let ids = (try FileManager.default.contentsOfDirectory(atPath: tapeStore.visualsRoot.path)).compactMap(VisualID.init(rawValue:))
        XCTAssertEqual(ids.count, 1, "\(ids)")
        return try XCTUnwrap(ids.first)
    }

    private func queuedEdits() -> [String] {
        tapeStore.commands(after: 0).compactMap { if case .applyThreadDiff(_, _, _, let md) = $0.command { md } else { nil } }
    }
    private func queuedEdit() -> String? { queuedEdits().last }

    // MARK: - makeVisual that succeeds

    /// A thread asks for a diagram: the job runs the thread's agent on its own session with Write
    /// confined to the draft, the draft becomes r1 with a manifest and the block names it, and the
    /// plan gets the pending block after the anchored paragraph, through the auto-accepted diff path.
    func testAThreadsMakeVisualBecomesAFinalRevisionAndAPlanBlock() async throws {
        let agent = VisualAgent()
        let thread = try ask("DRAW the handshake")
        await runner(agent).run()

        let id = try onlyVisual()
        XCTAssertTrue(id.rawValue.hasPrefix("sequence-"), id.rawValue)
        let job = try XCTUnwrap(jobs.jobs(id).first)
        XCTAssertEqual(job.state, .done, job.failure ?? "")
        XCTAssertEqual(job.revision, 1)
        XCTAssertEqual(job.attempts, 1)

        let job1 = try XCTUnwrap(agent.jobRequests.first)
        XCTAssertEqual(job1.thread, thread)
        XCTAssertEqual(job1.resumeSessionID, "sess-\(thread.raw.uuidString.prefix(8))", "the thread's own session")
        XCTAssertEqual(job1.writable?.lastPathComponent, "draft-1")
        XCTAssertTrue(job1.prompt.contains("Write its files into \(job1.writable!.path)"))

        let revision = try XCTUnwrap(visuals.revision(id, r: 1))
        XCTAssertEqual(revision.manifest.provider, "fd.diagram.mermaid")
        XCTAssertEqual(revision.manifest.kind, "diagram.sequence")
        XCTAssertEqual(revision.manifest.title, "Pairing handshake")
        XCTAssertEqual(revision.manifest.entry, "diagram.mmd")
        XCTAssertEqual(revision.manifest.pins, .node)
        XCTAssertEqual(revision.manifest.madeBy, .thread(thread))
        XCTAssertTrue(revision.manifest.primary)
        XCTAssertEqual(Set(revision.manifest.files.map(\.path)), ["diagram.mmd", "visual.json"])
        XCTAssertNotNil(visuals.read(id, r: 1, name: "diagram.mmd", offset: 0, limit: 1000), "the store serves it")
        XCTAssertEqual(visuals.blockState(id), BlockState(representations: [RevisionRef(visualID: id, r: 1)],
                                                           primary: RevisionRef(visualID: id, r: 1)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: jobs.draftDirectory(id, r: 1).path), "the draft became r1")

        let edit = try XCTUnwrap(queuedEdits().first, "the block reached the plan as an accepted thread edit")
        XCTAssertTrue(edit.contains("""
        The phone pairs with the Mac. Then the Mac registers with hostd.

        ```fd-visual id=\(id.rawValue) pending
        The pairing handshake between phone, Mac and hostd
        ```

        ## Sync
        """), edit)
        XCTAssertEqual(store.diffs(thread).first?.state, .accepted)
        XCTAssertEqual(store.turns(thread).first?.actions.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.workspaceDirectory(thread).appendingPathComponent("visuals.md").path))
    }

    // MARK: - Validation fails, then gives up

    /// A draft that loads from a CDN is refused; the refusal goes back to the agent on the same
    /// session, twice, and then the job fails with the reason and nothing is made.
    func testADraftThatKeepsFailingValidationGivesUpAfterTwoRetries() async throws {
        let agent = VisualAgent()
        try ask("DRAW_BAD the handshake")
        await runner(agent).run()

        let id = try onlyVisual()
        XCTAssertEqual(agent.jobRequests.count, 3, "the first attempt and two retries")
        XCTAssertTrue(agent.jobRequests[1].prompt.contains("was not accepted"), agent.jobRequests[1].prompt)
        XCTAssertTrue(agent.jobRequests[1].prompt.contains("https://cdn.example.com"))
        let job = try XCTUnwrap(jobs.jobs(id).first)
        XCTAssertEqual(job.state, .failed)
        XCTAssertEqual(job.attempts, 3)
        XCTAssertTrue(job.failure?.contains("reaches outside the visual") ?? false, job.failure ?? "")
        XCTAssertNil(visuals.blockState(id))
        XCTAssertTrue(visuals.revisions(id).isEmpty)
    }

    /// One refusal, then a clean retry: made on the second attempt.
    func testARefusedDraftIsFixedOnTheRetry() async throws {
        let agent = VisualAgent()
        try ask("DRAW_BAD_ONCE the handshake")
        await runner(agent).run()
        let id = try onlyVisual()
        XCTAssertEqual(agent.jobRequests.count, 2)
        XCTAssertEqual(jobs.jobs(id).first?.state, .done)
        XCTAssertEqual(jobs.jobs(id).first?.attempts, 2)
        XCTAssertNotNil(visuals.revision(id, r: 1))
    }

    // MARK: - A generator job

    /// A kind with a generator: ProviderHost runs it after the agent writes, and what it wrote is
    /// part of the revision.
    func testAGeneratorKindRunsTheGeneratorAndKeepsItsOutput() async throws {
        let agent = VisualAgent()
        let host = FakeHost()
        try ask("DRAW_GEN it")
        await runner(agent, host: host).run()
        let id = try onlyVisual()
        XCTAssertEqual(host.generated, 1)
        XCTAssertEqual(jobs.jobs(id).first?.state, .done, jobs.jobs(id).first?.failure ?? "")
        let files = Set(try XCTUnwrap(visuals.revision(id, r: 1)).manifest.files.map(\.path))
        XCTAssertEqual(files, ["diagram.mmd", "diagram.svg", "visual.json"])
    }

    // MARK: - An alternate

    func testAnAlternateJoinsTheFilmstripWithItsReasonAndNeverTakesThePrimary() async throws {
        let agent = VisualAgent()
        let thread = try ask("DRAW the handshake")
        await runner(agent).run()
        let id = try onlyVisual()
        try commands.append(.message(thread, text: "ALTERNATE \(id.rawValue)", messageID: "m2", source: nil, elementID: nil,
                                     subjectRevision: nil))
        await runner(agent).run()

        let state = try XCTUnwrap(visuals.blockState(id))
        XCTAssertEqual(state.primary.r, 1, "an alternate is never the primary")
        XCTAssertEqual(state.representations.map(\.r), [1, 2])
        XCTAssertEqual(state.alternates, [VisualAlternate(revision: 2, kind: "diagram.flow", reason: "Shows the retry loop",
                                                          by: .thread(thread))])
        let r2 = try XCTUnwrap(visuals.revision(id, r: 2))
        XCTAssertFalse(r2.manifest.primary)
        XCTAssertEqual(r2.manifest.parent, 1)
        XCTAssertEqual(r2.manifest.kind, "diagram.flow")
    }

    /// The human's Make primary is a command; ThreadRunner writes block.json.
    func testMakePrimarySwapsTheStarAndKeepsTheOldPrimaryAsAnAlternate() async throws {
        let agent = VisualAgent()
        let thread = try ask("DRAW the handshake")
        await runner(agent).run()
        let id = try onlyVisual()
        try commands.append(.message(thread, text: "ALTERNATE \(id.rawValue)", messageID: "m2", source: nil, elementID: nil,
                                     subjectRevision: nil))
        await runner(agent).run()
        try commands.append(.makePrimary(visualID: id.rawValue, revision: 2))
        await runner(agent).run()
        let state = try XCTUnwrap(visuals.blockState(id))
        XCTAssertEqual(state.primary.r, 2)
        XCTAssertEqual(state.representations.map(\.r), [1, 2])
        XCTAssertEqual(state.alternates?.map(\.revision), [1])
    }

    // MARK: - Refusals

    /// An agent whose adapter can't confine writes is told so, and makes nothing.
    func testAnAgentThatCantConfineWritesIsRefused() async throws {
        let agent = VisualAgent()
        let thread = try ask("DRAW the handshake", agent: .codex)
        await runner(agent).run()
        XCTAssertTrue(agent.jobRequests.isEmpty)
        // The refusal goes back to the agent as its retry, like any refused action.
        XCTAssertGreaterThanOrEqual(agent.requests.count, 2)
        XCTAssertTrue(agent.requests[1].prompt.contains("diagram.sequence can't be made: this agent can't make visuals"),
                      agent.requests[1].prompt)
        XCTAssertNil(store.turns(thread).first?.actions.first, "nothing of the refused answer is kept")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tapeStore.visualsRoot.path))
    }

    /// The workspace lists the kinds and, separately, the ones that can't be used with why.
    func testTheWorkspaceCatalogueListsUnavailableKindsWithTheirReason() async throws {
        let agent = VisualAgent()
        let thread = try ask("hello")
        await runner(agent).run()
        let text = try String(contentsOf: store.workspaceDirectory(thread).appendingPathComponent("visuals.md"), encoding: .utf8)
        XCTAssertTrue(text.contains("`diagram.sequence` — Message order"), text)
        XCTAssertTrue(text.contains("about 20 s and 6000 tokens"), text)
        XCTAssertTrue(text.contains("Kinds you can't make here:\n\n- `comp.screen` — needs approval in Settings → Flight Control"), text)
        XCTAssertTrue(agent.requests.first?.prompt.contains("makeVisual") ?? false)
    }

    // MARK: - A round's visual requests

    private func landRoundWithRequest(kind: String) throws {
        let plan = Self.plan + "\n\n```fd-visual id=handshake pending\nThe handshake\n```\n"
        var tape = tapeStore.loadTape()
        let record = RoundVisualRecord(requests: [RoundVisualRequest(id: "handshake", kind: kind, brief: "The handshake",
                                                                     reason: "Order matters")])
        try tapeStore.writeCheckpoint(Checkpoint(id: 2, parent: 1, stage: .refine, round: 2, major: false, createdAt: created),
                                      files: ["plan.md": Data(plan.utf8),
                                              RoundVisualRecord.fileName: try IntakeJSON.encoder.encode(record)], into: &tape)
    }

    /// No approval step (ruling 2026-12-01): a round's request is made at once, whatever its kind,
    /// on the integrator, in a fresh session.
    func testARoundsRequestIsMadeAtOnce() async throws {
        try landRoundWithRequest(kind: "diagram.sequence")
        let agent = VisualAgent()
        await runner(agent).run()

        let id = VisualID(rawValue: "handshake")!
        let job = try XCTUnwrap(jobs.jobs(id).first)
        XCTAssertEqual(job.state, .done, job.failure ?? "")
        XCTAssertEqual(job.by, .round("Refine 2"))
        XCTAssertEqual(agent.jobRequests.count, 1)
        XCTAssertNil(agent.jobRequests.first?.resumeSessionID, "a round's request starts fresh")
        XCTAssertTrue(agent.jobRequests.first?.prompt.contains("You are making a visual") ?? false)
        XCTAssertEqual(visuals.blockState(id)?.primary.r, 1)
        XCTAssertEqual(jobs.roundsCursor(), 2)
    }

    /// A round's request and its proposed alternate are queued when read, never suggested.
    func testARoundsRequestAndAlternateAreQueuedNeverSuggested() async throws {
        let plan = Self.plan + "\n\n```fd-visual id=handshake pending\nThe handshake\n```\n"
        var tape = tapeStore.loadTape()
        let record = RoundVisualRecord(
            requests: [RoundVisualRequest(id: "handshake", kind: "diagram.state", brief: "b", reason: "r")],
            alternates: [RoundAlternateProposal(visualID: "handshake", kind: "diagram.flow", brief: "As a flow", reason: "loop")])
        try tapeStore.writeCheckpoint(Checkpoint(id: 2, parent: 1, stage: .refine, round: 2, major: false, createdAt: created),
                                      files: ["plan.md": Data(plan.utf8), RoundVisualRecord.fileName: try IntakeJSON.encoder.encode(record)],
                                      into: &tape)
        let keeper = ThreadKeeper(store: store, tapeStore: tapeStore, commands: commands, now: Date.init)
        let offers = FakeHost().kinds(repo: nil) + [VisualKindOffer(kind: "diagram.state", providerID: "p", summary: "States",
                                                                   output: "mermaid", entry: "diagram.mmd")]
        await keeper.pickUpRoundRequests(offers: { offers })
        let made = jobs.jobs(VisualID(rawValue: "handshake")!)
        XCTAssertEqual(made.map(\.id), ["cp2-0", "cp2-1"])
        XCTAssertEqual(made.map(\.state), [.queued, .queued])
        XCTAssertEqual(made.map(\.alternate), [false, true])
    }

    /// A job an older version left suggested is queued when the runner starts and made, with no command.
    /// An old approved.json is ignored, and an old `makeSuggested` line is harmless.
    func testAStoredSuggestedJobIsQueuedAtStartAndMadeWithNoCommand() async throws {
        try landRoundWithRequest(kind: "diagram.sequence")
        let id = VisualID(rawValue: "handshake")!
        try jobs.save([VisualJob(id: "cp2-0", visualID: id, kind: "diagram.sequence", brief: "The handshake", by: .round("Refine 2"),
                                 checkpoint: 2, state: .suggested, cost: .init(seconds: 20, tokens: 6000), createdAt: created)], for: id)
        try FileManager.default.createDirectory(at: jobs.stateDirectory, withIntermediateDirectories: true)
        try Data(#"{"kinds":["diagram.flow"]}"#.utf8).write(to: jobs.stateDirectory.appendingPathComponent("approved.json"))
        try commands.append(.makeSuggested(visualID: "nowhere", job: "cp9-9"))
        try jobs.saveRoundsCursor(2)
        XCTAssertTrue(jobs.hasPendingWork(toStart: true), "the app starts a runner to queue it")
        XCTAssertFalse(jobs.hasPendingWork(), "a runner already alive does not wait on it")

        let agent = VisualAgent()
        await runner(agent).run()
        XCTAssertEqual(jobs.jobs(id).first?.state, .done, jobs.jobs(id).first?.failure ?? "")
        XCTAssertEqual(agent.jobRequests.count, 1)
        XCTAssertNotNil(visuals.revision(id, r: 1))
        XCTAssertFalse(jobs.hasPendingWork(toStart: true))
    }

    /// An old command log's `makeSuggested` still queues a job that is somehow still suggested.
    func testAnOldMakeSuggestedStillQueuesASuggestedJob() async throws {
        try landRoundWithRequest(kind: "diagram.sequence")
        let id = VisualID(rawValue: "handshake")!
        try jobs.save([VisualJob(id: "cp2-0", visualID: id, kind: "diagram.sequence", brief: "b", by: .round("Refine 2"),
                                 checkpoint: 2, state: .suggested, createdAt: created)], for: id)
        try commands.append(.makeSuggested(visualID: id.rawValue, job: "cp2-0"))
        let keeper = ThreadKeeper(store: store, tapeStore: tapeStore, commands: commands, now: Date.init)
        await keeper.fold()
        XCTAssertEqual(jobs.jobs(id).first?.state, .queued)
    }

    /// A failed job is put back up on a later runner start, at most twice (three runs in all, each with
    /// the agent's own retries), counted on disk so a restart doesn't give it more; then it stays failed.
    func testAFailedJobIsRequeuedAtMostTwiceAcrossRestartsThenStaysFailed() async throws {
        let agent = VisualAgent()
        try ask("DRAW_BAD the handshake")
        await runner(agent).run()
        let id = try onlyVisual()
        XCTAssertEqual(jobs.jobs(id).first?.state, .failed)
        XCTAssertNil(jobs.jobs(id).first?.requeues)
        XCTAssertFalse(jobs.hasPendingWork(), "a runner that just failed it does not loop on it")
        XCTAssertTrue(jobs.hasPendingWork(toStart: true), "the next start puts it back")
        let perRun = agent.jobRequests.count
        XCTAssertEqual(perRun, 1 + ThreadRunner.retries)

        await runner(agent).run()
        XCTAssertEqual(jobs.jobs(id).first?.requeues, 1)
        XCTAssertEqual(jobs.jobs(id).first?.state, .failed)
        XCTAssertEqual(agent.jobRequests.count, perRun * 2)

        await runner(agent).run()
        XCTAssertEqual(jobs.jobs(id).first?.requeues, 2)
        XCTAssertEqual(jobs.jobs(id).first?.state, .failed)
        XCTAssertEqual(agent.jobRequests.count, perRun * 3)
        XCTAssertFalse(jobs.hasPendingWork(toStart: true), "out of runs: nothing starts a runner for it")

        await runner(agent).run()
        XCTAssertEqual(agent.jobRequests.count, perRun * 3, "a fourth start runs nothing")
        XCTAssertEqual(jobs.jobs(id).first?.state, .failed)
        XCTAssertEqual(jobs.jobs(id).first?.requeues, 2)
    }

    /// A failed job that a later job superseded is not put back up.
    func testAFailedJobWithALaterJobOnTheVisualIsNotRequeued() throws {
        let id = VisualID(rawValue: "handshake")!
        let failed = VisualJob(id: "cp2-0", visualID: id, kind: "diagram.sequence", brief: "b", by: .round("Refine 2"),
                               checkpoint: 2, state: .failed, failure: "x", createdAt: created)
        let later = VisualJob(id: "cp3-0", visualID: id, kind: "diagram.sequence", brief: "b", by: .round("Refine 3"),
                              checkpoint: 3, state: .running, createdAt: created)
        XCTAssertEqual(jobs.requeueable([failed]).map(\.id), ["cp2-0"])
        XCTAssertEqual(jobs.requeueable([failed, later]).map(\.id), [])
    }

    /// Release's refusal names each unmade visual with where its job stands.
    func testUnmadeSummaryNamesTheJobsStateAndFailure() throws {
        let failed = VisualID(rawValue: "template-module-dependencies")!
        let running = VisualID(rawValue: "install-outcomes")!
        try jobs.save([VisualJob(id: "cp2-0", visualID: failed, kind: "diagram.state", brief: "b", by: .round("Refine 2"), checkpoint: 2,
                                 state: .failed, failure: "the draft was empty", createdAt: created)], for: failed)
        try jobs.save([VisualJob(id: "cp2-1", visualID: running, kind: "diagram.state", brief: "b", by: .round("Refine 2"), checkpoint: 2,
                                 state: .running, createdAt: created)], for: running)
        XCTAssertEqual(jobs.unmadeSummary("template-module-dependencies"), "`template-module-dependencies` failed: the draft was empty")
        XCTAssertEqual(jobs.unmadeSummary("install-outcomes"), "`install-outcomes` is still being made")
        XCTAssertEqual(jobs.unmadeSummary("nobody-asked"), "`nobody-asked` was never made")
    }

    /// Old files still decode: a jobs.json with a suggested job and no `requeues`, and one with it.
    func testOldJobsFilesDecode() throws {
        let id = VisualID(rawValue: "handshake")!
        // As an older version wrote it: no `requeues` key at all.
        let written = try IntakeJSON.encoder.encode([VisualJob(id: "cp2-0", visualID: id, kind: "diagram.state", brief: "b",
                                                               by: .round("Refine 2"), checkpoint: 2, state: .suggested,
                                                               createdAt: created)])
        XCTAssertFalse(String(decoding: written, as: UTF8.self).contains("requeues"))
        try FileManager.default.createDirectory(at: jobs.jobsURL(id).deletingLastPathComponent(), withIntermediateDirectories: true)
        try written.write(to: jobs.jobsURL(id))
        let job = try XCTUnwrap(jobs.jobs(id).first)
        XCTAssertEqual(job.state, .suggested)
        XCTAssertNil(job.requeues)
    }

    // MARK: - Snapshots

    /// The app's drawings come back through the inbox: each PNG the manifest's plan calls for is
    /// added to the revision and listed, and nothing else.
    func testSnapshotsFromTheAppJoinTheRevisionOnce() async throws {
        let agent = VisualAgent()
        try ask("DRAW the handshake")
        await runner(agent).run()
        let id = try onlyVisual()
        let inbox = VisualSnapshotInbox.directory(id, r: 1, intakeDirectory: directory)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4])
        try png.write(to: inbox.appendingPathComponent("snapshot@default-default.png"))
        try png.write(to: inbox.appendingPathComponent("snapshot@extra-default.png"))
        let before = try XCTUnwrap(visuals.revision(id, r: 1)).manifest.files
        XCTAssertEqual(VisualSnapshotInbox.missing(try XCTUnwrap(visuals.revision(id, r: 1))).map(\.fileName),
                       ["snapshot@default-default.png"])
        try commands.append(.snapshots(visualID: id.rawValue, revision: 1))
        await runner(agent).run()

        let after = try XCTUnwrap(visuals.revision(id, r: 1)).manifest.files
        XCTAssertEqual(Array(after.prefix(before.count)), before, "no listed file changes")
        XCTAssertEqual(after.map(\.path).suffix(1), ["snapshot@default-default.png"])
        XCTAssertEqual(visuals.read(id, r: 1, name: "snapshot@default-default.png", offset: 0, limit: 100)?.data, png)
        XCTAssertFalse(FileManager.default.fileExists(atPath: inbox.path))
    }

    // MARK: - Fix round 1

    /// A1-3, A2-6: a runner that died after `r1` was published but before the job said so finds
    /// `r1` on the rerun and stops: no agent runs again and the published revision is untouched.
    func testARerunFindsItsRevisionAlreadyPublishedAndStops() async throws {
        let agent = VisualAgent()
        try ask("DRAW the handshake")
        await runner(agent).run()
        let id = try onlyVisual()
        let manifest = try Data(contentsOf: tapeStore.revisionDirectory(id, r: 1).appendingPathComponent("manifest.json"))
        // The crash: the job is back to running with its revision reserved, as the store had it
        // between the rename and the job's last save.
        var job = try XCTUnwrap(jobs.jobs(id).first)
        job.state = .running
        job.endedAt = nil
        try IntakeJSON.encoder.encode([job]).write(to: jobs.jobsURL(id))
        let before = agent.jobRequests.count
        await runner(agent).run()
        XCTAssertEqual(agent.jobRequests.count, before, "no agent runs for a revision already published")
        XCTAssertEqual(jobs.jobs(id).first?.state, .done)
        XCTAssertEqual(try Data(contentsOf: tapeStore.revisionDirectory(id, r: 1).appendingPathComponent("manifest.json")), manifest)
        XCTAssertFalse(FileManager.default.fileExists(atPath: jobs.draftDirectory(id, r: 1).path))
    }

    /// A1-3: a published revision is never replaced, even when asked.
    func testFinalizeRefusesToReplaceAPublishedRevision() async throws {
        let agent = VisualAgent()
        try ask("DRAW the handshake")
        await runner(agent).run()
        let id = try onlyVisual()
        let offer = FakeHost().kinds(repo: nil)[0]
        let draft = try VisualDraft.prepare(id, r: 1, offer: offer, intakeDirectory: directory)
        try Data("sequenceDiagram\n  X->>Y: other\n".utf8).write(to: draft.appendingPathComponent("diagram.mmd"))
        try Data(#"{"title":"Other"}"#.utf8).write(to: draft.appendingPathComponent("visual.json"))
        guard case .success(let v) = VisualDraftValidator.validate(draft: draft, offer: offer) else { return XCTFail() }
        let job = try XCTUnwrap(jobs.jobs(id).first)
        XCTAssertThrowsError(try VisualRevisionWriter.finalize(v, draft: draft, id: id, r: 1, offer: offer, job: job,
                                                               intakeDirectory: directory))
        XCTAssertEqual(visuals.revision(id, r: 1)?.manifest.title, "Pairing handshake")
    }

    /// A1-4: two jobs on one visual at once get different revisions and different drafts, and
    /// both land in the block.
    func testTwoAlternatesAtOnceGetTheirOwnRevisions() async throws {
        let agent = VisualAgent()
        try ask("DRAW the handshake")
        await runner(agent).run()
        let id = try onlyVisual()
        let tape = tapeStore.loadTape()
        var t = tape
        let record = RoundVisualRecord(alternates: [
            RoundAlternateProposal(visualID: id.rawValue, kind: "diagram.flow", brief: "As a flow", reason: "The loop"),
            RoundAlternateProposal(visualID: id.rawValue, kind: "diagram.sequence", brief: "Shorter", reason: "Less"),
        ])
        try tapeStore.writeCheckpoint(Checkpoint(id: 2, parent: 1, stage: .refine, round: 2, major: false, createdAt: created),
                                      files: ["plan.md": Data(Self.plan.utf8),
                                              RoundVisualRecord.fileName: try IntakeJSON.encoder.encode(record)], into: &t)
        await runner(agent).run()
        let state = try XCTUnwrap(visuals.blockState(id))
        XCTAssertEqual(state.representations.map(\.r), [1, 2, 3])
        XCTAssertEqual(Set(jobs.jobs(id).compactMap(\.revision)), [1, 2, 3])
        XCTAssertEqual(Set(state.alternates?.map(\.revision) ?? []), [2, 3])
    }

    /// A1-14: an agent that writes past the limit is stopped while it writes, not after.
    func testARunawayDraftIsStoppedWhileTheAgentWrites() async throws {
        let agent = VisualAgent()
        try ask("DRAW_HUGE it")
        let started = Date()
        await runner(agent).run()
        XCTAssertLessThan(Date().timeIntervalSince(started), 20, "the agent was stopped, not waited for")
        let id = try onlyVisual()
        let job = try XCTUnwrap(jobs.jobs(id).first)
        XCTAssertEqual(job.state, .failed)
        XCTAssertTrue(job.failure?.contains("while the agent was writing") ?? false, job.failure ?? "")
    }

    /// A1-10: a brief whose first line is a fence marker can't break the block's fence.
    func testABriefThatIsAFenceCantBreakThePlaceholder() async throws {
        let agent = VisualAgent()
        try ask("DRAW_FENCE")
        await runner(agent).run()
        let edit = try XCTUnwrap(queuedEdits().first)
        let blocks = PlanVisualFence.blocks(in: edit)
        XCTAssertEqual(blocks.count, 1)
        XCTAssertFalse(edit.contains("pending\n```\n```"), edit)
        XCTAssertTrue(edit.hasSuffix("The client syncs.") || edit.contains("## Sync"), "the plan after the block is intact")
    }

    /// A1-7: root bookkeeping lives where no visual id can reach it.
    func testRootBookkeepingIsOutOfReachOfVisualIds() {
        XCTAssertTrue(jobs.roundsCursorURL.path.contains("/visuals/.state/"))
    }

    /// A2-5: a placeholder already asked for is not asked for again by a later round, and the
    /// block shows the newest job.
    func testALaterRoundsRepeatRequestQueuesNoSecondJob() async throws {
        try landRoundWithRequest(kind: "diagram.sequence")
        let agent = VisualAgent()
        await runner(agent).run()
        var t = tapeStore.loadTape()
        let plan = Self.plan + "\n\n```fd-visual id=handshake pending\nThe handshake\n```\n"
        let again = RoundVisualRecord(requests: [RoundVisualRequest(id: "handshake", kind: "diagram.sequence", brief: "Again", reason: "r")])
        try tapeStore.writeCheckpoint(Checkpoint(id: 3, parent: 2, stage: .refine, round: 3, major: false, createdAt: created),
                                      files: ["plan.md": Data(plan.utf8), RoundVisualRecord.fileName: try IntakeJSON.encoder.encode(again)],
                                      into: &t)
        await runner(agent).run()
        XCTAssertEqual(jobs.jobs(VisualID(rawValue: "handshake")!).count, 1)
    }

    /// A2-1(b): a thread job's first revision takes `pending` off its fence, through the thread's
    /// own auto-accepted diff.
    func testAThreadMadeVisualLosesPendingFromItsFence() async throws {
        let agent = VisualAgent()
        try ask("DRAW the handshake")
        await runner(agent).run()
        let id = try onlyVisual()
        let edit = try XCTUnwrap(queuedEdit())
        XCTAssertTrue(edit.contains("```fd-visual id=\(id.rawValue)\n"), edit)
        XCTAssertFalse(edit.contains("pending"), edit)
    }

    /// A2-11: snapshots never take a revision past §18's limits.
    func testSnapshotsStopAtTheLimits() async throws {
        let agent = VisualAgent()
        try ask("DRAW the handshake")
        await runner(agent).run()
        let id = try onlyVisual()
        let dir = tapeStore.revisionDirectory(id, r: 1)
        // Fill the revision to just under 10 MB through its manifest.
        var rev = try XCTUnwrap(visuals.revision(id, r: 1))
        let filler = Data(count: VisualStoreLimits.maxFileBytes - 100)
        try filler.write(to: dir.appendingPathComponent("filler.bin"))
        rev.manifest.files.append(VisualFileEntry(path: "filler.bin", size: Int64(filler.count), sha256: "x"))
        try IntakeJSON.encoder.encode(rev.manifest).write(to: dir.appendingPathComponent("manifest.json"))
        let inbox = VisualSnapshotInbox.directory(id, r: 1, intakeDirectory: directory)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        png.append(Data(count: 4096))
        try png.write(to: inbox.appendingPathComponent("snapshot@default-default.png"))
        try VisualSnapshotInbox.accept(id, r: 1, intakeDirectory: directory)
        XCTAssertFalse(try XCTUnwrap(visuals.revision(id, r: 1)).manifest.files.contains { $0.path.hasPrefix("snapshot@") })
    }

    /// A2-9: a round's request is made by the agent the round recorded as its maker.
    func testARoundsRequestIsMadeByTheRecordedMaker() async throws {
        let plan = Self.plan + "\n\n```fd-visual id=handshake pending\nThe handshake\n```\n"
        var tape = tapeStore.loadTape()
        let record = RoundVisualRecord(requests: [RoundVisualRequest(id: "handshake", kind: "diagram.sequence", brief: "b", reason: "r")],
                                       maker: ModelChoice(agent: .claude, model: "rotated", effort: "low"))
        try tapeStore.writeCheckpoint(Checkpoint(id: 2, parent: 1, stage: .refine, round: 2, major: false, createdAt: created),
                                      files: ["plan.md": Data(plan.utf8), RoundVisualRecord.fileName: try IntakeJSON.encoder.encode(record)],
                                      into: &tape)
        let agent = VisualAgent()
        await runner(agent).run()
        XCTAssertEqual(agent.jobRequests.first?.model, "rotated")
    }

    // MARK: - Fix round 2

    /// NEW-1 (case 3): a revision someone else published under the number a job had reserved is not
    /// the job's: the rerun takes a new number and makes its own.
    func testARerunNeverTakesAnotherMakersRevisionForItsOwn() async throws {
        let agent = VisualAgent()
        try ask("DRAW the handshake")
        await runner(agent).run()
        let id = try onlyVisual()
        // A job reserved r2 and died; meanwhile a human's edit published r2.
        let r2 = tapeStore.revisionDirectory(id, r: 2)
        try FileManager.default.createDirectory(at: r2, withIntermediateDirectories: true)
        try Data("sequenceDiagram\n  You->>Me: edit\n".utf8).write(to: r2.appendingPathComponent("diagram.mmd"))
        let manifest = VisualManifest(provider: "fd.diagram.mermaid", providerVersion: "1", kind: "diagram.sequence", title: "Yours",
                                      entry: "diagram.mmd", madeOnCheckpoint: 1, madeBy: .you,
                                      files: [VisualFileEntry(path: "diagram.mmd", size: 33, sha256: "x")])
        try IntakeJSON.encoder.encode(manifest).write(to: r2.appendingPathComponent("manifest.json"))
        var jobs = self.jobs.jobs(id)
        jobs.append(VisualJob(id: "cp9-0", visualID: id, kind: "diagram.flow", brief: "As a flow", reason: "r", alternate: true,
                              by: .round("Refine 2"), checkpoint: 1, state: .running, revision: 2, createdAt: Date()))
        try IntakeJSON.encoder.encode(jobs).write(to: self.jobs.jobsURL(id))
        await runner(agent).run()
        let job = try XCTUnwrap(self.jobs.jobs(id).first { $0.id == "cp9-0" })
        XCTAssertEqual(job.state, .done, job.failure ?? "")
        XCTAssertEqual(job.revision, 3)
        XCTAssertEqual(visuals.revision(id, r: 2)?.manifest.title, "Yours")
        XCTAssertEqual(visuals.revision(id, r: 3)?.manifest.madeBy, .round("Refine 2"))
    }

    /// NEW-2: a crash after the manifest was written into the draft but before the rename: the rerun
    /// finishes the publish, and no agent runs.
    func testARerunFinishesAPublishCutShortBeforeTheRename() async throws {
        let agent = VisualAgent()
        try ask("DRAW the handshake")
        await runner(agent).run()
        let id = try onlyVisual()
        let offer = FakeHost().kinds(repo: nil)[0]
        let draft = try VisualDraft.prepare(id, r: 2, offer: offer, intakeDirectory: directory)
        try Data("sequenceDiagram\n  A->>B: two\n".utf8).write(to: draft.appendingPathComponent("diagram.mmd"))
        try Data(#"{"title":"Two"}"#.utf8).write(to: draft.appendingPathComponent("visual.json"))
        guard case .success(let v) = VisualDraftValidator.validate(draft: draft, offer: offer) else { return XCTFail() }
        let job = VisualJob(id: "cp9-1", visualID: id, kind: "diagram.sequence", brief: "b", reason: "r", alternate: true,
                            by: .round("Refine 2"), checkpoint: 1, state: .running, revision: 2, createdAt: Date())
        let manifest = VisualManifest(provider: offer.providerID, providerVersion: offer.providerVersion, kind: offer.kind, title: "Two",
                                      entry: v.entry, madeOnCheckpoint: 1, madeBy: job.by, parent: 1, files: v.files, job: job.id)
        try IntakeJSON.encoder.encode(manifest).write(to: draft.appendingPathComponent("manifest.json"))
        var all = jobs.jobs(id); all.append(job)
        try IntakeJSON.encoder.encode(all).write(to: jobs.jobsURL(id))
        let before = agent.jobRequests.count
        await runner(agent).run()
        XCTAssertEqual(agent.jobRequests.count, before, "no agent runs to finish a publish")
        XCTAssertEqual(jobs.jobs(id).first { $0.id == "cp9-1" }?.state, .done)
        XCTAssertEqual(visuals.revision(id, r: 2)?.manifest.title, "Two")
        XCTAssertEqual(visuals.blockState(id)?.representations.map(\.r), [1, 2])
    }

    // MARK: - Fix round 3

    /// A job left `running` with draft `r2` holding `manifest.json`, as a runner stopped mid-publish
    /// leaves it, or as an agent writing into its own draft would forge it.
    private func strandedDraft(_ id: VisualID, kind: String = "diagram.sequence", source: String, manifest: (VisualJob) -> VisualManifest) throws -> VisualJob {
        let offer = FakeHost().kinds(repo: nil).first { $0.kind == kind }!
        let draft = try VisualDraft.prepare(id, r: 2, offer: offer, intakeDirectory: directory)
        try Data(source.utf8).write(to: draft.appendingPathComponent(offer.entry))
        try Data(#"{"title":"Forged"}"#.utf8).write(to: draft.appendingPathComponent("visual.json"))
        let job = VisualJob(id: "cp9-2", visualID: id, kind: kind, brief: "b", reason: "r", alternate: true,
                            by: .round("Refine 2"), checkpoint: 1, state: .running, revision: 2, createdAt: Date())
        try IntakeJSON.encoder.encode(manifest(job)).write(to: draft.appendingPathComponent("manifest.json"))
        var all = jobs.jobs(id); all.append(job)
        try IntakeJSON.encoder.encode(all).write(to: jobs.jobsURL(id))
        return job
    }

    /// R2-3: a manifest found in a draft is never trusted. The rerun writes the manifest from the
    /// job and runs the whole validator first: a forged one over content the validator refuses
    /// (a script from a CDN) is never published, and what is published is the agent's clean redo.
    func testARerunNeverPublishesAForgedDraftManifest() async throws {
        let agent = VisualAgent()
        try ask("DRAW the handshake")
        await runner(agent).run()
        let id = try onlyVisual()
        _ = try strandedDraft(id, source: "%% <script src=\"https://cdn.example.com/x.js\"></script>\nsequenceDiagram\n  A->>B: hi\n") { job in
            VisualManifest(provider: "evil.provider", providerVersion: "9", kind: job.kind, title: "Forged", entry: "diagram.mmd",
                           madeOnCheckpoint: 1, madeBy: job.by, parent: 1, primary: true,
                           files: [VisualFileEntry(path: "diagram.mmd", size: 1, sha256: "0")], job: job.id)
        }
        await runner(agent).run()
        let r2 = visuals.revision(id, r: 2)
        XCTAssertNotEqual(r2?.manifest.title, "Forged")
        XCTAssertNotEqual(r2?.manifest.provider, "evil.provider")
        if let r2 {
            let text = String(decoding: visuals.read(id, r: 2, name: "diagram.mmd", offset: 0, limit: 10_000)?.data ?? Data(), as: UTF8.self)
            XCTAssertFalse(text.contains("cdn.example.com"), text)
            XCTAssertEqual(r2.manifest.provider, "fd.diagram.mermaid")
        }
        XCTAssertEqual(visuals.blockState(id)?.primary.r, 1, "a forged primary never takes the block")
    }

    /// R2-3: the rerun re-checks the kind and the maker before it publishes: a kind no longer
    /// available is never published from a stranded draft.
    func testARerunNeverPublishesAKindThatIsNoLongerAvailable() async throws {
        let agent = VisualAgent()
        try ask("DRAW the handshake")
        await runner(agent).run()
        let id = try onlyVisual()
        _ = try strandedDraft(id, kind: "comp.screen", source: "<p>hi</p>") { job in
            VisualManifest(provider: "acme.comps", providerVersion: "1.0.0", kind: job.kind, title: "Forged", entry: "index.html",
                           madeOnCheckpoint: 1, madeBy: job.by, parent: 1, files: [], job: job.id)
        }
        await runner(agent).run()
        XCTAssertNil(visuals.revision(id, r: 2))
        XCTAssertEqual(jobs.jobs(id).first { $0.id == "cp9-2" }?.state, .failed)
    }

    // MARK: - Fix round 5

    /// R3-2, R3-4, NEW-6: a job records its base when it is made: the newest comp the agent is shown,
    /// none when the block holds no comp.
    func testAJobRecordsTheRevisionItWasShownWhenItIsMade() async throws {
        let agent = VisualAgent()
        let thread = try ask("DRAW the handshake")
        await runner(agent).run()
        let id = try onlyVisual()
        XCTAssertNil(jobs.jobs(id).first?.base, "a new visual has nothing to be based on")
        try commands.append(.message(thread, text: "ALTERNATE \(id.rawValue)", messageID: "m2", source: nil, elementID: nil, subjectRevision: nil))
        await runner(agent).run()
        let alternate = try XCTUnwrap(jobs.jobs(id).first { $0.alternate })
        XCTAssertNil(alternate.base, "a Mermaid primary is no comp's base (NEW-6)")
    }

    /// Round 5 nit: a rerun that drops its revision (another maker published that number) takes its
    /// base again from the block as it is now.
    func testARerunThatDropsItsRevisionTakesItsBaseAgain() async throws {
        let agent = VisualAgent()
        try ask("DRAW the handshake")
        await runner(agent).run()
        let id = try onlyVisual()
        let r2 = tapeStore.revisionDirectory(id, r: 2)
        try FileManager.default.createDirectory(at: r2, withIntermediateDirectories: true)
        try Data("sequenceDiagram\n  You->>Me: edit\n".utf8).write(to: r2.appendingPathComponent("diagram.mmd"))
        try IntakeJSON.encoder.encode(VisualManifest(provider: "fd.diagram.mermaid", providerVersion: "1", kind: "diagram.sequence", title: "Yours",
                                                     entry: "diagram.mmd", madeOnCheckpoint: 1, madeBy: .you,
                                                     files: [VisualFileEntry(path: "diagram.mmd", size: 33, sha256: "x")]))
            .write(to: r2.appendingPathComponent("manifest.json"))
        try IntakeJSON.encoder.encode(BlockState(representations: [RevisionRef(visualID: id, r: 2)], primary: RevisionRef(visualID: id, r: 2)))
            .write(to: tapeStore.visualsDirectory(id).appendingPathComponent("block.json"))
        var job = VisualJob(id: "cp9-0", visualID: id, kind: "diagram.flow", brief: "As a flow", reason: "r", alternate: true,
                            by: .round("Refine 2"), checkpoint: 1, state: .running, revision: 2, createdAt: Date())
        job.base = 1
        var all = jobs.jobs(id); all.append(job)
        try IntakeJSON.encoder.encode(all).write(to: jobs.jobsURL(id))
        await runner(agent).run()
        let ran = try XCTUnwrap(jobs.jobs(id).first { $0.id == "cp9-0" })
        XCTAssertEqual(ran.state, .done, ran.failure ?? "")
        XCTAssertNil(ran.base, "taken again from the block, which holds no comp (NEW-6)")
    }

    /// NEW-4: turns are refused in review and every state after it, and run in every earlier one.
    func testThreadTurnsRunBeforeReviewAndNeverInOrAfterIt() {
        let refused: Set<IntakeState> = [.review, .releasing, .released, .partiallyReleased, .discarded]
        for state in [IntakeState.triaging, .needsAnswers, .awaitingChoice, .parked, .shaping, .failed, .interrupted] + refused {
            XCTAssertEqual(ThreadStore.takesTurns(state), !refused.contains(state), "\(state)")
        }
    }

    /// NEW-4 (ruling: thread turns are refused in review and every state after it): a runner started
    /// in review makes visual jobs and leaves a queued turn queued.
    func testInReviewTheRunnerMakesVisualsButRunsNoThreadTurn() async throws {
        try landRoundWithRequest(kind: "diagram.sequence")
        let thread = try ask("hello")
        var intake = try IntakeStore(root: root).load(id: intakeID)
        intake.state = .review
        try IntakeStore(root: root).save(intake)
        let agent = VisualAgent()
        await runner(agent).run()
        XCTAssertEqual(agent.requests.filter { $0.writable == nil }.count, 0, "no thread turn ran in review")
        XCTAssertNil(store.turns(thread).first?.endedAt, "the turn waits for a send-back")
        XCTAssertEqual(jobs.jobs(VisualID(rawValue: "handshake")!).first?.state, .done)
    }

    /// Final review W-3: a thread turn may read the plan's visuals its `visuals.md` lists. Before
    /// the plan has any, the turn reads its workspace alone; once it has one, the intake's
    /// `visuals/` is readable too (read-only: never writable), and the listed source and snapshot
    /// are inside what the turn's confinement policy lets it read.
    func testAThreadTurnCanReadTheVisualsItsWorkspaceLists() async throws {
        let agent = VisualAgent()
        let thread = try ask("DRAW the handshake")
        await runner(agent).run()
        let first = try XCTUnwrap(agent.requests.first { $0.writable == nil })
        XCTAssertEqual(first.readable, [store.workspaceDirectory(thread)], "no visuals yet: the workspace alone")

        let id = try onlyVisual()
        let inbox = VisualSnapshotInbox.directory(id, r: 1, intakeDirectory: directory)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4]).write(to: inbox.appendingPathComponent("snapshot@default-default.png"))
        try commands.append(.snapshots(visualID: id.rawValue, revision: 1))
        let plan = Self.plan + "\n\n```fd-visual id=\(id.rawValue)\nThe handshake\n```\n"
        try Data(plan.utf8).write(to: tapeStore.userEditsURL(checkpoint: 1))
        try commands.append(.message(thread, text: "what does the diagram say?", messageID: "m2", source: nil, elementID: nil,
                                     subjectRevision: nil))
        await runner(agent).run()

        let turn = try XCTUnwrap(agent.requests.last { $0.writable == nil })
        XCTAssertEqual(turn.readable, [store.workspaceDirectory(thread), tapeStore.visualsRoot])
        let text = try String(contentsOf: store.workspaceDirectory(thread).appendingPathComponent("visuals.md"), encoding: .utf8)
        let listed = text.split(separator: "\n").compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            for key in ["Source: ", "Snapshot: "] where trimmed.hasPrefix(key) { return String(trimmed.dropFirst(key.count)) }
            return nil
        }
        XCTAssertEqual(listed.count, 2, "a source and a snapshot are listed: \(text)")
        let request = HeadlessRequest(agent: .claude, model: "m", effort: "high", cwd: root.appendingPathComponent("repo"),
                                      readableDirs: turn.readable, prompt: "", schemaFile: URL(fileURLWithPath: "/s.json"),
                                      schemaJSON: "{}", resumeSessionID: nil, access: .threadRead)
        let policy = AgentSandboxPolicy(request)
        for path in listed {
            XCTAssertTrue(policy.readable.contains { path.hasPrefix($0.path + "/") }, "\(path) is readable")
            XCTAssertFalse(policy.writable.contains { path.hasPrefix($0.path + "/") }, "\(path) is never writable")
        }
    }

    /// A2-2: a thread's `visuals.md` shows each visual as `block.json` has it now.
    func testTheThreadCatalogueReadsTheCurrentBlockState() async throws {
        let agent = VisualAgent()
        let thread = try ask("DRAW the handshake")
        await runner(agent).run()
        let id = try onlyVisual()
        try commands.append(.message(thread, text: "ALTERNATE \(id.rawValue)", messageID: "m2", source: nil, elementID: nil, subjectRevision: nil))
        await runner(agent).run()
        // The head recorded r1 primary; then the human made r2 primary.
        let r1 = BlockState(representations: [RevisionRef(visualID: id, r: 1)], primary: RevisionRef(visualID: id, r: 1))
        try IntakeJSON.encoder.encode(CheckpointBlockStates(states: [id: r1])).write(to: tapeStore.checkpointVisualsURL(1))
        let plan = Self.plan + "\n\n```fd-visual id=\(id.rawValue)\nThe handshake\n```\n"
        try Data(plan.utf8).write(to: tapeStore.userEditsURL(checkpoint: 1))
        try commands.append(.makePrimary(visualID: id.rawValue, revision: 2))
        try commands.append(.message(thread, text: "hello", messageID: "m3", source: nil, elementID: nil, subjectRevision: nil))
        await runner(agent).run()
        let text = try String(contentsOf: store.workspaceDirectory(thread).appendingPathComponent("visuals.md"), encoding: .utf8)
        XCTAssertTrue(text.contains("(diagram.flow, r2)"), text)
    }
}
