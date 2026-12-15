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
        XCTAssertTrue(prompt.contains("In progress for 18 min so far: give its total minutes"))
        XCTAssertTrue(prompt.contains("Build it."))
        XCTAssertTrue(prompt.contains("Sources/A.swift"))
        XCTAssertTrue(prompt.contains("shipped"))
        XCTAssertTrue(prompt.contains("Agent2"))
        XCTAssertTrue(prompt.contains("1.30×"))
        // The finished task is evidence, not a task to re-estimate.
        let toReestimate = prompt.components(separatedBy: "## Tasks to re-estimate").last ?? ""
        XCTAssertFalse(toReestimate.contains("fd-1"))
        XCTAssertTrue(toReestimate.contains("### fd-2"))
        XCTAssertTrue(toReestimate.contains("### fd-3"))
    }

    func testThePromptDefinesAnEstimateAsAgentWallTimeFromClaimToClose() {
        let prompt = Reestimate.prompt(plan: "p", wave: 0, tasks: [facts("fd-3", status: "ready")], calibration: nil, swarmRatio: nil)
        XCTAssertTrue(prompt.contains("agent wall-time ETA from task claim to task close"), prompt)
        XCTAssertTrue(prompt.contains("not a person's time"), prompt)
        XCTAssertTrue(prompt.contains("no human review, meetings or calendar waiting"), prompt)
        XCTAssertTrue(prompt.contains("whole minutes, 1–240"), prompt)
        XCTAssertTrue(prompt.contains("more than about 120 minutes"), prompt)
        XCTAssertFalse(prompt.contains("1440"), prompt)
        XCTAssertTrue(prompt.contains("median of about 17 minutes"), "the built-in anchor when nothing is measured: \(prompt)")
    }

    func testAMeasuredMedianIsTheAnchor() {
        let calibration = EstimateCalibration(sampleCount: 6, ratio: 0.1, medianMinutes: 25)
        let prompt = Reestimate.prompt(plan: "p", wave: 0, tasks: [facts("fd-3", status: "ready")],
                                       calibration: calibration, swarmRatio: nil)
        XCTAssertTrue(prompt.contains("median of 25 minutes"), prompt)
        XCTAssertFalse(prompt.contains("median of about 17 minutes"), prompt)
    }

    /// The Quarry plan alone (175 KB) was over Linux's 128 KiB limit for one argument, so Codex
    /// in its container died with E2BIG. The argument is a pointer to the prompt's file.
    func testTheArgvPromptIsAPointerNotThePlan() throws {
        let plan = String(repeating: "A line of the plan.\n", count: 9_000)   // 180 KB
        let full = Reestimate.prompt(plan: plan, wave: 0, tasks: [facts("fd-3", status: "ready")], calibration: nil, swarmRatio: nil)
        XCTAssertGreaterThan(full.utf8.count, 131_072)
        let file = URL(fileURLWithPath: "/intake/reestimate-prompt.md")
        let pointer = Reestimate.pointerPrompt(file: file.path)
        XCTAssertLessThan(pointer.utf8.count, 1_000)
        XCTAssertTrue(pointer.contains("/intake/reestimate-prompt.md"))
        XCTAssertTrue(pointer.contains("{\"estimates\""))

        let request = HeadlessRequest(agent: .codex, model: "m", effort: "low", cwd: URL(fileURLWithPath: "/p"), readableDirs: [],
                                      prompt: pointer, schemaFile: URL(fileURLWithPath: "/s.json"), schemaJSON: "{}",
                                      resumeSessionID: nil, readableFiles: [file])
        let argv = try HeadlessCommand.build(request, home: URL(fileURLWithPath: "/nonexistent")).arguments
        XCTAssertLessThan(argv.map(\.utf8.count).max() ?? 0, 131_072)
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
        XCTAssertEqual(Reestimate.validate(output([("fd-3", 241)]), open: open), .failure(.outOfRange("fd-3", 241)))
        let valid = output([("fd-2", 30), ("fd-3", 240)])
        XCTAssertEqual(Reestimate.validate(valid, open: open), .success(valid.estimates))
        XCTAssertEqual(Reestimate.validate(output([]), open: open), .success([]), "a task left out keeps its estimate")
    }

    func testTheCorrectionNamesTheProblem() {
        let text = Reestimate.correction(.outOfRange("fd-2", 0))
        XCTAssertTrue(text.contains(Reestimate.Problem.outOfRange("fd-2", 0).message))
        XCTAssertTrue(text.contains("fd-2"))
    }

    /// The decoder's words go to the repair turn only; the message, which reaches the log, is short.
    func testAnUnreadableReplyKeepsTheDecoderTextForTheRepairTurn() {
        let problem = Reestimate.Problem.unreadable("typeMismatch at estimates")
        XCTAssertEqual(problem.message, "the estimator's answer could not be read")
        XCTAssertTrue(Reestimate.correction(problem).contains("typeMismatch at estimates"))
    }

    func testTheCommitPatternEscapesTheID() {
        XCTAssertEqual(Reestimate.commitGrepPattern("a.b+c"), #"(^|[^[:alnum:]._-])a\.b\+c([^[:alnum:]._-]|$)"#)
    }

    /// Against real `git log -E --grep`: `fd-1` is cited only by the whole id.
    func testTheCommitPatternMatchesTheWholeIDOnly() throws {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent("ReestimateGrep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        try git(["init", "-q"], in: repo)
        let commits = [("tens.txt", "fixes fd-10"), ("dotted.txt", "fd-1.2 split out"),
                       ("colon.txt", "fd-1: x"), ("paren.txt", "close the gap (fd-1)")]
        for (file, message) in commits {
            try Data(file.utf8).write(to: repo.appendingPathComponent(file))
            try git(["add", file], in: repo)
            try git(["commit", "-q", "-m", message], in: repo)
        }
        let out = try git(["log", "--all", "--name-only", "--format=", "-E", "--grep=" + Reestimate.commitGrepPattern("fd-1")], in: repo)
        XCTAssertEqual(Set(out.split(separator: "\n").map(String.init)), ["colon.txt", "paren.txt"])
    }

    @discardableResult
    private func git(_ args: [String], in repo: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        // A throwaway identity, and none of the operator's hooks or signing.
        process.arguments = ["git", "-c", "user.name=Test", "-c", "user.email=test@example.com",
                             "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] + args
        process.currentDirectoryURL = repo
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(args.joined(separator: " "))")
        return String(decoding: data, as: UTF8.self)
    }

    /// The prompt file sits in the intake's own folder, inside Flight Deck's data, which the deny
    /// list covers. It was passed as a named file, so every runtime refused the whole turn
    /// ("could not run Codex"); the folder is already readable (the schema's), and the file is not
    /// one a person named.
    func testTheEstimatorsOwnPromptFileIsNotANamedPath() throws {
        let home = "/Users/someone"
        let intake = URL(fileURLWithPath: home + "/Library/Application Support/Flight Deck/intakes/ABC", isDirectory: true)
        let project = URL(fileURLWithPath: home + "/Projects/app", isDirectory: true)
        let seat = ModelChoice(agent: .codex, model: "m", effort: "high")
        for named in [[], [#filePath]] {
            let request = Reestimate.request(seat: seat, project: project, schema: intake.appendingPathComponent("reestimate-schema.json"),
                                             promptFile: intake.appendingPathComponent("reestimate-prompt.md"), prompt: "go",
                                             resume: nil, account: nil, namedPaths: named)
            let policy = AgentSandboxPolicy(request)
            XCTAssertTrue(policy.readable.contains { $0.path == intake.path }, "the intake folder holds the prompt file")
            XCTAssertFalse(policy.namedPaths.contains { $0.path.hasPrefix(intake.path) })
            XCTAssertEqual(policy.namedPaths.map(\.path), named, "only what the request named")
            XCTAssertNoThrow(try AgentContainer.mounts(readable: policy.grantedReadable(home: home).map(\.path), writable: [],
                                                       scratch: "/tmp/scratch", userHome: home,
                                                       named: policy.namedPaths.map(\.path)))
        }
    }

    func testTheFailureReasonIsOneShortLineWithoutTheHomeFolder() {
        struct Boom: Error, CustomStringConvertible {
            var description: String
        }
        let home = "/Users/someone"
        XCTAssertEqual(Reestimate.failureReason(Boom(description: "\(home)/Library/Application Support/Flight Deck/x would expose the Mac's disk\nsecond line"), home: home),
                       "~/Library/Application Support/Flight Deck/x would expose the Mac's disk")
        XCTAssertEqual(Reestimate.failureReason(Boom(description: String(repeating: "a", count: 500)), home: home).count, 160)
        XCTAssertEqual(Reestimate.failureReason(Boom(description: ""), home: home), "")
    }

    func testTheSwarmRatioNeedsTwoClosedTasks() {
        var a = facts("fd-1", status: "done"); a.actual = 30; a.estimateAtClaim = 20
        var b = facts("fd-2", status: "done"); b.actual = 20; b.estimateAtClaim = 20
        var c = facts("fd-3", status: "done"); c.actual = 60; c.estimateAtClaim = 20
        XCTAssertNil(Reestimate.swarmRatio([a, facts("fd-4", status: "ready")]))
        XCTAssertEqual(try XCTUnwrap(Reestimate.swarmRatio([a, b, c])), 1.5, accuracy: 0.001)
    }
}
