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

    func testTheRulesAskForAnEstimate() {
        let rules = Triage.changeSetRulesText(observedAt: .init(timeIntervalSince1970: 0))
        XCTAssertTrue(rules.contains("estimateMinutes"))
        XCTAssertTrue(rules.contains("minutes one coding agent needs"))
    }
}
