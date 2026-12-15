import XCTest
@testable import GuideKit

final class HookRunnerTests: XCTestCase {
    let guided = ["FD_GUIDED": "1"]
    var roots: [URL] = []

    override func tearDown() {
        for r in roots { try? FileManager.default.removeItem(at: r) }
        roots = []
    }

    func makeProject(brief: String?, confirm: Bool = false, editAfter: String? = nil) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("runner-\(UUID())")
        roots.append(root)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".guide"), withIntermediateDirectories: true)
        let project = GuideProject(root: root)
        if let brief { try Data(brief.utf8).write(to: project.briefURL) }
        if confirm { _ = try Brief.confirm(in: project, via: "card", now: Date(timeIntervalSince1970: 0)) }
        if let editAfter { try Data(editAfter.utf8).write(to: project.briefURL) }
        return root
    }

    func confirmedProject() throws -> URL { try makeProject(brief: "# Direction\n", confirm: true) }

    func testOutsideAGuidedTabEveryHookAllowsSilently() throws {
        let p = try confirmedProject()
        let r = HookRunner.run(.askGate, agent: .claude, stdin: fixture("pretooluse-askuserquestion", cwd: p), environment: [:], cwd: p)
        XCTAssertEqual(r.stdout, Data()); XCTAssertEqual(r.exitCode, 0)
    }

    func testAQuestionIsDeniedOnceTheBriefIsConfirmed() throws {
        let p = try confirmedProject()
        let r = HookRunner.run(.askGate, agent: .claude, stdin: fixture("pretooluse-askuserquestion", cwd: p), environment: guided, cwd: p)
        let json = try JSONSerialization.jsonObject(with: r.stdout) as! [String: [String: String]]
        XCTAssertEqual(json["hookSpecificOutput"]?["permissionDecision"], "deny")
        XCTAssertEqual(json["hookSpecificOutput"]?["permissionDecisionReason"], TurnJudge.reasons[.question])
        XCTAssertEqual(r.exitCode, 0)
    }

    func testAQuestionIsAllowedWhileTheBriefIsADraftOrStale() throws {
        for p in [try makeProject(brief: "# Direction\n"),
                  try makeProject(brief: "# Direction\n", confirm: true, editAfter: "# Changed\n")] {
            let r = HookRunner.run(.askGate, agent: .claude, stdin: fixture("pretooluse-askuserquestion", cwd: p), environment: guided, cwd: p)
            XCTAssertEqual(r.stdout, Data()); XCTAssertEqual(r.exitCode, 0)
        }
    }

    func testANonQuestionToolIsNeverDenied() throws {
        let p = try confirmedProject()
        let r = HookRunner.run(.askGate, agent: .claude, stdin: fixture("pretooluse-bash", cwd: p), environment: guided, cwd: p)
        XCTAssertEqual(r.stdout, Data())
    }

    func testStopBlocksAnOfferOnceAndLetsTheContinuationThrough() throws {
        let p = try confirmedProject()
        let first = HookRunner.run(.stopGate, agent: .claude, stdin: fixture("stop", cwd: p), environment: guided, cwd: p)
        let json = try JSONSerialization.jsonObject(with: first.stdout) as! [String: String]
        XCTAssertEqual(json["decision"], "block")
        XCTAssertEqual(json["reason"], TurnJudge.reasons[.offer])
        let again = HookRunner.run(.stopGate, agent: .claude, stdin: fixture("stop-active", cwd: p), environment: guided, cwd: p)
        XCTAssertEqual(again.stdout, Data()); XCTAssertEqual(again.exitCode, 0)
    }

    func testStopAllowsWhileTheBriefIsADraft() throws {
        let p = try makeProject(brief: "# Direction\n")
        let r = HookRunner.run(.stopGate, agent: .claude, stdin: fixture("stop", cwd: p), environment: guided, cwd: p)
        XCTAssertEqual(r.stdout, Data())
    }

    func testAWorkerIsNeverGated() throws {
        let p = try confirmedProject()
        let env = guided.merging(["FD_GUIDE_ROLE": "worker"]) { $1 }
        for (hook, name) in [(HookName.askGate, "pretooluse-askuserquestion"), (.stopGate, "stop")] {
            let r = HookRunner.run(hook, agent: .claude, stdin: fixture(name, cwd: p), environment: env, cwd: p)
            XCTAssertEqual(r.stdout, Data(), name); XCTAssertEqual(r.exitCode, 0)
        }
    }

    func testMalformedInputAllows() throws {
        let p = try confirmedProject()
        let r = HookRunner.run(.askGate, agent: .claude, stdin: Data("{".utf8), environment: guided, cwd: p)
        XCTAssertEqual(r.stdout, Data()); XCTAssertEqual(r.exitCode, 0)
    }

    func testAnAgentWithNoCodecAllows() throws {
        let p = try confirmedProject()
        let r = HookRunner.run(.askGate, agent: .gemini, stdin: fixture("pretooluse-askuserquestion", cwd: p), environment: guided, cwd: p)
        XCTAssertEqual(r.stdout, Data()); XCTAssertEqual(r.exitCode, 0)
    }

    func testCodexAndGrokAreGatedLikeClaude() throws {
        let p = try confirmedProject()
        for agent in [HookAgent.codex, .grok] {
            func run(_ hook: HookName, _ name: String) -> String {
                let r = HookRunner.run(hook, agent: agent, stdin: fixture(name, agent: agent, cwd: p), environment: guided, cwd: p)
                XCTAssertEqual(r.exitCode, 0)
                return String(decoding: r.stdout, as: UTF8.self)
            }
            XCTAssertTrue(run(.askGate, "pretooluse-question").contains(#""permissionDecision":"deny""#), "\(agent)")
            XCTAssertEqual(run(.askGate, "pretooluse-shell"), "", "\(agent)")
            XCTAssertTrue(run(.stopGate, "stop").contains(#""decision":"block""#), "\(agent)")
            XCTAssertEqual(run(.stopGate, "stop-active"), "", "\(agent)")
        }
    }

    func testNoProjectAllows() {
        let none = FileManager.default.temporaryDirectory.appendingPathComponent("nowhere-\(UUID())")
        let r = HookRunner.run(.askGate, agent: .claude, stdin: fixture("pretooluse-askuserquestion", cwd: none), environment: guided, cwd: none)
        XCTAssertEqual(r.stdout, Data())
    }
}
