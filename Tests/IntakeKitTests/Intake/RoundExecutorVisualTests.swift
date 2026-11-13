import XCTest
import IntakeKit

/// Rounds and visuals (spec §11, D16, wave 2): an integrator's `visualRequest` and alternates are
/// recorded in the checkpoint, the ones that break the rule are refused with their reason, a
/// deleted block refuses the plan, and reviewers read each visual's source (and its snapshot
/// only when their adapter can open images).
extension RoundExecutorTests {
    private static let kinds: [VisualKindOffer] = [
        VisualKindOffer(kind: "diagram.sequence", providerID: "fd.diagram.mermaid", summary: "Message order", output: "mermaid",
                        entry: "diagram.mmd", costSeconds: 20, costTokens: 6000)]

    private func visualExecutor(_ runner: CommandRunner) -> RoundExecutor {
        RoundExecutor(runner: runner, graphReader: GraphReader(runner: runner, environment: [:]), userHome: home, sandbox: .disabled,
                      visualKinds: { _ in Self.kinds })
    }

    private func schema(_ call: ScriptedHarnessRunner.Call) -> String {
        guard let i = call.arguments.firstIndex(of: "--json-schema") else { return "" }
        return call.arguments[i + 1]
    }

    /// The draft with a made visual in it: its block state and revision on disk.
    private func tapeWithVisual() throws -> Tape {
        var tape = Tape()
        let plan = draftPlan + "\n```fd-visual id=flow\nThe flow\n```\n"
        try seed(&tape, .draft, files: ["drafts/0.md": plan, "drafts/1.md": "# Other"])
        try VisualDiskFixture.install(store, id: "flow", kind: "diagram.flow", sizes: ["default"])
        return tape
    }

