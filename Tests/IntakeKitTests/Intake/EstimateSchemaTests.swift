import XCTest
@testable import IntakeKit

final class EstimateSchemaTests: XCTestCase {
    private func object(_ json: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    func testTheOpSchemaCarriesEstimateMinutesOnEveryOp() throws {
        let op = try object(Triage.op)
        XCTAssertTrue((op["required"] as? [String] ?? []).contains("estimateMinutes"))
        let properties = try XCTUnwrap(op["properties"] as? [String: Any])
        let estimate = try XCTUnwrap(properties["estimateMinutes"] as? [String: Any])
        XCTAssertEqual(estimate["type"] as? [String], ["integer", "null"])

        let set = try XCTUnwrap(properties["set"] as? [String: Any])
        XCTAssertTrue((set["required"] as? [String] ?? []).contains("estimateMinutes"))
        let setProperties = try XCTUnwrap(set["properties"] as? [String: Any])
        let setEstimate = try XCTUnwrap(setProperties["estimateMinutes"] as? [String: Any])
        XCTAssertEqual(setEstimate["type"] as? [String], ["integer", "null"])
    }

    private let at = Date(timeIntervalSince1970: 0)

    func testTheRulesAskForAnEstimate() {
        let rules = Triage.changeSetRulesText(observedAt: at)
        XCTAssertTrue(rules.contains("estimateMinutes"))
        XCTAssertTrue(rules.contains("agent wall-time ETA from task claim to task close"), rules)
        XCTAssertTrue(rules.contains("the minutes one coding agent takes, running unattended"), rules)
        XCTAssertTrue(rules.contains("tests and verification included"), rules)
    }

    /// The first plans' estimates read as a person's working days, 10 to 24 times the agent's time.
    func testTheRulesSayItIsNotAPersonsTime() {
        let rules = Triage.changeSetRulesText(observedAt: at)
        XCTAssertTrue(rules.contains("not a person's time"), rules)
        XCTAssertTrue(rules.contains("no human review, meetings or calendar waiting"), rules)
        XCTAssertTrue(rules.contains("\"Owner\" or \"Due\""), rules)
    }

    func testTheRulesGiveTheRangeAndTellThePlannerToSplitLongTasks() {
        let rules = Triage.changeSetRulesText(observedAt: at)
        XCTAssertTrue(rules.contains("whole minutes, 1–240"), rules)
        XCTAssertFalse(rules.contains("1440"), rules)
        XCTAssertTrue(rules.contains("split it into smaller tasks"), rules)
        XCTAssertTrue(rules.contains("more than about 120 minutes"), rules)
    }

    func testWithNoMeasurementTheRulesGiveTheBuiltInAnchor() {
        let rules = Triage.changeSetRulesText(observedAt: at)
        XCTAssertTrue(rules.contains("median of about 17 minutes"), rules)
        XCTAssertTrue(rules.contains("most took 8–35"), rules)
    }

    func testAMeasuredMedianReplacesTheBuiltInAnchor() {
        let calibration = EstimateCalibration(sampleCount: 6, ratio: 0.2, medianMinutes: 22.4)
        let rules = Triage.changeSetRulesText(observedAt: at, calibration: calibration)
        XCTAssertTrue(rules.contains("median of 22 minutes"), rules)
        XCTAssertFalse(rules.contains("median of about 17 minutes"), rules)
        // A calibration written before the median existed has none to give.
        let old = Triage.changeSetRulesText(observedAt: at, calibration: EstimateCalibration(sampleCount: 6, ratio: 0.2))
        XCTAssertTrue(old.contains("median of about 17 minutes"), old)
    }

    func testEveryRoundThatWritesEstimatesCarriesTheWording() {
        let c = RoundContext(intent: "x", qa: [], graphFile: "/i/graph.json", agentsFile: nil, readmeFile: nil,
                             observedAt: at, calibration: EstimateCalibration(sampleCount: 6, ratio: 0.2, medianMinutes: 30))
        let revision = Revision(number: 1, note: "n", chosen: [], locked: [], droppedSignatures: [])
        let prompts = [
            RoundPrompts.encode(c, planFile: "/i/plan.md"),
            RoundPrompts.polish(c, planFile: "/i/plan.md", changeSetFile: "/i/cs.json", round: 1),
            RoundPrompts.freshEyes(c, planFile: "/i/plan.md", changeSetFile: "/i/cs.json"),
            RoundPrompts.dedup(c, changeSetFile: "/i/cs.json"),
            RoundPrompts.revise(c, planFile: "/i/plan.md", changeSetFile: "/i/cs.json", revision: revision,
                                base: ChangeSet(graphObservedAt: at, ops: []), graph: nil),
        ]
        for p in prompts {
            XCTAssertTrue(p.contains("agent wall-time ETA from task claim to task close"), p)
            XCTAssertTrue(p.contains("median of 30 minutes"), p)
        }
    }
}
