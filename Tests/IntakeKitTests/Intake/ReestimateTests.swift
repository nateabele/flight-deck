import XCTest
@testable import IntakeKit

final class ReestimateTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func object(_ json: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    private func facts(_ id: String, status: String, wave: Int = 1, current: Int? = 25) -> Reestimate.TaskFacts {
        Reestimate.TaskFacts(id: id, title: "Task \(id)", description: "Does \(id)", acceptance: "\(id) works",
                             kind: "ui", wave: wave, status: status, original: 20, current: current,
                             history: [EstimateChange(task: id, from: nil, to: 20, source: "plan", at: t0)])
    }

    func testTheSchemaIsStrict() throws {
        let root = try object(Reestimate.schemaJSON)
        XCTAssertEqual(root["additionalProperties"] as? Bool, false)
        XCTAssertEqual(root["required"] as? [String], ["estimates"])
        let estimates = try XCTUnwrap((root["properties"] as? [String: Any])?["estimates"] as? [String: Any])
        XCTAssertEqual(estimates["type"] as? String, "array")
        let item = try XCTUnwrap(estimates["items"] as? [String: Any])
        XCTAssertEqual(item["additionalProperties"] as? Bool, false)
        XCTAssertEqual(Set(item["required"] as? [String] ?? []), ["id", "minutes", "reason"])
        let properties = try XCTUnwrap(item["properties"] as? [String: Any])
        XCTAssertEqual(Set(properties.keys), ["id", "minutes", "reason"])
        XCTAssertEqual((properties["minutes"] as? [String: Any])?["type"] as? String, "integer")

        let decoded = try JSONDecoder().decode(Reestimate.Output.self,
                                               from: Data(#"{"estimates":[{"id":"fd-1","minutes":30,"reason":"r"}]}"#.utf8))
        XCTAssertEqual(decoded, Reestimate.Output(estimates: [Reestimate.Estimate(id: "fd-1", minutes: 30, reason: "r")]))
    }

    func testThePromptListsOpenTasksActualsAndCalibration() {
        var done = facts("fd-1", status: "done", wave: 0)
        done.actual = 32.2
        done.estimateAtClaim = 25
        done.closeReason = "shipped"
        done.files = ["Sources/A.swift", "Sources/B.swift"]
        var running = facts("fd-2", status: "inProgress")
        running.elapsed = 18
        running.holder = "Agent2"
        let ready = facts("fd-3", status: "ready", wave: 2)
        let calibration = EstimateCalibration(sampleCount: 6, ratio: 1.5, medianByKind: ["ui": 30])

        let prompt = Reestimate.prompt(plan: "# The plan\nBuild it.", wave: 0, tasks: [done, running, ready],
                                       calibration: calibration, swarmRatio: 1.3)

        XCTAssertTrue(prompt.contains("fd-2"))
        XCTAssertTrue(prompt.contains("fd-3"))
        XCTAssertTrue(prompt.contains("took 32 min (estimate 25)"), prompt)
        XCTAssertTrue(prompt.contains(calibration.promptBlock))
        XCTAssertTrue(prompt.contains("total minutes"))
        XCTAssertTrue(prompt.contains("Build it."))
        XCTAssertTrue(prompt.contains("Sources/A.swift"))
        XCTAssertTrue(prompt.contains("shipped"))
        XCTAssertTrue(prompt.contains("Agent2"))
        XCTAssertTrue(prompt.contains("1.3×"))
        // The finished task is evidence, not a task to re-estimate.
        let toReestimate = prompt.components(separatedBy: "## Tasks to re-estimate").last ?? ""
        XCTAssertFalse(toReestimate.contains("fd-1"))
        XCTAssertTrue(toReestimate.contains("fd-2"))
    }

    func testThePromptWithoutCalibrationOrRatioSaysNothingOfThem() {
        let prompt = Reestimate.prompt(plan: "", wave: 1, tasks: [facts("fd-3", status: "ready")],
                                       calibration: nil, swarmRatio: nil)
        XCTAssertFalse(prompt.contains("## Estimate calibration"))
        XCTAssertFalse(prompt.contains("## This swarm so far"))
        XCTAssertTrue(prompt.contains("wave 2"))
    }

    func testValidateRefusesUnknownDuplicateAndOutOfRange() {
        let open: Set<String> = ["fd-2", "fd-3"]
        func output(_ estimates: [(String, Int)]) -> Reestimate.Output {
            Reestimate.Output(estimates: estimates.map { Reestimate.Estimate(id: $0.0, minutes: $0.1, reason: "r") })
        }
        XCTAssertEqual(Reestimate.validate(output([("fd-1", 30)]), open: open), .failure(.unknownTask("fd-1")))
        XCTAssertEqual(Reestimate.validate(output([("fd-2", 30), ("fd-2", 40)]), open: open), .failure(.duplicate("fd-2")))
        XCTAssertEqual(Reestimate.validate(output([("fd-2", 0)]), open: open), .failure(.outOfRange("fd-2", 0)))
        XCTAssertEqual(Reestimate.validate(output([("fd-3", 1441)]), open: open), .failure(.outOfRange("fd-3", 1441)))
        let valid = output([("fd-2", 30), ("fd-3", 1440)])
        XCTAssertEqual(Reestimate.validate(valid, open: open), .success(valid.estimates))
        XCTAssertEqual(Reestimate.validate(output([]), open: open), .success([]), "a task left out keeps its estimate")
    }

    func testTheCorrectionNamesTheProblem() {
        let text = Reestimate.correction(.outOfRange("fd-2", 0))
        XCTAssertTrue(text.contains(Reestimate.Problem.outOfRange("fd-2", 0).message))
        XCTAssertTrue(text.contains("fd-2"))
    }

    func testTheSwarmRatioNeedsTwoClosedTasks() {
        var a = facts("fd-1", status: "done"); a.actual = 30; a.estimateAtClaim = 20
        var b = facts("fd-2", status: "done"); b.actual = 20; b.estimateAtClaim = 20
        var c = facts("fd-3", status: "done"); c.actual = 60; c.estimateAtClaim = 20
        XCTAssertNil(Reestimate.swarmRatio([a, facts("fd-4", status: "ready")]))
        XCTAssertEqual(try XCTUnwrap(Reestimate.swarmRatio([a, b, c])), 1.5, accuracy: 0.001)
    }
}