    func testAnIntegratorsVisualRequestIsRecordedAndTheRuleBreakersRefused() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            guard call.role == "integrator" else { return ok(call, "syn", self.review(1)) }
            let plan = call.cwd.appendingPathComponent("plan.md")
            let before = (try? String(contentsOf: plan, encoding: .utf8)) ?? ""
            try! (before + "\n```fd-visual id=handshake pending\nThe pairing handshake\n```\n").write(to: plan, atomically: true, encoding: .utf8)
            return ok(call, "int", json(IntegrateOutput(
                agree: 1, somewhat: 0, disagree: 0, notes: "added a diagram",
                visualRequests: [RoundVisualRequest(id: "handshake", kind: "diagram.sequence", brief: "Phone, Mac, hostd", reason: "Order matters"),
                                 RoundVisualRequest(id: "nowhere", kind: "diagram.sequence", brief: "b", reason: "r"),
                                 RoundVisualRequest(id: "flow", kind: "diagram.sequence", brief: "b", reason: "replace it")],
                alternates: [RoundAlternateProposal(visualID: "flow", kind: "diagram.sequence", brief: "As a sequence", reason: "Who calls whom"),
                             RoundAlternateProposal(visualID: "ghost", kind: "diagram.sequence", brief: "b", reason: "r")])))
        }
        let (cp, files) = try checkpoint(try await visualExecutor(runner).run(PlannedRound(stage: .synthesis, round: 0, major: true),
                                                                              inputs(config(), tape: try tapeWithVisual())))
        let record = try IntakeJSON.decoder.decode(RoundVisualRecord.self, from: try XCTUnwrap(files[RoundVisualRecord.fileName]))
        XCTAssertEqual(record.requests.map(\.id), ["handshake"])
        XCTAssertEqual(record.alternates.map(\.visualID), ["flow"])
        XCTAssertEqual(record.refused, [
            "visual request nowhere: the plan has no ```fd-visual id=nowhere pending``` placeholder for it.",
            "visual request flow: that visual already exists; a round can't replace it. Propose an alternate instead.",
            "alternate for ghost: no such visual has been made yet.",
        ])
        XCTAssertEqual(record.sourceOnly, ["Codex synthesizer"], "codex can't open images headless")
        XCTAssertTrue(cp.record.note?.contains("Visual refused: visual request nowhere") ?? false, cp.record.note ?? "")

        let integrator = try XCTUnwrap(runner.calls("integrator").first)
        XCTAssertTrue(integrator.prompt.contains("- `diagram.sequence` — Message order (about 20 s and 6000 tokens)"), integrator.prompt)
        XCTAssertTrue(integrator.prompt.contains("Never remove or rename an existing ```fd-visual``` block"))
        XCTAssertTrue(schema(integrator).contains(#""visualRequests""#), "the visual schema")
        let synth = try XCTUnwrap(runner.calls("synthesizer").first)
        XCTAssertTrue(synth.prompt.contains("Source: \(store.revisionDirectory(VisualID(rawValue: "flow")!, r: 1).path)/diagram.mmd"), synth.prompt)
        XCTAssertFalse(synth.prompt.contains("Snapshot (open it"), "codex gets source only")
        XCTAssertTrue(synth.prompt.contains("You are given each visual's source, not its picture."))
    }

    /// A claude reviewer is pointed at the snapshot, and an issue on a visual decodes.
    func testAClaudeReviewerSeesTheSnapshotAndCanAimAnIssueAtAVisual() async throws {
        var tape = try tapeWithVisual()
        try seed(&tape, .synthesis, files: ["plan.md": draftPlan + "\n```fd-visual id=flow\nThe flow\n```\n"])
        let runner = ScriptedHarnessRunner { [unowned self] call in
            guard call.role == "integrator" else {
                return ok(call, "rev", json(ReviewOutput(changes: [ProposedChange(section: "## Scope", rationale: "The retry edge is missing",
                                                                                   edit: "add a retry edge", visual: VisualIssueTarget(visualID: "flow", target: "check"))],
                                                         summary: "one")))
            }
            return self.editingIntegrator(call)
        }
        let (_, files) = try checkpoint(try await visualExecutor(runner).run(PlannedRound(stage: .refine, round: 1, major: false),
                                                                             inputs(config(), tape: tape)))
        let reviewer = try XCTUnwrap(runner.calls("reviewer").first)
        XCTAssertTrue(reviewer.prompt.contains("Snapshot (open it to see the picture): \(store.revisionDirectory(VisualID(rawValue: "flow")!, r: 1).path)/snapshot@default-default.png"),
                      reviewer.prompt)
        XCTAssertTrue(schema(reviewer).contains(#""visual""#))
        let changes = try IntakeJSON.decoder.decode([ProposedChange].self, from: try XCTUnwrap(files["changes.json"]))
        XCTAssertEqual(changes.first?.visual, VisualIssueTarget(visualID: "flow", target: "check"))
        XCTAssertNil(files[RoundVisualRecord.fileName], "nothing asked, nothing refused, a claude reviewer: no record")
    }

    /// D16: an integrator that deletes a visual block is refused, and nothing lands.
    func testARoundThatDeletesAVisualBlockIsRefused() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            guard call.role == "integrator" else { return ok(call, "syn", self.review(1)) }
            let plan = call.cwd.appendingPathComponent("plan.md")
            try! self.draftPlan.write(to: plan, atomically: true, encoding: .utf8)
            return ok(call, "int", json(IntegrateOutput(agree: 1, somewhat: 0, disagree: 0, notes: "tidied")))
        }
        let (d, rec) = try paused(try await visualExecutor(runner).run(PlannedRound(stage: .synthesis, round: 0, major: true),
                                                                       inputs(config(), tape: try tapeWithVisual())))
        XCTAssertEqual(d.detail, "the integrator removed the visual block flow; a round may not delete a visual")
        XCTAssertEqual(rec.slots.last?.status, .failed)
    }

    /// No visuals and no providers: the round's prompts and schemas are exactly what they were.
    func testARoundWithNoVisualsIsUnchanged() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "synthesizer" ? ok(call, "syn", self.review(1)) : self.editingIntegrator(call)
        }
        let (_, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .synthesis, round: 0, major: true),
                                                                       inputs(config(), tape: try synthesisTape())))
        XCTAssertNil(files[RoundVisualRecord.fileName])
        let integrator = try XCTUnwrap(runner.calls("integrator").first)
        XCTAssertEqual(schema(integrator), RoundSchemas.integrate)
        XCTAssertFalse(integrator.prompt.contains("Visuals."))
    }

    /// The visual schemas are strict: every object closes `additionalProperties` and requires
    /// every property it declares.
    func testTheVisualRoundSchemasAreStrict() throws {
        for text in [RoundSchemas.reviewVisual, RoundSchemas.integrateSchema(clustered: false, visuals: true),
                     RoundSchemas.integrateSchema(clustered: true, visuals: true)] {
            let schema = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], text)
            func check(_ node: Any) {
                if let list = node as? [Any] { list.forEach(check); return }
                guard let obj = node as? [String: Any] else { return }
                if let props = obj["properties"] as? [String: Any] {
                    XCTAssertEqual(obj["additionalProperties"] as? Bool, false)
                    XCTAssertEqual(Set(obj["required"] as? [String] ?? []), Set(props.keys))
                }
                obj.values.forEach(check)
            }
            check(schema)
        }
        XCTAssertEqual(RoundSchemas.integrateSchema(clustered: true, visuals: false), RoundSchemas.integrateClustered)
    }

    // MARK: - Fix round 1

    /// A2-1: encode cites a visual a thread made (its fence no longer pending) and one a round
    /// made (its fence still pending), and both are in its catalogue.
    func testEncodeCitesAThreadMadeAndARoundMadeVisual() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            ok(call, "enc", self.changeSetReply(pre: self.existingPre, extra: [
                .createBead(NewBead(tempId: "t1", title: "A", description: "d", visualRefs: [VisualRef(visualID: "thread-made")])),
                .createBead(NewBead(tempId: "t2", title: "B", description: "d", visualRefs: [VisualRef(visualID: "round-made")])),
            ]))
        }
        let tape = try refineTape()
        try writeUserEdits(draftPlan + "\n```fd-visual id=thread-made\nT\n```\n\n```fd-visual id=round-made pending\nR\n```\n",
                           checkpoint: 2)
        try VisualDiskFixture.install(store, id: "thread-made")
        try VisualDiskFixture.install(store, id: "round-made")
        let (cp, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .encode, round: 0, major: true),
                                                                        inputs(config(), tape: tape)))
        XCTAssertFalse(cp.record.note?.contains("no longer cites") ?? false, cp.record.note ?? "")
        let encoder = try XCTUnwrap(runner.calls("encoder").first)
        XCTAssertTrue(encoder.prompt.contains("`round-made`"), encoder.prompt)
        let cs = try ChangeSet.decode(try XCTUnwrap(files["changeset.json"]))
        let cited = cs.ops.compactMap { op -> String? in if case .createBead(let b) = op { b.visualRefs?.first?.visualID } else { nil } }
        XCTAssertEqual(cited, ["thread-made", "round-made"])
    }

    /// A2-2: a round reads the visual as `block.json` has it now, not as the head checkpoint
    /// recorded it: a Make primary after the checkpoint is what the reviewer sees.
    func testARoundReadsTheCurrentBlockStateNotTheHeadsRecord() async throws {
        var tape = try tapeWithVisual()
        try seed(&tape, .synthesis, files: ["plan.md": draftPlan + "\n```fd-visual id=flow\nThe flow\n```\n"])
        let id = VisualID(rawValue: "flow")!
        try VisualDiskFixture.install(store, id: "flow", r: 2, kind: "diagram.sequence", sizes: ["default"], blockState: false)
        // The head recorded r1; then the human made r2 primary.
        let recorded = CheckpointBlockStates(states: [id: BlockState(representations: [RevisionRef(visualID: id, r: 1)],
                                                                     primary: RevisionRef(visualID: id, r: 1))])
        try IntakeJSON.encoder.encode(recorded).write(to: store.checkpointVisualsURL(2))
        let now = BlockState(representations: [RevisionRef(visualID: id, r: 1), RevisionRef(visualID: id, r: 2)],
                             primary: RevisionRef(visualID: id, r: 2))
        try IntakeJSON.encoder.encode(now).write(to: store.visualsDirectory(id).appendingPathComponent("block.json"))
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "integrator" ? self.editingIntegrator(call) : ok(call, "rev", self.review(1))
        }
        _ = try checkpoint(try await visualExecutor(runner).run(PlannedRound(stage: .refine, round: 1, major: false),
                                                                inputs(config(), tape: tape)))
        let reviewer = try XCTUnwrap(runner.calls("reviewer").first)
        XCTAssertTrue(reviewer.prompt.contains("`flow` (diagram.sequence)"), reviewer.prompt)
        XCTAssertTrue(reviewer.prompt.contains("/flow/r2/diagram.mmd"), reviewer.prompt)
    }

    /// A2-5: a placeholder whose visual is being made is refused as a second request, and the
    /// integrator is told it is already asked for.
    func testAPlaceholderAlreadyRequestedIsNotRequestedAgain() async throws {
        var tape = Tape()
        let plan = draftPlan + "\n```fd-visual id=handshake pending\nThe handshake\n```\n"
        try seed(&tape, .draft, files: ["drafts/0.md": plan, "drafts/1.md": "# Other"])
        let jobs = VisualJobStore(intakeDirectory: store.intakeDirectory)
        try FileManager.default.createDirectory(at: store.visualsDirectory(VisualID(rawValue: "handshake")!), withIntermediateDirectories: true)
        try IntakeJSON.encoder.encode([VisualJob(id: "cp1-0", visualID: VisualID(rawValue: "handshake")!, kind: "diagram.sequence",
                                                 brief: "b", by: .round("Refine 1"), checkpoint: 1, state: .suggested, createdAt: now)])
            .write(to: jobs.jobsURL(VisualID(rawValue: "handshake")!))
        let runner = ScriptedHarnessRunner { [unowned self] call in
            guard call.role == "integrator" else { return ok(call, "syn", self.review(1)) }
            _ = self.editingIntegrator(call)
            return ok(call, "int", json(IntegrateOutput(agree: 1, somewhat: 0, disagree: 0, notes: "n",
                visualRequests: [RoundVisualRequest(id: "handshake", kind: "diagram.sequence", brief: "again", reason: "r")])))
        }
        let (_, files) = try checkpoint(try await visualExecutor(runner).run(PlannedRound(stage: .synthesis, round: 0, major: true),
                                                                             inputs(config(), tape: tape)))
        let record = try IntakeJSON.decoder.decode(RoundVisualRecord.self, from: try XCTUnwrap(files[RoundVisualRecord.fileName]))
        XCTAssertEqual(record.requests, [])
        XCTAssertEqual(record.refused, ["visual request handshake: it is already asked for; a round asks once."])
        XCTAssertTrue(try XCTUnwrap(runner.calls("integrator").first).prompt.contains("Already asked for: `handshake`"))
    }

    /// A2-4: a placeholder the integrator wrote whose request was refused (or never sent) is taken
    /// out of the plan, so it can't block release.
    func testAnUnrequestedPlaceholderIsTakenOutOfThePlan() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            guard call.role == "integrator" else { return ok(call, "syn", self.review(1)) }
            let plan = call.cwd.appendingPathComponent("plan.md")
            let before = (try? String(contentsOf: plan, encoding: .utf8)) ?? ""
            try! (before + "\n```fd-visual id=orphan pending\nNever asked\n```\n").write(to: plan, atomically: true, encoding: .utf8)
            return ok(call, "int", json(IntegrateOutput(agree: 1, somewhat: 0, disagree: 0, notes: "n")))
        }
        let (cp, files) = try checkpoint(try await visualExecutor(runner).run(PlannedRound(stage: .synthesis, round: 0, major: true),
                                                                              inputs(config(), tape: try tapeWithVisual())))
        let plan = try XCTUnwrap(text(files["plan.md"]))
        XCTAssertFalse(plan.contains("orphan"), plan)
        XCTAssertTrue(plan.contains("```fd-visual id=flow"), "a made block stays")
        XCTAssertTrue(cp.record.note?.contains("Took out the placeholder orphan") ?? false, cp.record.note ?? "")
    }

    /// A2-7: a plan with no visuals gives the reviewer the plain schema even when kinds are on offer.
    func testReviewersOfAPlanWithNoVisualsGetThePlainSchema() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "integrator" ? self.editingIntegrator(call) : ok(call, "rev", self.review(1))
        }
        var tape = try synthesisTape()
        try seed(&tape, .synthesis, files: ["plan.md": draftPlan])
        _ = try checkpoint(try await visualExecutor(runner).run(PlannedRound(stage: .refine, round: 1, major: false),
                                                                inputs(config(), tape: tape)))
        let reviewer = try XCTUnwrap(runner.calls("reviewer").first)
        XCTAssertEqual(schema(reviewer), RoundSchemas.review)
        XCTAssertTrue(schema(try XCTUnwrap(runner.calls("integrator").first)).contains("visualRequests"), "the integrator may still ask")
    }

    /// A2-9: the round's own integrator (its rotation) decides what is offered, and is recorded
    /// as the one to make its requests.
    func testTheRotatedIntegratorGatesVisualsAndIsRecordedAsTheMaker() async throws {
        var cfg = config(integrator: codexA)
        cfg.integrators = [codexA, claudeB]
        let runner = ScriptedHarnessRunner { [unowned self] call in
            guard call.role == "integrator" else { return ok(call, "rev", self.review(1)) }
            let plan = call.cwd.appendingPathComponent("plan.md")
            let before = (try? String(contentsOf: plan, encoding: .utf8)) ?? ""
            try! (before + "\n```fd-visual id=handshake pending\nH\n```\n").write(to: plan, atomically: true, encoding: .utf8)
            return ok(call, "int", json(IntegrateOutput(agree: 1, somewhat: 0, disagree: 0, notes: "n",
                visualRequests: [RoundVisualRequest(id: "handshake", kind: "diagram.sequence", brief: "b", reason: "r")])))
        }
        var tape = try synthesisTape()
        try seed(&tape, .synthesis, files: ["plan.md": draftPlan])
        // Refine 2 runs integrators[1], claude: visuals are offered though the base integrator is codex.
        let (_, files) = try checkpoint(try await visualExecutor(runner).run(PlannedRound(stage: .refine, round: 2, major: false, rotation: 1),
                                                                             inputs(cfg, tape: tape)))
        let record = try IntakeJSON.decoder.decode(RoundVisualRecord.self, from: try XCTUnwrap(files[RoundVisualRecord.fileName]))
        XCTAssertEqual(record.requests.map(\.id), ["handshake"])
        XCTAssertEqual(record.maker, claudeB)
    }
}
