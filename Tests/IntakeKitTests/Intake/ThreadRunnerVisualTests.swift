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
            let bad = word == "DRAW_BAD" || (word == "DRAW_BAD_ONCE" && attempt == 1)
            let source = bad ? "%% <script src=\"https://cdn.example.com/x.js\"></script>\nsequenceDiagram\n  A->>B: hi\n"
                : "sequenceDiagram\n  Phone->>Mac: pair\n  Mac->>hostd: register\n"
            try Data(source.utf8).write(to: draft.appendingPathComponent("diagram.mmd"))
            try Data(#"{"title":"Pairing handshake","caption":"Phone, Mac and hostd","states":[]}"#.utf8)
                .write(to: draft.appendingPathComponent("visual.json"))
            return .answered(ThreadAnswer(reply: "Written."), sessionID: session)
        }
        let human = r.prompt.components(separatedBy: "The human says:").last ?? r.prompt
        let word = ["DRAW_BAD_ONCE", "DRAW_BAD", "DRAW_GEN", "DRAW", "ALTERNATE", "FILL"].first { human.contains($0) }
        lock.withLock { mode[r.thread] = word }
        let after = { (key: String) in
            human.components(separatedBy: key + " ").last?.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        }
        let actions: [ThreadAction]
        switch word {
        case "DRAW", "DRAW_BAD", "DRAW_BAD_ONCE":
            actions = [.makeVisual(VisualAsk(kind: "diagram.sequence", brief: "The pairing handshake between phone, Mac and hostd"))]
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

    func generate(_ offer: VisualKindOffer, draft: URL, intake: UUID, visualID: VisualID, revision: Int) async -> VisualGenerateOutcome {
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

    private func queuedEdit() -> String? {
        tapeStore.commands(after: 0).compactMap { if case .applyThreadDiff(_, _, _, let md) = $0.command { md } else { nil } }.last
    }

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

        let edit = try XCTUnwrap(queuedEdit(), "the block reached the plan as an accepted thread edit")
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

    /// Approved in triage: made at once, on the integrator, in a fresh session.
    func testARoundsRequestForAnApprovedKindIsMadeAtOnce() async throws {
        var intake = try IntakeStore(root: root).load(id: intakeID)
        let offer = StructuredQuestion(id: VisualOffer.questionID, text: "Make these visuals?", kind: .multi,
                                       options: [.init(id: "diagram.sequence", label: "Pairing sequence")], allowOther: true)
        intake.exchanges = [TriageExchange(questions: ["Make these visuals?"], answers: ["Pairing sequence"], structured: [offer],
                                           structuredAnswers: [StructuredAnswer(questionID: offer.id, selected: ["diagram.sequence"])])]
        try IntakeStore(root: root).save(intake)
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

    /// Not approved: a suggestion with its cost, and nothing runs until Make it; then the kind is
    /// approved for the intake.
    func testARoundsRequestForAnUnapprovedKindWaitsAsASuggestionUntilMakeIt() async throws {
        try landRoundWithRequest(kind: "diagram.sequence")
        let agent = VisualAgent()
        await runner(agent).run()

        let id = VisualID(rawValue: "handshake")!
        let suggested = try XCTUnwrap(jobs.jobs(id).first)
        XCTAssertEqual(suggested.state, .suggested)
        XCTAssertEqual(suggested.cost, StructuredQuestion.Cost(seconds: 20, tokens: 6000))
        XCTAssertTrue(agent.requests.isEmpty, "nothing is spent on a suggestion")
        XCTAssertFalse(jobs.hasPendingWork())

        try commands.append(.makeSuggested(visualID: id.rawValue, job: suggested.id))
        await runner(agent).run()
        XCTAssertEqual(jobs.jobs(id).first?.state, .done)
        XCTAssertEqual(jobs.approvedKinds(), ["diagram.sequence"])
        XCTAssertNotNil(visuals.revision(id, r: 1))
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
}
