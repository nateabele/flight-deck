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
        /// Opens a tab that is not where it should be.
        var opensElsewhere = false
        var ended: Set<UUID> = []
        var codexHasFullAccess = false
        /// While set, a prompt stays on its way until `arrive`.
        var holds = false
        var held: [CheckedContinuation<Bool, Never>] = []
        var takesPrompts = true
        var main = LandingPrompt.Side(), branch = LandingPrompt.Side()
        var tasks: [TaskDetail] = []
        var told: [(session: UUID, text: String)] = []
        var hearsApp = true
        /// Tabs in the landing folder that the agent did not open.
        var others: [UUID] = []
        var names: [UUID: String] = [:]
        var active: [UUID: Date] = [:]
    }

    private var desk: Desk!
    private var root: URL!
    private let project = "/p/A"

    override func setUp() async throws {
        desk = Desk()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("landing-agent-\(UUID().uuidString)")
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func agent() -> LandingAgent {
        let desk = desk!
        let agent = LandingAgent(root: root, inputs: .init(
            open: { project, launch, folder in
                await Task.yield()
                guard !desk.refusesToOpen else { return nil }
                let id = UUID()
                desk.opened.append((project, launch, folder))
                if !desk.opensElsewhere { desk.tabs.insert(id) }
                desk.status[id] = desk.whenOpened
                return id
            },
            // As the app's: a prompt goes nowhere while no agent runs in the tab.
            deliver: { id, text in
                desk.typedAt.append(id)
                if desk.holds {
                    guard await withCheckedContinuation({ desk.held.append($0) }) else { return false }
                }
                guard desk.takesPrompts, desk.status[id]?.activity == .idle else { return false }
                desk.delivered.append((id, text))
                return true
            },
            exists: { desk.tabs.contains($0) }, ended: { desk.ended.contains($0) }, status: { desk.status[$0] },
            tell: { id, text in
                guard desk.hearsApp else { return false }
                desk.told.append((id, text))
                return true
            },
            tabs: { _ in desk.others }, name: { desk.names[$0] }, lastActive: { desk.active[$0] },
            close: { desk.closed.append($0); desk.tabs.remove($0); desk.status[$0] = nil },
            route: { _ in desk.route }, codexHasFullAccess: { _ in desk.codexHasFullAccess }, readable: { _ in ["/state/gates"] }, run: { desk.runs[$0] },
            sides: { _, _ in (desk.main, desk.branch) }, tasks: { _ in desk.tasks }), now: { desk.now })
        agent.load()
        return agent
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

    /// Until a prompt is on its way to a tab.
    private func untilHeld(line: UInt = #line) async {
        for _ in 0..<1000 where desk.held.isEmpty { await Task.yield() }
        XCTAssertFalse(desk.held.isEmpty, "nothing was typed", line: line)
    }

    private func arrive(_ taken: Bool = true) {
        desk.holds = false
        let held = desk.held
        desk.held = []
        held.forEach { $0.resume(returning: taken) }
    }

    private let claude = LandingAgent.Launch(agent: .claude, overrides: LaunchOverrides(model: nil, knobs: [:]), readable: ["/state/gates"])

    /// The reminder is typed in a task of its own.
    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    // MARK: The tab

    func testItOpensInTheLandingWorktreeAsClaude() async {
        let agent = agent(), run = conflict()
        await askAboutAConflict(agent, run)
        XCTAssertEqual(desk.opened.map(\.project), [project])
        XCTAssertEqual(desk.opened.map(\.folder), ["/p/A.fc/_landing"])
        XCTAssertEqual(desk.opened.map(\.launch), [claude])
        XCTAssertTrue(agent.isIntegrator(session, project: project))
        XCTAssertFalse(agent.isIntegrator(session, project: "/p/B"))
        XCTAssertFalse(agent.isIntegrator(UUID(), project: project))
    }

    func testARuleForTheKindChoosesTheAgent() async {
        desk.route = ModelRef(agent: .grok, model: "m", knobs: ["effort": "high"])
        await askAboutAConflict(agent(), conflict())
        XCTAssertEqual(desk.opened.map(\.launch), [.init(agent: .grok, overrides: LaunchOverrides(model: "m", knobs: ["effort": "high"]))])
    }

    /// agy's words are not read, so its `BLOCKED:` would go unseen, and nor is its trust screen.
    func testAnAgentWhoseWordsAreNotReadIsNotOpened() async {
        desk.route = ModelRef(agent: .gemini, model: "m")
        await askAboutAConflict(agent(), conflict())
        XCTAssertEqual(desk.opened.map(\.launch), [claude])
    }

    /// Any other sandbox keeps the git folder read-only, so `git add` would fail.
    func testCodexIsOpenedOnlyWithFullAccess() async {
        desk.route = ModelRef(agent: .codex, model: "m")
        await askAboutAConflict(agent(), conflict())
        desk.codexHasFullAccess = true
        await askAboutAConflict(agent(), conflict(in: "/p/B"))
        XCTAssertEqual(desk.opened.map(\.launch), [claude, .init(agent: .codex, overrides: LaunchOverrides(model: "m", knobs: [:]))])
    }

    func testAClaudeFromARuleCanReadTheLogsToo() async {
        desk.route = ModelRef(agent: .claude, model: "m")
        await askAboutAConflict(agent(), conflict())
        XCTAssertEqual(desk.opened.map(\.launch.readable), [["/state/gates"]])
        XCTAssertEqual(desk.opened.map(\.launch.overrides.model), ["m"])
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

    /// Its shell takes no prompt, and trying costs two minutes.
    func testAnAgentKnownToHaveEndedIsReplacedAtOnce() async {
        let agent = agent(), run = conflict()
        await askAboutAConflict(agent, run)
        let first = session
        desk.status[first] = nil
        desk.ended = [first]
        await askAboutAConflict(agent, run)
        XCTAssertNotEqual(session, first, "the same question, for an agent that can answer it")
        XCTAssertEqual(desk.typedAt.filter { $0 == first }.count, 1)
    }

    func testATabInTheWrongPlaceIsClosedAndRetryHasALimit() async {
        let agent = agent(), run = conflict()
        desk.opensElsewhere = true
        for count in 1...6 {
            let asked = await agent.ask(.conflict(["a.swift"]), run: run)
            XCTAssertFalse(asked)
            XCTAssertEqual(desk.opened.count, min(count, 3))
            XCTAssertEqual(desk.closed.count, min(count, 3), "none is left open")
            XCTAssertEqual(agent.refusal(project: project), count <= 3 ? "the Integrator's tab did not open in the landing folder"
                : "3 tabs for the Integrator took no question in the last hour. See why its agent does not start, then retry later")
        }
        XCTAssertTrue(desk.typedAt.isEmpty)
        desk.opensElsewhere = false
        wait(minutes: 61)
        await askAboutAConflict(agent, run)
    }

    /// An agent that ends as soon as it starts.
    func testTabsWhoseAgentNeverStartsHaveALimit() async {
        let agent = agent(), run = conflict()
        desk.whenOpened = nil
        for _ in 1...6 {
            let asked = await agent.ask(.conflict(["a.swift"]), run: run)
            XCTAssertFalse(asked)
            desk.ended = desk.tabs
        }
        XCTAssertEqual(desk.opened.count, 3)
    }

    func testTabsThatTookAQuestionDoNotCount() async {
        let agent = agent()
        for n in 1...6 {
            await askAboutAConflict(agent, conflict("\(n)aaaaaaaaaaaaaaa"))
            desk.tabs = []
        }
        XCTAssertEqual(desk.opened.count, 6)
    }

    func testAnEntryThatCannotBeReadDoesNotLoseTheOthers() async throws {
        let one = UUID(), two = UUID(), three = UUID(), run = conflict(in: "/p/C")
        desk.tabs = [one, two, three]
        desk.status = [three: SessionStatus(activity: .idle)]
        let file = root.appendingPathComponent("landings/agents.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"projects":{"/p/A":{"session":"\(one)"},"/p/B":{"session":7},"/p/D":{"question":{}},
        "/p/E":{"session":"\(two)","question":{"run":"no"},"retiring":false},
        "/p/C":{"session":"\(three)","question":{"run":"\(run.id)","about":"\(run.question ?? "")","new":1}}}}
        """.utf8).write(to: file)
        let agent = agent()
        XCTAssertTrue(agent.isIntegrator(one, project: "/p/A"))
        XCTAssertTrue(agent.isIntegrator(two, project: "/p/E"))
        XCTAssertTrue(agent.isIntegrator(three, project: "/p/C"))
        await askAboutAConflict(agent, run)
        XCTAssertTrue(desk.typedAt.isEmpty, "its question is still open")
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

    // MARK: A question on its way

    func testWhatIsSaidBeforeTheQuestionArrivesIsNoAnswer() async {
        let agent = agent(), first = conflict()
        await askAboutAConflict(agent, first)
        let tab = session, run = conflict("aaaaaaaaaaaaaaaa")
        desk.holds = true
        async let asked = agent.ask(.conflict(["a.swift"]), run: run)
        await untilHeld()
        agent.heard([.blocked("about the question before")], from: tab)
        XCTAssertEqual(agent.pass(), [])
        desk.status[tab] = SessionStatus(activity: .waiting, waitingFor: "folder trust")
        XCTAssertEqual(agent.pass(), [], "ask itself says so")
        desk.status[tab] = SessionStatus(activity: .idle)
        wait(minutes: 45)
        XCTAssertEqual(agent.pass(), [])
        agent.retire(project: project)
        XCTAssertEqual(agent.pass(), [])
        XCTAssertTrue(desk.closed.isEmpty, "it is about to get a question")
        arrive()
        let wasAsked = await asked
        XCTAssertTrue(wasAsked)
        XCTAssertEqual(agent.pass(), [], "the wait starts when it has the question")
        XCTAssertTrue(desk.closed.isEmpty)
        agent.heard([.blocked("about this one")], from: tab)
        XCTAssertEqual(agent.pass(), [.init(run: run.id, reason: "the Integrator cannot settle it: about this one")])
    }

    func testAQuestionThatIsOverWhenItArrivesIsTakenBack() async {
        let agent = agent()
        for change in [{ $0.stage = .halted }, { $0.mainTip = "1111111111111111" }] as [(inout LandingRun) -> Void] {
            let asking = conflict(), before = desk.delivered.count
            desk.holds = true
            async let asked = agent.ask(.conflict(["a.swift"]), run: asking)
            await untilHeld()
            change(&desk.runs[asking.id]!)
            arrive()
            let wasAsked = await asked
            XCTAssertFalse(wasAsked)
            XCTAssertEqual(agent.refusal(project: project), "the question was over before the Integrator had it")
            XCTAssertEqual(desk.delivered.dropFirst(before).map(\.text).last, LandingPrompt.over(asking))
            XCTAssertEqual(desk.delivered.count, before + 2)
            agent.heard([.blocked("late")], from: session)
            wait(minutes: 180)
            XCTAssertEqual(agent.pass(), [])
        }
    }

    /// It never had it, so there is nothing to take back, and no reason to open another tab.
    func testAQuestionThatIsOverAndDidNotArriveIsDropped() async {
        let agent = agent()
        await askAboutAConflict(agent, conflict())
        let run = conflict("aaaaaaaaaaaaaaaa")
        desk.holds = true
        async let asked = agent.ask(.conflict(["a.swift"]), run: run)
        await untilHeld()
        desk.runs[run.id]?.stage = .halted
        desk.status[session] = nil
        arrive(false)
        let wasAsked = await asked
        XCTAssertFalse(wasAsked)
        XCTAssertEqual(agent.refusal(project: project), "the question was over before the Integrator had it")
        XCTAssertEqual(desk.delivered.count, 1)
        XCTAssertEqual(desk.opened.count, 1)
    }

    /// The tab of a question that is over is not typed at at all.
    func testAQuestionThatIsOverBeforeItIsTypedIsNotTyped() async {
        let run = conflict()
        desk.runs[run.id]?.stage = .halted
        let asked = await agent().ask(.conflict(["a.swift"]), run: run)
        XCTAssertFalse(asked)
        XCTAssertTrue(desk.typedAt.isEmpty)
        XCTAssertTrue(desk.opened.isEmpty)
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

    /// It can answer between the pass and the typing.
    func testAnAnswerJustBeforeTheReminderStopsIt() async {
        let agent = agent(), run = conflict()
        await askAboutAConflict(agent, run)
        wait(minutes: 15)
        XCTAssertEqual(agent.pass(), [])
        desk.runs[run.id]?.stage = .testing
        await settle()
        XCTAssertEqual(desk.delivered.count, 1)
    }

    func testAQuestionIsOpenForTwoHoursAtMostBusyOrNot() async {
        let agent = agent(), run = conflict()
        await askAboutAConflict(agent, run)
        desk.status[session] = SessionStatus(activity: .busy)
        for _ in 1...11 {
            wait(minutes: 10)
            XCTAssertEqual(agent.pass(), [])
        }
        wait(minutes: 10)
        XCTAssertEqual(agent.pass(), [.init(run: run.id, reason: "the Integrator gave no answer for 2 hours")])
        XCTAssertEqual(agent.pass(), [])
    }

    func testARestartDoesNotExtendTheTwoHours() async {
        let run = conflict(), first = agent()
        await askAboutAConflict(first, run)
        desk.status[session] = SessionStatus(activity: .busy)
        wait(minutes: 119)
        XCTAssertEqual(first.pass(), [])
        let again = agent()
        XCTAssertEqual(again.pass(), [])
        await askAboutAConflict(again, run)
        wait(minutes: 1)
        XCTAssertEqual(again.pass(), [.init(run: run.id, reason: "the Integrator gave no answer for 2 hours")])
    }

    func testAnAgentThatEndedIsReportedAtTheNextPass() async {
        let agent = agent(), run = conflict()
        await askAboutAConflict(agent, run)
        desk.status[session] = nil
        XCTAssertEqual(agent.pass(), [], "not known yet, as after the app starts")
        desk.ended = [session]
        XCTAssertEqual(agent.pass(), [.init(run: run.id, reason: "the Integrator's agent ended before it answered")])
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
        wait(minutes: 60)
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

    /// An Integrator that says WAITING: is not at work, it is not given up at once, the limits of 15 and 30 minutes
    /// count as for a silent one, and the card says what it waits for.
    func testAnIntegratorThatWaitsIsNotAtWorkAndKeepsTheLimits() async {
        let agent = agent(), run = conflict()
        await askAboutAConflict(agent, run)
        agent.heard([.waiting("fd-12 to land")], from: session)
        XCTAssertNil(agent.atWork(project: project), "idle, and no message is on its way")
        XCTAssertEqual(agent.pass(), [], "not at once")
        wait(minutes: 15)
        XCTAssertEqual(agent.pass(), [])
        await settle()
        XCTAssertEqual(desk.delivered.last?.text, LandingPrompt.nudge(run), "the nudge at 15 minutes")
        wait(minutes: 15)
        XCTAssertEqual(agent.pass(), [.init(run: run.id, reason: "the Integrator gave no answer for 30 minutes. It said that it waits: fd-12 to land")])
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

    func testARetiredTabWhoseAgentEndedIsForgotten() async {
        let agent = agent(), run = conflict()
        await askAboutAConflict(agent, run)
        desk.runs[run.id] = nil
        desk.status[session] = nil
        agent.retire(project: project)
        XCTAssertEqual(agent.pass(), [])
        XCTAssertTrue(agent.isIntegrator(session, project: project), "not known yet")
        desk.ended = [session]
        XCTAssertEqual(agent.pass(), [])
        XCTAssertFalse(agent.isIntegrator(session, project: project))
        XCTAssertFalse(self.agent().isIntegrator(session, project: project), "nor after a restart")
        XCTAssertTrue(desk.closed.isEmpty)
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

    // MARK: After a question

    /// The landing was stopped, halted or turned off while the agent worked on its answer.
    func testAQuestionThatEndsWithNoAnswerIsToldOnce() async {
        let agent = agent(), run = conflict()
        await askAboutAConflict(agent, run)
        desk.status[session] = SessionStatus(activity: .busy)
        desk.runs[run.id] = nil
        desk.hearsApp = false
        _ = agent.pass(); await settle()
        XCTAssertEqual(desk.told.count, 0)
        desk.hearsApp = true
        // Also over a restart.
        let next = self.agent()
        for _ in 0..<3 { _ = next.pass(); await settle() }
        XCTAssertEqual(desk.told.map(\.session), [session])
        XCTAssertEqual(desk.told.first?.text, LandingPrompt.over(run))
    }

    func testOneThatGaveUpIsToldToo() async {
        let agent = agent(), run = conflict()
        await askAboutAConflict(agent, run)
        desk.status[session] = SessionStatus(activity: .busy)
        wait(minutes: 121)
        XCTAssertEqual(agent.pass().count, 1)
        await settle()
        XCTAssertEqual(desk.told.count, 1)
    }

    func testOneThatAnsweredIsNotTold() async {
        let agent = agent(), run = conflict()
        await askAboutAConflict(agent, run)
        agent.answered(project: project)
        desk.runs[run.id]?.stage = .testing
        _ = agent.pass(); await settle()
        XCTAssertEqual(desk.told.count, 0)
    }

    func testTheNextQuestionSaysItInstead() async {
        let agent = agent(), run = conflict()
        await askAboutAConflict(agent, run)
        desk.runs[run.id] = nil
        desk.hearsApp = false
        _ = agent.pass(); await settle()
        await askAboutAConflict(agent, conflict("b026324c6904b2a9"))
        desk.hearsApp = true
        _ = agent.pass(); await settle()
        XCTAssertEqual(desk.told.count, 0)
    }

    func testWhoIsAtWorkInTheFolder() async {
        let agent = agent()
        XCTAssertNil(agent.atWork(project: project))
        await askAboutAConflict(agent, conflict())
        let tab = session
        desk.names[tab] = "Integrator 2"
        XCTAssertNil(agent.atWork(project: project), "idle")
        for status in [SessionStatus(activity: .busy), SessionStatus(activity: .waiting, waitingFor: "permission")] {
            desk.status[tab] = status
            XCTAssertEqual(agent.atWork(project: project), .init(session: tab, name: "Integrator 2"))
        }
        desk.status[tab] = SessionStatus(activity: .waiting, waitingFor: "folder trust")
        XCTAssertNil(agent.atWork(project: project), "it has not begun")
        // Right after a start of the app nobody knows yet.
        desk.status[tab] = nil
        let next = self.agent()
        XCTAssertNotNil(next.atWork(project: project))
        wait(minutes: 3)
        XCTAssertNil(next.atWork(project: project))
        desk.ended = [tab]
        desk.status[tab] = SessionStatus(activity: .busy)
        XCTAssertNil(next.atWork(project: project))
        // One that no file names any more.
        let lost = UUID()
        desk.others = [lost]; desk.tabs.insert(lost); desk.status[lost] = SessionStatus(activity: .busy)
        XCTAssertEqual(next.atWork(project: project)?.session, lost)
    }

    /// Told in the middle of the next branch's tests, an idle tab would begin a turn under them. So the folder is
    /// in use until it was told and had a minute to begin.
    func testATabThatIsStillToBeToldUsesTheFolder() async {
        let agent = agent(), run = conflict()
        await askAboutAConflict(agent, run)
        let tab = session
        desk.runs[run.id] = nil
        desk.hearsApp = false
        XCTAssertEqual(agent.atWork(project: project)?.session, tab, "before the next pass has seen it")
        _ = agent.pass()
        await settle()
        XCTAssertEqual(agent.atWork(project: project)?.session, tab)
        desk.hearsApp = true
        _ = agent.pass()
        XCTAssertEqual(agent.atWork(project: project)?.session, tab, "on its way")
        await settle()
        XCTAssertEqual(desk.told.map(\.session), [tab])
        XCTAssertEqual(agent.atWork(project: project)?.session, tab, "it is about to begin")
        wait(minutes: 1.1)
        XCTAssertNil(agent.atWork(project: project))
        // A turn that began and ended since.
        let since = desk.now
        XCTAssertNil(agent.wasAtWork(project: project, since: since))
        wait(minutes: 1)
        desk.active[tab] = desk.now
        XCTAssertEqual(agent.wasAtWork(project: project, since: since)?.session, tab)
        XCTAssertNil(agent.wasAtWork(project: project, since: desk.now + 1))
    }

    /// No landing of the project may wait for ever for a tab that takes no message.
    func testAnIdleTabThatTakesNoMessageIsClosed() async {
        let agent = agent(), run = conflict()
        await askAboutAConflict(agent, run)
        let tab = session
        desk.runs[run.id] = nil
        desk.hearsApp = false
        for _ in 0..<2 { _ = agent.pass(); await settle() }
        XCTAssertEqual(desk.closed, [])
        _ = agent.pass(); await settle()
        XCTAssertEqual(desk.closed, [tab])
        XCTAssertNil(agent.atWork(project: project))
    }

    /// The store stamps every restored tab when its first status arrives. That is no turn.
    func testARestoredTabsFirstStatusIsNoTurn() {
        let agent = agent(), tab = UUID()
        desk.others = [tab]
        let since = desk.now
        wait(minutes: 5)
        desk.tabs.insert(tab)
        desk.status[tab] = SessionStatus(activity: .idle)
        desk.active[tab] = desk.now
        XCTAssertNil(agent.wasAtWork(project: project, since: since))
        wait(minutes: 1)
        desk.active[tab] = desk.now
        XCTAssertEqual(agent.wasAtWork(project: project, since: since)?.session, tab)
    }

    /// For 120 s a tab with no status yet may work, and that must not be held against a run of tests.
    func testNoStatusYetIsNoWorkForARun() {
        let agent = agent(), tab = UUID()
        desk.tabs.insert(tab)
        desk.others = [tab]
        XCTAssertEqual(agent.atWork(project: project)?.session, tab)
        XCTAssertNil(agent.atWorkForSure(project: project))
    }

    /// The app that this one takes over from can still ask, until it is gone.
    func testTheFileIsReadOnlyOnceLoaded() async {
        let old = agent()
        let inputs = LandingAgent(root: root, inputs: .init(
            open: { _, _, _ in nil }, deliver: { _, _ in false }, exists: { _ in true }, ended: { _ in false }, status: { _ in nil }, close: { _ in },
            route: { _ in nil }, codexHasFullAccess: { _ in false }, readable: { _ in [] }, run: { _ in nil }, sides: { _, _ in (.init(), .init()) }, tasks: { _ in [] }))
        await askAboutAConflict(old, conflict())
        XCTAssertFalse(inputs.isIntegrator(session, project: project))
        inputs.load()
        XCTAssertTrue(inputs.isIntegrator(session, project: project), "opened after the new app began")
    }
}
