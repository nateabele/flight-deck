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
        RoundExecutor(runner: runner, graphReader: GraphReader(runner: runner, environment: [:]), userHome: home,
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
}
