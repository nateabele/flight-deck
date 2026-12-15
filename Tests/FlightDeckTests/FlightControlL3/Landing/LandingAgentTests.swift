import IntakeKit
import XCTest
@testable import FlightDeck

/// The Integrator's tab, with a store that only remembers what it was told.
@MainActor
final class LandingAgentTests: XCTestCase {
    private final class Desk {
        var now = Date(timeIntervalSince1970: 1_790_000_000)
        var opened: [(project: String, launch: LandingAgent.Launch, folder: String)] = []
        var delivered: [(session: UUID, text: String)] = []
        /// Every tab something was to be typed into, whether it took it or not.
        var typedAt: [UUID] = []
        var closed: [UUID] = []
        var status: [UUID: SessionStatus] = [:]
        var tabs: Set<UUID> = []
        var runs: [UUID: LandingRun] = [:]
        var route: ModelRef?
        /// What a tab looks like once it is open.
        var whenOpened: SessionStatus? = SessionStatus(activity: .idle)
        var refusesToOpen = false
        var takesPrompts = true
        var main = LandingPrompt.Side(), branch = LandingPrompt.Side()
        var tasks: [TaskDetail] = []
    }

    private var desk: Desk!
    private var root: URL!
    private let project = "/p/A"

    override func setUp() {
        desk = Desk()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("landing-agent-\(UUID().uuidString)")
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func agent() -> LandingAgent {
        let desk = desk!
        return LandingAgent(root: root, inputs: .init(
            open: { project, launch, folder in
                await Task.yield()
                guard !desk.refusesToOpen else { return nil }
                let id = UUID()
                desk.opened.append((project, launch, folder))
                desk.tabs.insert(id)
                desk.status[id] = desk.whenOpened
                return id
            },
            // As the app's: a prompt goes nowhere while no agent runs in the tab.
            deliver: { id, text in
                desk.typedAt.append(id)
                guard desk.takesPrompts, desk.status[id]?.activity == .idle else { return false }
                desk.delivered.append((id, text))
                return true
            },
            exists: { desk.tabs.contains($0) }, status: { desk.status[$0] },
            close: { desk.closed.append($0); desk.tabs.remove($0); desk.status[$0] = nil },
            route: { _ in desk.route }, run: { desk.runs[$0] },
            sides: { _, _ in (desk.main, desk.branch) }, tasks: { _ in desk.tasks }), now: { desk.now })
    }

    private func conflict(_ source: String = "5d41402abc4b2a76", in project: String = "/p/A") -> LandingRun {
        let run = LandingRun(project: project, intake: UUID(), swarm: UUID(), title: "History", branch: "fc/history-1a2b3c4d",
                             worktree: project + ".fc/history-1a2b3c4d", waves: [2], stage: .conflict, since: desk.now, startedAt: desk.now,
                             laneTip: source, source: source, mainTip: "7d793037a0760186", conflicts: ["a.swift"])
        desk.runs[run.id] = run
        return run
    }

    private func triage() -> LandingRun {
        var run = conflict()
        run.stage = .triage
        run.merge = "9e107d9d372bb682"
        desk.runs[run.id] = run
        return run
    }

    private func wait(minutes: Double) { desk.now += minutes * 60 }
    private var session: UUID { desk.delivered.last?.session ?? UUID() }

    private func askAboutAConflict(_ agent: LandingAgent, _ run: LandingRun, line: UInt = #line) async {
        let asked = await agent.ask(.conflict(["a.swift"]), run: run)
        XCTAssertTrue(asked, agent.refusal(project: run.project) ?? "", line: line)
    }

    /// The reminder is typed in a task of its own.
    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    // MARK: The tab

    func testItOpensInTheLandingWorktreeAsClaude() async {
        let agent = agent(), run = conflict()
        await askAboutAConflict(agent, run)
        XCTAssertEqual(desk.opened.map(\.project), [project])
        XCTAssertEqual(desk.opened.map(\.folder), ["/p/A.fc/_landing"])
        XCTAssertEqual(desk.opened.map(\.launch), [.claude])
        XCTAssertTrue(agent.isIntegrator(session, project: project))
        XCTAssertFalse(agent.isIntegrator(session, project: "/p/B"))
        XCTAssertFalse(agent.isIntegrator(UUID(), project: project))
    }

    func testARuleForTheKindChoosesTheAgent() async {
        desk.route = ModelRef(agent: .codex, model: "m", knobs: ["effort": "high"])
        await askAboutAConflict(agent(), conflict())
        XCTAssertEqual(desk.opened.map(\.launch), [.init(agent: .codex, overrides: LaunchOverrides(model: "m", knobs: ["effort": "high"]))])
    }

    /// agy's words are not read, so its `BLOCKED:` would go unseen, and nor is its trust screen.
    func testAnAgentWhoseWordsAreNotReadIsNotOpened() async {
        desk.route = ModelRef(agent: .gemini, model: "m")
        await askAboutAConflict(agent(), conflict())
        XCTAssertEqual(desk.opened.map(\.launch), [.claude])
    }

    func testOneTabPerProjectIsReused() async {
        let agent = agent()
        await askAboutAConflict(agent, conflict())
        let first = session
        await askAboutAConflict(agent, conflict("aaaaaaaaaaaaaaaa"))
        XCTAssertEqual(session, first)
        XCTAssertEqual(desk.opened.count, 1)
        await askAboutAConflict(agent, conflict(in: "/p/B"))
        XCTAssertNotEqual(session, first)
        XCTAssertEqual(desk.opened.map(\.project), ["/p/A", "/p/B"])
    }

    func testTwoQuestionsAtOnceOpenOneTab() async {
        let agent = agent(), one = conflict(), two = conflict("aaaaaaaaaaaaaaaa")
        async let a = agent.ask(.conflict(["a.swift"]), run: one)
        async let b = agent.ask(.conflict(["a.swift"]), run: two)
        let both = await [a, b]
        XCTAssertEqual(both, [true, true])
        XCTAssertEqual(desk.opened.count, 1)
        XCTAssertEqual(desk.delivered.count, 2)
    }

    func testAClosedTabIsOpenedAgain() async {
        let agent = agent()
        await askAboutAConflict(agent, conflict())
        let first = session
        desk.tabs.remove(first); desk.status[first] = nil
        await askAboutAConflict(agent, conflict("aaaaaaaaaaaaaaaa"))
        XCTAssertEqual(desk.opened.count, 2)
        XCTAssertNotEqual(session, first)
        XCTAssertFalse(agent.isIntegrator(first, project: project))
    }

    func testATabWhoseAgentHasEndedIsReplaced() async {
        let agent = agent()
        await askAboutAConflict(agent, conflict())
        let first = session
        desk.status[first] = nil
        await askAboutAConflict(agent, conflict("aaaaaaaaaaaaaaaa"))
        XCTAssertNotEqual(session, first)
        XCTAssertEqual(desk.opened.count, 2)
    }

    func testItIsFoundAgainAfterARestart() async {
        let run = conflict()
        await askAboutAConflict(agent(), run)
        let again = agent()
        XCTAssertTrue(again.isIntegrator(session, project: project))
        // The landing goes on where it was and asks again. The agent already has the question.
        await askAboutAConflict(again, run)
        XCTAssertEqual(desk.delivered.count, 1)
        await askAboutAConflict(again, conflict("aaaaaaaaaaaaaaaa"))
        XCTAssertEqual(desk.delivered.count, 2)
        XCTAssertEqual(desk.opened.count, 1)
    }

    func testAnUnreadableFileIsStartedAgain() async throws {
        let file = root.appendingPathComponent("landings/agents.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: file)
        await askAboutAConflict(agent(), conflict())
        XCTAssertTrue(agent().isIntegrator(session, project: project))
    }

    // MARK: The question

    func testAConflictCarriesBothSides() async {
        desk.main = .init(tasks: [TaskDetail(id: "A-12", title: "Cache", description: "", acceptance: "", status: "closed", assignee: nil)], plan: "/plans/a.md")
        desk.branch = .init(tasks: [TaskDetail(id: "A-31", title: "History", description: "", acceptance: "", status: "closed", assignee: nil)])
        let run = conflict()
        await askAboutAConflict(agent(), run)
        XCTAssertEqual(desk.delivered.last?.text, LandingPrompt.conflict(run, files: ["a.swift"], main: desk.main, branch: desk.branch))
    }

    func testAFailureCarriesTheEndOfEachLog() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let log = root.appendingPathComponent("1.log"), main = root.appendingPathComponent("main.log")
        try Data((1...200_000).map { "line \($0)\n" }.joined().utf8).write(to: log)
        try Data("main passed\n".utf8).write(to: main)
        desk.tasks = [TaskDetail(id: "A-31", title: "History", description: "", acceptance: "", status: "closed", assignee: nil)]
        let missing = root.appendingPathComponent("2.log")
        let asked = await agent().ask(.failed(logs: [log, missing], main: main, failures: ["t"], undecided: false), run: triage())
        XCTAssertTrue(asked)
        let text = try XCTUnwrap(desk.delivered.last?.text)
        for part in [log.path, missing.path, main.path, "| line 200000\n", "| main passed\n", "A-31", "--about 9e107d9d372b"] { XCTAssertTrue(text.contains(part), part) }
        XCTAssertFalse(text.contains("line 1\n"))
    }

    func testARunThatWaitsForNothingIsNotAsked() async {
        var run = conflict()
        run.stage = .testing
        let asked = await agent().ask(.conflict(["a.swift"]), run: run)
        XCTAssertFalse(asked)
        XCTAssertTrue(desk.opened.isEmpty)
    }

    func testAQuestionThatCannotBePutSaysWhy() async {
        let agent = agent(), run = conflict()
        desk.refusesToOpen = true
        var asked = await agent.ask(.conflict(["a.swift"]), run: run)
        XCTAssertFalse(asked)
        XCTAssertEqual(agent.refusal(project: project), "Flight Deck could not open a tab for the Integrator")
        desk.refusesToOpen = false
        desk.takesPrompts = false
        asked = await agent.ask(.conflict(["a.swift"]), run: run)
        XCTAssertFalse(asked)
        XCTAssertEqual(agent.refusal(project: project), "the Integrator's tab did not take the question")
        XCTAssertEqual(agent.pass(), [], "a question it never had is not waited for")
        desk.takesPrompts = true
        await askAboutAConflict(agent, run)
        XCTAssertNil(agent.refusal(project: project))
        XCTAssertEqual(desk.opened.count, 1)
    }

    // MARK: Folder trust

    /// Typed at that screen, the prompt's Return would choose "No, exit".
    func testNothingIsTypedAtATrustScreen() async {
        desk.whenOpened = SessionStatus(activity: .waiting, waitingFor: "folder trust")
        let agent = agent(), run = conflict()
        var asked = await agent.ask(.conflict(["a.swift"]), run: run)
        XCTAssertFalse(asked)
        XCTAssertEqual(agent.refusal(project: project), "the Integrator's tab asks whether you trust its folder. Answer it there, then retry")
        XCTAssertTrue(desk.typedAt.isEmpty)
        guard let tab = desk.tabs.first else { return XCTFail("no tab was opened") }
        desk.status[tab] = SessionStatus(activity: .idle)
        asked = await agent.ask(.conflict(["a.swift"]), run: run)
        XCTAssertTrue(asked)
        XCTAssertEqual(session, tab, "the tab you answered in")
    }

    func testATrustScreenWithAQuestionOpenIsReportedAtOnce() async {
        let agent = agent(), run = conflict()
        await askAboutAConflict(agent, run)
        desk.status[session] = SessionStatus(activity: .waiting, waitingFor: "folder trust")
        XCTAssertEqual(agent.pass(), [.init(run: run.id, reason: "the Integrator's tab asks whether you trust its folder. Answer it there, then retry")])
    }

    // MARK: Waiting

    func testASilentIntegratorIsNudgedOnceThenReported() async {
        let agent = agent(), run = conflict()
        await askAboutAConflict(agent, run)
        wait(minutes: 14.9)
        XCTAssertEqual(agent.pass(), [])
        await settle()
        XCTAssertEqual(desk.delivered.count, 1)
        wait(minutes: 0.1)
        XCTAssertEqual(agent.pass(), [])
        await settle()
        XCTAssertEqual(desk.delivered.count, 2)
        XCTAssertEqual(desk.delivered.last?.text, LandingPrompt.nudge(run))
        wait(minutes: 14.9)
        XCTAssertEqual(agent.pass(), [])
        await settle()
        XCTAssertEqual(desk.delivered.count, 2, "reminded once")
        wait(minutes: 0.1)
        XCTAssertEqual(agent.pass(), [.init(run: run.id, reason: "the Integrator gave no answer for 30 minutes")])
        wait(minutes: 60)
        XCTAssertEqual(agent.pass(), [], "reported once")
    }

    func testAnIntegratorAtWorkIsLeftAlone() async {
        let agent = agent()
        await askAboutAConflict(agent, conflict())
        desk.status[session] = SessionStatus(activity: .busy)
        wait(minutes: 90)
        XCTAssertEqual(agent.pass(), [])
        desk.status[session] = SessionStatus(activity: .idle)
        wait(minutes: 14)
        XCTAssertEqual(agent.pass(), [], "the wait starts when it stops")
        await settle()
        XCTAssertEqual(desk.delivered.count, 1)
    }

    /// Text typed at a dialog would answer it.
    func testATabThatWaitsForYouIsNotRemindedAndIsReported() async {
        let agent = agent(), run = conflict()
        await askAboutAConflict(agent, run)
        desk.status[session] = SessionStatus(activity: .waiting, waitingFor: "permission prompt")
        wait(minutes: 20)
        XCTAssertEqual(agent.pass(), [])
        await settle()
        XCTAssertEqual(desk.delivered.count, 1)
        wait(minutes: 10)
        XCTAssertEqual(agent.pass(), [.init(run: run.id, reason: "the Integrator's tab has waited 30 minutes for you")])
    }

    func testAnAnsweredQuestionIsNotWaitedFor() async {
        let agent = agent()
        var run = conflict()
        await askAboutAConflict(agent, run)
        run.stage = .testing
        desk.runs[run.id] = run
        wait(minutes: 60)
        XCTAssertEqual(agent.pass(), [])
        run.stage = .conflict
        run.source = "bbbbbbbbbbbbbbbb"
        desk.runs[run.id] = run
        XCTAssertEqual(agent.pass(), [], "a later question of the same landing is not this one")
        await settle()
        XCTAssertEqual(desk.delivered.count, 1)
    }

    func testATabClosedBeforeItAnsweredIsReported() async {
        let agent = agent(), run = conflict()
        await askAboutAConflict(agent, run)
        desk.tabs.remove(session)
        XCTAssertEqual(agent.pass(), [.init(run: run.id, reason: "the Integrator's tab was closed before it answered")])
        XCTAssertFalse(agent.isIntegrator(session, project: project))
    }

    /// The app saw none of the work that was done while it was closed.
    func testARestartStartsTheWaitAgainAndKeepsTheReminder() async {
        let run = conflict(), first = agent()
        await askAboutAConflict(first, run)
        wait(minutes: 15)
        XCTAssertEqual(first.pass(), [])
        await settle()
        wait(minutes: 600)
        let again = agent()
        XCTAssertEqual(again.pass(), [])
        wait(minutes: 20)
        XCTAssertEqual(again.pass(), [])
        await settle()
        XCTAssertEqual(desk.delivered.count, 2, "the question and one reminder")
        wait(minutes: 10)
        XCTAssertEqual(again.pass().map(\.run), [run.id])
    }

    // MARK: BLOCKED:

    func testABlockedIntegratorHaltsTheLanding() async {
        let agent = agent(), run = conflict()
        await askAboutAConflict(agent, run)
        desk.status[session] = SessionStatus(activity: .busy)
        agent.heard([.blocked("main drops the table that the branch reads")], from: session)
        XCTAssertEqual(agent.pass(), [], "its turn has not ended")
        desk.status[session] = SessionStatus(activity: .idle)
        let stopped = agent.pass()
        XCTAssertEqual(stopped, [.init(run: run.id, reason: "the Integrator cannot settle it: main drops the table that the branch reads")])
        let halted = LandingPolicy.next(run, .failed(stopped.first?.reason ?? ""), at: desk.now)
        XCTAssertEqual(halted.stage, .halted)
        XCTAssertEqual(halted.reason, stopped.first?.reason)
        XCTAssertEqual(agent.pass(), [], "reported once")
    }

    func testABlockSurvivesARestart() async {
        let run = conflict(), first = agent()
        await askAboutAConflict(first, run)
        first.heard([.blocked("why")], from: session)
        XCTAssertEqual(agent().pass().map(\.run), [run.id])
    }

    func testALongBlockIsCutForTheCard() async throws {
        let agent = agent()
        await askAboutAConflict(agent, conflict())
        agent.heard([.blocked("a\u{1B}b" + String(repeating: "x", count: 5000))], from: session)
        let reason = try XCTUnwrap(agent.pass().first?.reason)
        XCTAssertTrue(reason.hasPrefix("the Integrator cannot settle it: a?bxxx"), reason)
        XCTAssertLessThan(reason.count, 450)
    }

    func testABlockItWentPastIsNoBlock() async {
        let agent = agent()
        await askAboutAConflict(agent, conflict())
        agent.heard([.blocked("why")], from: session)
        agent.heard([.spoke], from: session)
        XCTAssertEqual(agent.pass(), [])
    }

    func testOnlyTheIntegratorWithAQuestionIsHeard() async {
        let agent = agent()
        await askAboutAConflict(agent, conflict())
        agent.heard([.blocked("another tab's trouble")], from: UUID())
        XCTAssertEqual(agent.pass(), [])
        desk.runs = [:]
        XCTAssertEqual(agent.pass(), [])
        agent.heard([.blocked("talking to you")], from: session)
        await askAboutAConflict(agent, conflict("aaaaaaaaaaaaaaaa"))
        XCTAssertEqual(agent.pass(), [], "said before this question")
    }

    // MARK: Closing

    func testItClosesWithTheLastLaneAndNotWhileBusy() async {
        let agent = agent()
        var run = conflict()
        await askAboutAConflict(agent, run)
        let tab = session
        run.stage = .landed
        desk.runs[run.id] = run
        desk.status[tab] = SessionStatus(activity: .busy)
        agent.retire(project: project)
        XCTAssertEqual(agent.pass(), [])
        XCTAssertTrue(desk.closed.isEmpty)
        desk.status[tab] = SessionStatus(activity: .waiting, waitingFor: "permission prompt")
        XCTAssertEqual(agent.pass(), [])
        XCTAssertTrue(desk.closed.isEmpty)
        desk.status[tab] = SessionStatus(activity: .idle)
        XCTAssertEqual(agent.pass(), [])
        XCTAssertEqual(desk.closed, [tab])
        XCTAssertFalse(agent.isIntegrator(tab, project: project))
    }

    func testAnIdleTabClosesAtOnce() async {
        let agent = agent()
        let run = conflict()
        await askAboutAConflict(agent, run)
        desk.runs[run.id] = nil
        agent.retire(project: project)
        XCTAssertEqual(desk.closed, [session])
        agent.retire(project: project)
        XCTAssertEqual(desk.closed.count, 1)
    }

    func testATabThatIsNeededAgainStaysOpen() async {
        let agent = agent()
        let run = conflict()
        await askAboutAConflict(agent, run)
        desk.runs[run.id] = nil
        desk.status[session] = SessionStatus(activity: .busy)
        agent.retire(project: project)
        desk.status[session] = SessionStatus(activity: .idle)
        await askAboutAConflict(agent, conflict("aaaaaaaaaaaaaaaa"))
        XCTAssertEqual(agent.pass(), [])
        XCTAssertTrue(desk.closed.isEmpty)
        XCTAssertEqual(desk.opened.count, 1)
    }
}
