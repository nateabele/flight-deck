import XCTest
import IntakeKit

/// Plan architecture view §5: tasks cite `fd-arch` entries by key (`NewBead.archRefs`), the
/// validator keeps the keys the plan's block(s) have, a `replace` keeps refs it leaves null, the
/// task set carries them, and the round prompts ask for them.
final class ArchRefsTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 0)
    private let graph = GraphSnapshot(beads: [:], edges: [])
    private let cache = "src/resources/module/cache.mts"

    private func create(_ refs: [String]?, id: String = "t1") -> ChangeSet {
        ChangeSet(graphObservedAt: t0, ops: [.createBead(NewBead(tempId: id, title: "T", description: "D", archRefs: refs))])
    }

    private func bead(_ cs: ChangeSet, _ i: Int = 0) throws -> NewBead {
        guard case .createBead(let b) = cs.ops[i] else { throw XCTSkip("not a create") }
        return b
    }

    // MARK: - Storage is additive

    func testAnOldChangeSetDecodesWithNoArchRefsAndKeepsItsBytes() throws {
        let old = #"{"graphObservedAt":"2026-09-26T20:00:00Z","ops":[{"op":"createTask","tempId":"t1","title":"T","type":"task","priority":2,"description":"D","labels":[]}]}"#
        let cs = try ChangeSet.decode(Data(old.utf8))
        XCTAssertNil(try bead(cs).archRefs)
        XCTAssertFalse(String(decoding: try cs.encoded(), as: UTF8.self).contains("archRefs"))
    }

    func testArchRefsRoundTrip() throws {
        let cs = create(["\(cache)#executeAction", "packages/server", "src/a.mts"])
        XCTAssertEqual(try ChangeSet.decode(cs.encoded()), cs)
        XCTAssertEqual(try bead(ChangeSet.decode(cs.encoded())).archRefs, ["\(cache)#executeAction", "packages/server", "src/a.mts"])
    }

    func testAnEmptyListSurvivesARoundTripAsEmptyNotNil() throws {
        XCTAssertEqual(try bead(ChangeSet.decode(create([]).encoded())).archRefs, [])
    }

    func testAnAgentsNullDecodesAsNil() throws {
        let json = #"{"graphObservedAt":"2026-11-01T00:00:00Z","ops":[{"op":"createTask","tempId":"t1","title":"T","description":"d","archRefs":null}]}"#
        XCTAssertNil(try bead(ChangeSet.decode(Data(json.utf8))).archRefs)
    }

    // MARK: - The validator

    func testAKeyThePlanLacksIsDroppedWithAWarning() throws {
        let cs = create(["\(cache)#executeAction", "src/gone.mts#x"])
        let v = try ChangeSetValidator.validate(cs, against: graph, knownArchKeys: ["\(cache)#executeAction"]).get()
        XCTAssertEqual(try bead(v.changeSet).archRefs, ["\(cache)#executeAction"])
        XCTAssertEqual(v.warnings.count, 1)
        XCTAssertTrue(v.warnings[0].contains("src/gone.mts#x"), v.warnings[0])
    }

    func testAPlanWithNoBlockDropsEveryRef() throws {
        let v = try ChangeSetValidator.validate(create(["a.mts"]), against: graph, knownArchKeys: Set()).get()
        XCTAssertEqual(try bead(v.changeSet).archRefs, [])
        XCTAssertEqual(v.warnings.count, 1)
    }

    func testKnownKeysPassUntouched() throws {
        let v = try ChangeSetValidator.validate(create(["a.mts", "b.mts"]), against: graph, knownArchKeys: ["a.mts", "b.mts", "c.mts"]).get()
        XCTAssertEqual(try bead(v.changeSet).archRefs, ["a.mts", "b.mts"])
        XCTAssertTrue(v.warnings.isEmpty)
    }

    func testNilRefsAreLeftNilAndWithoutAKnownSetTheCheckIsSkipped() throws {
        let v = try ChangeSetValidator.validate(create(nil), against: graph, knownArchKeys: Set()).get()
        XCTAssertNil(try bead(v.changeSet).archRefs)
        XCTAssertTrue(v.warnings.isEmpty)
        let w = try ChangeSetValidator.validate(create(["anything"]), against: graph).get()
        XCTAssertEqual(try bead(w.changeSet).archRefs, ["anything"])
    }

    func testTheValidatorChecksAgainstKeysFromThePlanText() throws {
        let plan = "# P\n\n```fd-arch\n* packages/server\n  + src/a.mts\n    + func f()\n```\n"
        let v = try ChangeSetValidator.validate(create(["packages/server/src/a.mts#f", "src/a.mts#f", "packages/server/src/a.mts#g", "packages/server"]),
                                                against: graph, knownArchKeys: PlanArchKeys.keys(in: plan)).get()
        XCTAssertEqual(try bead(v.changeSet).archRefs, ["packages/server/src/a.mts#f", "packages/server"],
                       "a module's key is from the repo root, so the package-relative form is not a key")
    }

    // MARK: - Replace semantics

    func testAReplaceThatLeavesArchRefsNullKeepsThemAndEmptyDropsThem() throws {
        let refs = ["a.mts", "a.mts#f"]
        for (replacement, expected) in [(nil, refs), ([], []), (["b.mts"], ["b.mts"])] as [([String]?, [String])] {
            let base = create(refs)
            let patch = ChangeSetPatch(replace: [.init(index: 0, op: .createBead(NewBead(tempId: "t1", title: "B", description: "d", archRefs: replacement)))])
            let cs = try patch.apply(to: base).get()
            XCTAssertEqual(try bead(cs).archRefs, expected, "replacement \(String(describing: replacement))")
            XCTAssertEqual(try bead(cs).title, "B")
        }
    }

    func testAReplaceKeepsVisualRefsAndArchRefsIndependently() throws {
        let base = ChangeSet(graphObservedAt: t0, ops: [.createBead(NewBead(
            tempId: "t1", title: "A", description: "d", visualRefs: [VisualRef(visualID: "v")], archRefs: ["a.mts"]))])
        let patch = ChangeSetPatch(replace: [.init(index: 0, op: .createBead(NewBead(tempId: "t1", title: "B", description: "d", visualRefs: [])))])
        let b = try bead(patch.apply(to: base).get())
        XCTAssertEqual(b.visualRefs, [])
        XCTAssertEqual(b.archRefs, ["a.mts"])
    }

    // MARK: - The task set

    func testTheTaskSetCarriesArchRefsOnACreatedTask() throws {
        let cs = ChangeSet(graphObservedAt: t0, ops: [
            .createBead(NewBead(tempId: "t1", title: "A", description: "d", archRefs: ["a.mts#f"])),
            .createBead(NewBead(tempId: "t2", title: "B", description: "d")),
        ])
        let tasks = TaskSet(changeSet: cs, graph: nil)
        XCTAssertEqual(tasks.node("new:t1")?.archRefs, ["a.mts#f"])
        XCTAssertEqual(tasks.node("new:t2")?.archRefs, [])
    }

    // MARK: - The written task's agent_context

    private func object(_ json: String?) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(json).utf8)) as? [String: Any])
    }

    func testRefsGoUnderFlightDeckArchitectureAndReadBack() throws {
        let context = try ArchReferences.encode(["a.mts#f", "packages/server"], into: nil)
        let fd = try XCTUnwrap(try object(context)["flight_deck"] as? [String: Any])
        let arch = try XCTUnwrap(fd["architecture"] as? [String: Any])
        XCTAssertEqual(arch["v"] as? Int, 1)
        XCTAssertEqual(arch["refs"] as? [String], ["a.mts#f", "packages/server"])
        XCTAssertEqual(ArchReferences.refs(inAgentContext: context), ["a.mts#f", "packages/server"])
    }

    /// The execution block and anything another tool keeps in `agent_context` survive the write,
    /// and an execution re-route written afterwards keeps the refs.
    func testWritingKeepsEveryOtherKeyAndSurvivesAnExecutionRewrite() throws {
        let existing = #"{"constraints":["no network"],"flight_deck":{"execution":{"v":1,"kind":"x"}}}"#
        let merged = try ArchReferences.encode(["a.mts"], into: existing)
        let root = try object(merged)
        XCTAssertEqual(root["constraints"] as? [String], ["no network"])
        XCTAssertEqual(((root["flight_deck"] as? [String: Any])?["execution"] as? [String: Any])?["kind"] as? String, "x")
        XCTAssertEqual(ArchReferences.refs(inAgentContext: merged), ["a.mts"])
    }

    func testNothingToCiteLeavesTheContextAlone() throws {
        XCTAssertNil(try ArchReferences.encode(nil, into: nil))
        XCTAssertNil(try ArchReferences.encode([], into: nil))
        XCTAssertEqual(try ArchReferences.encode([], into: #"{"a":1}"#), #"{"a":1}"#)
        XCTAssertEqual(ArchReferences.refs(inAgentContext: nil), [])
        XCTAssertEqual(ArchReferences.refs(inAgentContext: #"{"flight_deck":{}}"#), [])
    }

    /// Another tool owns a context that is not a JSON object: never overwrite it.
    func testAContextThatIsNotAnObjectIsRefused() {
        XCTAssertThrowsError(try ArchReferences.encode(["a.mts"], into: "[1,2]"))
        XCTAssertThrowsError(try ArchReferences.encode(["a.mts"], into: #"{"flight_deck":"x"}"#))
        XCTAssertEqual(ArchReferences.refs(inAgentContext: "not json"), [])
        XCTAssertEqual(ArchReferences.refs(inAgentContext: #"{"flight_deck":{"architecture":{"refs":[1,"a"]}}}"#), ["a"])
    }

    // MARK: - The prompts and schema

    func testTheOpSchemaCarriesArchRefsOnEveryOp() throws {
        let fragment = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(Triage.changeSetSchemaFragment.utf8)) as? [String: Any])
        let ops = try XCTUnwrap((fragment["properties"] as? [String: Any])?["ops"] as? [String: Any])
        let op = try XCTUnwrap(ops["items"] as? [String: Any])
        XCTAssertTrue((op["required"] as? [String] ?? []).contains("archRefs"))
        let refs = try XCTUnwrap((op["properties"] as? [String: Any])?["archRefs"] as? [String: Any])
        XCTAssertEqual(refs["type"] as? [String], ["array", "null"])
        XCTAssertEqual((refs["items"] as? [String: Any])?["type"] as? String, "string")
    }

    private func context(archKeys: [String] = []) -> RoundContext {
        RoundContext(intent: "x", qa: [], graphFile: "/g", agentsFile: nil, readmeFile: nil,
                     observedAt: t0, archKeys: archKeys)
    }

    func testTheEncodePromptListsTheKeysAndSaysHowToCiteThem() {
        let p = RoundPrompts.encode(context(archKeys: ["a.mts", "a.mts#f"]), planFile: "/plan.md")
        XCTAssertTrue(p.contains("Architecture entries in this plan"), p)
        XCTAssertTrue(p.contains("- `a.mts#f`"), p)
        XCTAssertTrue(p.contains("set `archRefs` to the keys"), p)
        XCTAssertTrue(p.contains("sets `archRefs` to null"), p)
        XCTAssertFalse(p.contains("current `archRefs`"), "an encode has no replace")
    }

    func testPolishAndFreshEyesTellTheAgentNullKeepsTheCurrentRefs() {
        let c = context(archKeys: ["a.mts"])
        let polish = RoundPrompts.polish(c, planFile: "/p", changeSetFile: "/c", round: 1)
        let fresh = RoundPrompts.freshEyes(c, planFile: "/p", changeSetFile: "/c")
        for p in [polish, fresh] {
            XCTAssertTrue(p.contains("- `a.mts`"), p)
            XCTAssertTrue(p.contains("In a `replace`, null keeps the task's current `archRefs`; send `[]` only to drop them."), p)
        }
    }

    /// The refs travel in the task's agent context, so the agent is never told to expect, or
    /// told not to write, a description section for them.
    func testTheCatalogueSaysFlightDeckStoresTheRefsWithTheTask() {
        let text = RoundPrompts.archCatalogue(["a.mts"])
        XCTAssertFalse(text.contains("Architecture references"), text)
        XCTAssertTrue(text.contains("Flight Deck stores `archRefs` with the task; do not repeat them in its description."), text)
    }

    func testAPlanWithNoBlockGetsNoArchitectureListInAnyChangeSetRound() {
        let c = context()
        XCTAssertEqual(RoundPrompts.archCatalogue([]), "")
        for p in [RoundPrompts.encode(c, planFile: "/p"), RoundPrompts.polish(c, planFile: "/p", changeSetFile: "/c", round: 1),
                  RoundPrompts.freshEyes(c, planFile: "/p", changeSetFile: "/c")] {
            XCTAssertFalse(p.contains("Architecture entries in this plan"), p)
        }
    }

    func testTheChangeSetRulesAlwaysNameArchRefs() {
        XCTAssertTrue(Triage.changeSetRulesText(observedAt: t0, kinds: []).contains("- `archRefs`:"))
    }

    func testEveryPlanWritingRoundCarriesTheArchitectureBlockRules() {
        let c = context()
        let rules = RoundPrompts.archBlockRules
        for line in ["ONE ```fd-arch``` block", "approach section", "every package, module and symbol", "Keep it current in every round",
                     "`params:`", "`returns: Old → New`", "`calls:`", "calls that leave the module only", "```fd-arch\n* packages/server"] {
            XCTAssertTrue(rules.contains(line), line)
        }
        XCTAssertTrue(RoundPrompts.draft(c, persona: .general).contains(rules))
        XCTAssertTrue(RoundPrompts.synthesis(c, ownDraft: "/d", otherDrafts: ["/o"]).contains(rules))
        XCTAssertTrue(RoundPrompts.review(c, planFile: "/p", round: 1).contains(rules))
        XCTAssertTrue(RoundPrompts.integrate(planFile: "/p", changesFile: "/c").contains(rules))
    }

    /// The rules' example is a valid block that the key rule reads.
    func testTheRulesExampleIsAnArchBlockWithKeys() {
        let keys = PlanArchKeys.keys(in: RoundPrompts.archBlockRules)
        let p = "packages/server"
        XCTAssertEqual(keys, [p, "\(p)/src/paginator.mts", "\(p)/src/paginator.mts#PaginationMetadata", "\(p)/src/paginator.mts#parse",
                              "\(p)/src/cache.mts", "\(p)/src/cache.mts#executeAction", "\(p)/src/net/retry.mts"])
    }

    /// A10: the grammar summary covers members, changed types, and a keyword followed by a space.
    func testTheRulesMentionMembersAndTheKeywordSpace() {
        let rules = RoundPrompts.archBlockRules
        XCTAssertTrue(rules.contains("kind word and a space"), rules)
        XCTAssertTrue(rules.contains("`name: Type` (or `name: Old → New` when the type changed) is a member"), rules)
        XCTAssertTrue(rules.contains("relative to the package"), rules)
        XCTAssertTrue(rules.contains("* timeout: number → Duration"), rules)
    }

    // MARK: - Review A

    /// A9: a ref written twice is kept once, in the order written.
    func testDuplicateRefsAreKeptOnce() throws {
        let v = try ChangeSetValidator.validate(create(["b.mts", "a.mts", "b.mts", "a.mts", "gone"]), against: graph,
                                                knownArchKeys: ["a.mts", "b.mts"]).get()
        XCTAssertEqual(try bead(v.changeSet).archRefs, ["b.mts", "a.mts"])
        XCTAssertEqual(v.warnings.count, 1)
    }
}
