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

    /// claude's "Enter plan mode?" and the plan after it put technical choices to a person who cannot
    /// judge them. Until the brief is confirmed, plan mode is how claude has it approved. Leaving plan
    /// mode is never refused: a person may have turned it on.
    func testEnteringPlanModeIsDeniedOnlyOnceTheBriefIsConfirmed() throws {
        func answer(_ tool: String, in p: URL, _ env: [String: String] = [:]) throws -> Data {
            var payload = try JSONSerialization.jsonObject(with: fixture("pretooluse-askuserquestion", cwd: p)) as! [String: Any]
            payload["tool_name"] = tool
            payload["tool_input"] = [String: Any]()
            return HookRunner.run(.askGate, agent: .claude, stdin: try JSONSerialization.data(withJSONObject: payload),
                                  environment: guided.merging(env) { $1 }, cwd: p).stdout
        }
        let p = try confirmedProject()
        let json = try JSONSerialization.jsonObject(with: answer("EnterPlanMode", in: p)) as! [String: [String: String]]
        let reason = try XCTUnwrap(json["hookSpecificOutput"]?["permissionDecisionReason"])
        XCTAssertEqual(json["hookSpecificOutput"]?["permissionDecision"], "deny")
        XCTAssertTrue(reason.contains("`fd-guide decide`"), reason)
        XCTAssertTrue(reason.contains("edit `.guide/direction.md` first"), reason)
        XCTAssertEqual(try answer("ExitPlanMode", in: p), Data())
        XCTAssertEqual(try answer("EnterPlanMode", in: p, ["FD_GUIDE_ROLE": "worker"]), Data())
        // What the reason says opens it again.
        try Data("# Changed\n".utf8).write(to: GuideProject(root: p).briefURL)
        XCTAssertEqual(try answer("EnterPlanMode", in: p), Data())
        XCTAssertEqual(try answer("EnterPlanMode", in: makeProject(brief: nil)), Data())
        XCTAssertEqual(try answer("EnterPlanMode", in: makeProject(brief: "# Direction\n")), Data())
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

    /// The block tells the agent to state the step in one line and stop. The same words must then get
    /// through, or it could never say what only the person can do.
    func testAStepOnlyThePersonCanDoIsBlockedOnceThenLetThrough() throws {
        let p = try confirmedProject(), step = "Go to vercel.com and click Sign up."
        for agent in [HookAgent.claude, .codex, .grok] {
            func stop(_ name: String) throws -> Data {
                var payload = try JSONSerialization.jsonObject(with: fixture(name, agent: agent, cwd: p)) as! [String: Any]
                payload[agent == .grok ? "lastAssistantMessage" : "last_assistant_message"] = step
                let stdin = try JSONSerialization.data(withJSONObject: payload)
                return HookRunner.run(.stopGate, agent: agent, stdin: stdin, environment: guided, cwd: p).stdout
            }
            let json = try JSONSerialization.jsonObject(with: stop("stop")) as! [String: String]
            XCTAssertEqual(json["reason"], TurnJudge.reasons[.clickInstruction], "\(agent)")
            XCTAssertEqual(try stop("stop-active"), Data(), "\(agent)")
        }
    }

    /// Flight Deck asks the person whether to send a bug report, and the agent only says so. The hook of
    /// each agent that has one lets that line end the turn the first time.
    func testALineAboutAWaitingBugReportEndsTheTurn() throws {
        let p = try confirmedProject()
        let line = "The tab is back. I drafted a report about this, and Flight Deck is asking in the sidebar whether to send it. That's your call."
        for agent in [HookAgent.claude, .codex, .grok] {
            var payload = try JSONSerialization.jsonObject(with: fixture("stop", agent: agent, cwd: p)) as! [String: Any]
            payload[agent == .grok ? "lastAssistantMessage" : "last_assistant_message"] = line
            let stdin = try JSONSerialization.data(withJSONObject: payload)
            XCTAssertEqual(HookRunner.run(.stopGate, agent: agent, stdin: stdin, environment: guided, cwd: p).stdout, Data(), "\(agent)")
        }
    }

    /// A brief above the tab's project is another project's, so it must not close this one's gate.
    func testABriefAboveTheTabsProjectDoesNotGateIt() throws {
        let above = try confirmedProject(), project = above.appendingPathComponent("app")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let env = guided.merging(["FD_GUIDE_ROOT": project.path]) { $1 }
        let r = HookRunner.run(.askGate, agent: .claude, stdin: fixture("pretooluse-askuserquestion", cwd: project), environment: env, cwd: project)
        XCTAssertEqual(r.stdout, Data())
    }

    /// codex's hook command is the same for every project (`CodexGuideHooks`), so it names the folder
    /// the thread works in as ".". Read as the hook's own folder, it would be the app-server's.
    func testADotMeansTheFolderInThePayload() throws {
        let above = try confirmedProject(), project = above.appendingPathComponent("app")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let env = guided.merging(["FD_GUIDE_ROOT": "."]) { $1 }
        func ask(in cwd: URL) -> Data {
            HookRunner.run(.askGate, agent: .codex, stdin: fixture("pretooluse-question", agent: .codex, cwd: cwd),
                           environment: env, cwd: URL(fileURLWithPath: "/")).stdout
        }
        XCTAssertEqual(ask(in: project), Data(), "the brief above is another project's")
        XCTAssertNotEqual(ask(in: above), Data())
    }

    /// The three checks in one tab: what it was launched as, then whether its project was switched off
    /// since, then the brief, no higher than its folder. Each came from its own change, and one that
    /// replaced another would leave its own test passing.
    func testATabIsGatedOnlyWhenItsRoleItsMarkerAndItsOwnBriefAllSaySo() throws {
        let project = try confirmedProject(), inner = project.appendingPathComponent("app")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        let markers = GuideOffMarker(folder: project.appendingPathComponent("state/guide-off"))
        func denied(root: URL, _ changes: [String: String] = [:]) -> Bool {
            let env = ["FD_GUIDED": "1", "FD_GUIDE_ROLE": "guide", "FD_GUIDE_ROOT": root.path,
                       "FD_GUIDE_OFF": markers.file(for: root.path).path].merging(changes) { $1 }
            return !HookRunner.run(.askGate, agent: .claude, stdin: fixture("pretooluse-askuserquestion", cwd: inner),
                                   environment: env, cwd: URL(fileURLWithPath: "/")).stdout.isEmpty
        }
        XCTAssertTrue(denied(root: project))
        XCTAssertFalse(denied(root: project, ["FD_GUIDED": "0"]))
        XCTAssertFalse(denied(root: project, ["FD_GUIDE_ROLE": "worker"]))
        XCTAssertFalse(denied(root: inner), "the brief is above this tab's project")
        try markers.write(for: project.path)
        XCTAssertFalse(denied(root: project))
        markers.clear(for: project.path)
        XCTAssertTrue(denied(root: project))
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
