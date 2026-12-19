import FleetKit
import GuideKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// The gate through the real store, prompt service and readers.
@MainActor
final class GuideGateWiringTests: XCTestCase {
    private final class NoticeSpy: Notifying {
        var bodies: [String] = []
        func requestAuthorization() {}
        func notify(sessionID: UUID, title: String, subtitle: String, body: String) { bodies.append(body) }
        func withdraw(sessionID: UUID) {}
    }

    /// Runs in the gate's wait, where the agent would be getting on with it.
    private final class Pause {
        var during: () -> Void = {}
        /// Keeps the gate waiting, and so holding the person's notification.
        var holds = false
    }

    private final class MemoryPreferences: PreferencesPersisting {
        func load() -> Preferences? { nil }
        func save(_ preferences: Preferences) {}
    }

    private var root: URL!
    private var project: URL { root.appendingPathComponent("project", isDirectory: true) }
    private var keep: [AnyObject] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("guide-gate-\(UUID().uuidString)", isDirectory: true)
        for folder in ["project/.guide", "project/src/lib", "agy/conversations", "transcripts"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let guide = GuideProject(root: project)
        try Data("# Direction\n".utf8).write(to: guide.briefURL)
        try Brief.confirm(in: guide, via: "test", now: Date())
    }

    override func tearDown() {
        keep = []
        try? FileManager.default.removeItem(at: root)
    }

    private struct Fixture {
        let store: SessionStore
        let prompts: PromptService
        let seams: StoreGuideGateSeams
        let gate: GuideGate
        let spy: SpyInjector
        let notices: NoticeSpy
        let pause: Pause
        let tab: UUID

        @MainActor func commit(_ activity: SessionActivity) async {
            store.applyRegistryForTesting([tab: SessionStatus(activity: activity)])
            await gate.settle()
        }
        @MainActor var queue: [String] { store.promptQueue[tab]?.map(\.text) ?? [] }
    }

    private func standUp(_ agent: AgentID = .claude, reply: String? = nil, transcript: [String] = []) -> Fixture {
        let store = SessionStore(provider: nil, persistence: nil, preferences: PreferencesStore(persistence: MemoryPreferences()))
        store.preferences?.guideMode = .guided
        store.transcriptsRootOverride = root.appendingPathComponent("transcripts")
        store.geminiPaths = GeminiPaths(root: root.appendingPathComponent("agy"))
        store.promptLifecycleSink = { _ in }
        store.answerAbortSink = { _ in }
        store.injectionSettle = { $0() }
        store.installHomeGuideSkills = { _, _ in true }   // never the real agent homes
        let spy = SpyInjector()
        store.injectorOverride = spy
        let prompts = PromptService(store: store)
        prompts.lifecycleSink = { _ in }
        let lines = transcript.enumerated().map { SourceLine(offset: $0.offset * 1000, text: $0.element) }
        prompts.tail = { _, _ in (lines, false) }
        store.openPromptProbe = { [weak prompts] in prompts?.polledOpenPrompt(inSession: $0)?.map(\.callID) }
        store.openPromptAgentProbe = { [weak prompts] in prompts?.openPromptAgent(inSession: $0) }
        let timeline = TimelineService(store: store)
        let items = reply.map { [Self.item(.userTurn, "Build it"), Self.item(.assistantText, $0)] } ?? []
        timeline.reader = { session, _, _, _, _, _ in
            .success(TimelinePage(session: session, items: items, start: 0, end: 1, hasMore: false, reset: false))
        }
        let seams = StoreGuideGateSeams(store: store, prompts: prompts, timeline: timeline)
        seams.transcript = { _ in [] }
        let pause = Pause()
        let gate = GuideGate(seams: seams, pause: {
            pause.during()
            while pause.holds, !Task.isCancelled { await Task.yield() }
        })
        let notices = NoticeSpy()
        store.notifier = notices
        store.appIsActive = { false }
        store.guideGate = gate
        let tab = store.newSession(in: project, agent: agent).id
        spy.events.removeAll()
        keep += [store, prompts, timeline, spy]
        return Fixture(store: store, prompts: prompts, seams: seams, gate: gate, spy: spy, notices: notices, pause: pause, tab: tab)
    }

    private var p: String { project.path }

    /// As for a tab in the project.
    private func decide(_ calls: [PendingToolCall]) -> PolicyDecision? {
        GuideGate.decide(calls, in: GuideWorkspace(root: p, directory: p))
    }

    private nonisolated static func item(_ kind: TimelineItem.Kind, _ text: String, isError: Bool = false) -> TimelineItem {
        TimelineItem(id: UUID().uuidString, kind: kind, status: .complete, body: .init(text: text, isError: isError), at: nil)
    }

    private static let offer = GuideGate.followUpPrefix + TurnJudge.reasons[.offer]!

    // MARK: A turn's end

    func testAnOfferIsAnsweredInTheTabsOwnTerminal() async {
        let f = standUp(reply: "Built it. Want me to deploy?")
        await f.commit(.busy)
        await f.commit(.idle)
        XCTAssertEqual(f.spy.sent, [Self.offer])
        XCTAssertEqual(f.spy.events.last, .ret)
    }

    func testADevelopersProjectIsUntouched() async {
        let f = standUp(reply: "Built it. Want me to deploy?")
        f.store.preferences?.guideMode = .developer
        await f.commit(.busy)
        await f.commit(.idle)
        XCTAssertEqual(f.spy.events, [])
    }

    /// Flight Deck's own `/reload-plugins` looks like a turn, and the reply before it was judged already.
    func testAPluginReloadIsNotATurn() async {
        let f = standUp(reply: "Want me to deploy?")
        await f.commit(.idle)
        f.store.pluginReloadSentForTesting(f.tab)
        await f.commit(.busy)
        await f.commit(.idle)
        XCTAssertEqual(f.spy.sent, [])
    }

    /// A draft spanning rows holds the queue. The person then sends it.
    func testAFollowUpHeldByADraftNeverFollowsThePersonsMessage() async {
        let f = standUp(reply: "Want me to deploy?")
        f.spy.typeDraft(["half a thought", "and the rest"])
        await f.commit(.busy)
        await f.commit(.idle)
        XCTAssertEqual(f.queue, [Self.offer])
        await f.commit(.busy)
        XCTAssertEqual(f.queue, [], "sent at the desk")

        f.seams.transcript = { [line = claudeUser("half a thought", origin: "human")] _ in [SourceLine(offset: 0, text: line)] }
        await f.commit(.idle)
        XCTAssertEqual(f.queue, [Self.offer])
        XCTAssertEqual(f.store.submitPrompt("Deploy to staging", token: UUID(), to: f.tab), .queued)
        XCTAssertEqual(f.queue, ["Deploy to staging"], "sent from the phone")

        // Their message still waits, so the next end sends nothing after it.
        await f.commit(.busy)
        await f.commit(.idle)
        XCTAssertEqual(f.queue, ["Deploy to staging"])
    }

    func testAClosedTabTakesItsQueuedFollowUpWithIt() async {
        let f = standUp(reply: "Want me to deploy?")
        f.spy.typeDraft(["half a thought", "and the rest"])
        await f.commit(.busy)
        await f.commit(.idle)
        f.store.closeSession(f.tab)
        XCTAssertEqual(f.queue, [], "a reopen on the same id would type it")
    }

    func testAnAbortReachesTheGate() async {
        let f = standUp(reply: "Want me to deploy?")
        await f.commit(.busy)
        f.store.applyRegistryForTesting([f.tab: SessionStatus(activity: .idle)])
        f.store.apply(.turnAborted, to: f.tab)
        await f.gate.settle()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(f.spy.sent, [])
    }

    /// agy reports no interrupt and claude's is only in its transcript, so a turn stopped in the
    /// middle of a tool is told from its own last row.
    func testOnlyAReplyThatClosesTheTurnIsJudged() {
        let user = Self.item(.userTurn, "Build it"), reply = Self.item(.assistantText, "Want me to deploy?")
        XCTAssertEqual(StoreGuideGateSeams.closingReply(in: [user, reply]), "Want me to deploy?")
        XCTAssertEqual(StoreGuideGateSeams.closingReply(in: [user, reply, Self.item(.systemNotice, "Note")]), "Want me to deploy?")
        for stopped in [Self.item(.toolCall, "{}"), Self.item(.toolResult, "Interrupted", isError: true),
                        Self.item(.systemNotice, "Interrupted", isError: true), Self.item(.userTurn, "[Request interrupted by user]")] {
            XCTAssertNil(StoreGuideGateSeams.closingReply(in: [user, reply, stopped]), stopped.body.text)
        }
        XCTAssertNil(StoreGuideGateSeams.closingReply(in: [user]))
    }

    // MARK: Which tabs

    func testAWorkerAndAPersonsTabAreToldApart() {
        let f = standUp()
        let worker = f.store.newSession(in: project, swarmAgent: true).id
        XCTAssertTrue(f.seams.isGuidedTab(f.tab))
        XCTAssertFalse(f.seams.isGuidedWorker(f.tab))
        XCTAssertFalse(f.seams.isGuidedTab(worker))
        XCTAssertTrue(f.seams.isGuidedWorker(worker))
    }

    func testTheBriefIsFoundFromASubfolder() {
        let f = standUp()
        let nested = f.store.newSession(in: project, transcriptDirectory: project.appendingPathComponent("src").path).id
        for tab in [f.tab, nested] {
            XCTAssertEqual(f.seams.projectRoot(of: tab)?.resolvingSymlinksInPath().path, project.resolvingSymlinksInPath().path)
        }
        let outside = f.store.newSession(in: root.appendingPathComponent("transcripts")).id
        XCTAssertNil(f.seams.projectRoot(of: outside))
    }

    /// The hooks stop at the project's folder, and so must this gate: a confirmed brief in the home
    /// folder would otherwise have it refuse every project below that folder its first questions.
    func testABriefAboveTheTabsProjectIsNotItsBrief() {
        let f = standUp(), inner = project.appendingPathComponent("src")
        let tab = f.store.newSession(in: inner).id
        XCTAssertTrue(f.seams.isGuidedTab(tab))
        XCTAssertNil(f.seams.projectRoot(of: tab))
        let stepped = f.store.newSession(in: inner, transcriptDirectory: project.path).id
        XCTAssertNil(f.seams.projectRoot(of: stepped), "an agent that works above its project")
    }

    // MARK: Dialogs

    /// `abortPrompt` refuses a dialog this Mac can name, and a question always is one.
    func testAClaudeQuestionIsDismissedWithEscape() async {
        let f = standUp(transcript: [#"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"AskUserQuestion","input":{"questions":[{"question":"Which?","header":"Pick","multiSelect":false,"options":[{"label":"Red"},{"label":"Blue"}]}]}}]}}"#])
        f.spy.showOptions(["Red", "Blue"])
        await f.commit(.busy)
        await f.commit(.waiting)
        XCTAssertEqual(f.spy.events.first, .escape)
        XCTAssertEqual(f.spy.events.filter { $0 == .escape }.count, 1)
        XCTAssertEqual(f.queue + f.spy.sent, [GuideGate.followUpPrefix + TurnJudge.reasons[.question]!])
    }

    /// agy's summary is a description its model wrote, so only the stored command may be judged.
    func testAnAgyCommandIsJudgedByWhatItRuns() async throws {
        for (command, keys) in [("git push --force", [.arrow(1), .arrow(1), .arrow(1), .ret]), ("ls", [])] as [(String, [SpyInjector.Event])] {
            let f = standUp(.gemini)
            let conversation = UUID()
            f.store.apply(.rebound(AgentBinding(conversationID: conversation, transcriptURL: f.store.geminiPaths.transcript(conversation))), to: f.tab)
            try GeminiAdapterTests.makeStore(f.store.geminiPaths.stepStore(conversation), rows: [
                (1, 132, 9, GeminiAdapterTests.payload(callID: "call_1", tool: "run_command",
                                                       args: #"{"CommandLine":"\#(command)","Cwd":"\#(p)","toolSummary":"List files"}"#)),
            ])
            f.spy.viewportOverride = GeminiScreens.commandDialog
            f.spy.events.removeAll()
            await f.commit(.busy)
            await f.commit(.waiting)
            XCTAssertEqual(f.spy.events, keys, command)
        }
    }

    /// Codex's approvals reach the store as questions with options. Declining one would overrule
    /// codex's own reviewer, which had decided to ask the person.
    func testACodexApprovalIsNotAQuestion() {
        let dialogs = CodexNativeDialogs(rpc: CodexRPC(transport: SilentTransport()))
        let thread = UUID()
        func receive(_ id: String, _ method: String, _ params: [String: Any]) -> String? {
            dialogs.receive(id: id, method: method, params: params.merging(["threadId": thread.uuidString]) { $1 })
            defer { dialogs.clear(thread) }
            guard let call = dialogs.openPrompt(for: thread)?.callID else { return nil }
            return dialogs.isQuestion(call) ? "question" : "approval"
        }
        XCTAssertEqual(receive("1", "item/commandExecution/requestApproval", ["command": "git status"]), "approval")
        XCTAssertEqual(receive("2", "item/permissions/requestApproval", [:]), "approval")
        XCTAssertEqual(receive("3", "mcpServer/elicitation/request", ["mode": "url", "url": "https://example.com"]), "approval")
        XCTAssertEqual(receive("4", "item/tool/requestUserInput", ["questions": [["id": "q", "question": "Which?"]]]), "question")
        XCTAssertFalse(dialogs.isQuestion("screen:abc"))
    }

    private final class SilentTransport: CodexTransport {
        var onLine: ((String) -> Void)?
        func send(_ line: String) {}
    }

    // MARK: The person's notification

    /// Waiting on `command`, or on an edit of a file in `src`.
    private func agy(_ command: String, screen: String = GeminiScreens.commandDialog) throws -> Fixture {
        let f = standUp(.gemini), conversation = UUID()
        f.store.apply(.rebound(AgentBinding(conversationID: conversation, transcriptURL: f.store.geminiPaths.transcript(conversation))), to: f.tab)
        try GeminiAdapterTests.makeStore(f.store.geminiPaths.stepStore(conversation), rows: [
            (1, 132, 9, command.hasPrefix("src/")
                ? GeminiAdapterTests.payload(callID: "call_1", tool: "write_to_file", args: #"{"TargetFile":"\#(p)/\#(command)","CodeContent":"x"}"#)
                : GeminiAdapterTests.payload(callID: "call_1", tool: "run_command", args: #"{"CommandLine":"\#(command)","Cwd":"\#(p)"}"#)),
        ])
        f.spy.viewportOverride = screen
        f.spy.events.removeAll()
        f.store.applyRegistryForTesting([f.tab: SessionStatus(activity: .busy)])
        return f
    }

    private func block(_ f: Fixture) {
        f.store.applyRegistryForTesting([f.tab: SessionStatus(activity: .waiting, waitingFor: "permission prompt")])
    }

    private static let notice = SessionStatus(activity: .waiting, waitingFor: "permission prompt").tooltip

    func testNothingIsPostedForADialogTheGateAnswers() async throws {
        let f = try agy("src/a.ts")
        f.pause.during = { if f.spy.events == [.ret] { f.store.applyRegistryForTesting([f.tab: SessionStatus(activity: .busy)]) } }
        block(f)
        XCTAssertEqual(f.notices.bodies, [])
        await f.gate.settle()
        XCTAssertEqual(f.spy.events, [.ret])
        XCTAssertEqual(f.notices.bodies, [])
    }

    func testADialogLeftToThePersonIsPostedOnce() async {
        let f = standUp(transcript: [#"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"Bash","input":{"command":"npm test"}}]}}"#])
        await f.commit(.busy)
        block(f)
        await f.gate.settle()
        f.store.recommitStatuses()
        await f.gate.settle()
        XCTAssertEqual(f.notices.bodies, [Self.notice])
    }

    /// The person reads the same words for a command the gate leaves to them as in a project without it, once,
    /// and nothing is typed into the agent's own card.
    func testALeftOverShellCommandIsPostedAsItIsWithoutTheGate() async throws {
        let guided = try agy("npm test"), plain = try agy("npm test")
        plain.store.preferences?.guideMode = .developer
        for f in [guided, plain] {
            block(f)
            await f.gate.settle()
            f.store.recommitStatuses()
            await f.gate.settle()
            XCTAssertEqual(f.notices.bodies, [Self.notice])
            XCTAssertEqual(f.spy.events, [])
            XCTAssertEqual(f.queue, [])
        }
        XCTAssertNotNil(guided.seams.openPrompt(of: guided.tab))
        XCTAssertEqual(guided.seams.openPrompt(of: guided.tab), plain.seams.openPrompt(of: plain.tab), "the card on the phone")
    }

    /// The answer was sent and the dialog is still there.
    func testAnAnswerThatDidNotTakeIsPosted() async throws {
        let f = try agy("src/a.ts")
        block(f)
        await f.gate.settle()
        XCTAssertEqual(f.notices.bodies, [Self.notice])
    }

    /// Claude raises a dialog a moment before its transcript names it.
    func testADialogNobodyHasNamedYetWaitsForOnePause() async {
        let f = standUp()
        await f.commit(.busy)
        block(f)
        XCTAssertEqual(f.notices.bodies, [])
        await f.gate.settle()
        XCTAssertEqual(f.notices.bodies, [Self.notice])
    }

    func testADevelopersTabIsPostedAtOnce() async throws {
        let f = try agy("src/a.ts")
        f.store.preferences?.guideMode = .developer
        block(f)
        XCTAssertEqual(f.notices.bodies, [Self.notice])
        await f.gate.settle()
        XCTAssertEqual(f.notices.bodies, [Self.notice])
        XCTAssertEqual(f.spy.events, [])
    }

    func testNothingIsPostedToAPersonWhoIsBack() async {
        let f = standUp()
        await f.commit(.busy)
        block(f)
        f.store.appIsActive = { true }
        await f.gate.settle()
        XCTAssertEqual(f.notices.bodies, [])
    }

    private enum GateOpens: CaseIterable { case whileWaiting, afterTheTabLeft, whileThePersonIsBriefly }

    /// However it falls, the person hears once that the plan wants them. The last is the one that was
    /// lost: they were back at the app for the moment the gate opened, so nothing was posted then, and
    /// the held notice went with the dialog.
    func testAPlanGateThatOpensDuringTheHoldIsPostedOnce() async throws {
        for opens in GateOpens.allCases {
            let f = standUp(), claude: pid_t = 4242, plannotator: pid_t = 9001
            let registry = root.appendingPathComponent("gates-\(opens)", isDirectory: true)
            try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
            try Data(#"{"pid":9001,"port":54233,"url":"http://localhost:54233","mode":"plan","project":"p","startedAt":"2026-08-29T17:40:36.186Z"}"#.utf8)
                .write(to: registry.appendingPathComponent("9001.json"))
            let gates = PlanGateService(callID: { $0 == f.tab ? "toolu_PLAN" : nil }, pid: { $0 == f.tab ? claude : nil }, sessions: { [f.tab] })
            gates.registryDirectory = registry
            gates.isAlive = { _ in true }
            gates.parentOf = { $0 == plannotator ? claude : nil }
            gates.makeClient = { PlanGateClient(port: $0, transport: { _ in (Data(##"{"plan":"# Plan"}"##.utf8), 200) }) }
            f.store.planGates = gates
            await f.commit(.busy)
            f.pause.holds = true
            block(f)
            XCTAssertEqual(f.notices.bodies, [], "held")

            let busy = [f.tab: SessionStatus(activity: .busy)]
            if opens == .afterTheTabLeft { f.store.applyRegistryForTesting(busy) }
            if opens == .whileThePersonIsBriefly { f.store.appIsActive = { true } }
            await gates.refresh()
            f.store.deliverPlanGateNotifications()
            XCTAssertNotNil(gates.gate(for: f.tab))
            f.store.appIsActive = { false }
            f.store.applyRegistryForTesting(busy)
            f.pause.holds = false
            await f.gate.settle()
            XCTAssertEqual(f.notices.bodies, ["A plan is ready for your review."], "\(opens)")
        }
    }

    /// The phone's blind stop, on the same card: nothing pressed is not a stop, and the same tap sent
    /// again must not be taken for one already done.
    func testAnAbortThatPressesNothingSaysSo() async throws {
        let f = try agy("src/a.ts", screen: "")
        f.store.preferences?.guideMode = .developer
        f.store.openPromptProbe = nil
        block(f)
        let token = UUID()
        XCTAssertEqual(f.store.abortPrompt(in: f.tab, token: token), .unreadableScreen)
        f.spy.viewportOverride = GeminiScreens.commandDialog
        XCTAssertEqual(f.store.abortPrompt(in: f.tab, token: token), .dispatched)
        XCTAssertEqual(f.spy.events.last, .ret)
    }

    /// agy's refusal is a row it has to find, and a card still being drawn has none. Telling the
    /// agent it was refused, with the card still up, would be false.
    func testAnAgyDenyThatPressesNothingIsTriedAgainAndNotReported() async throws {
        var f = try agy("git push --force", screen: "")
        block(f)
        await f.gate.settle()
        XCTAssertEqual(f.spy.events, [])
        XCTAssertEqual(f.queue, [])
        XCTAssertEqual(f.notices.bodies, [Self.notice], "the person has it now")

        f = try agy("git push --force", screen: "")
        var waits = 0
        f.pause.during = { waits += 1; if waits == 2 { f.spy.viewportOverride = GeminiScreens.commandDialog } }
        block(f)
        await f.gate.settle()
        XCTAssertEqual(f.spy.events, [.arrow(1), .arrow(1), .arrow(1), .ret])
        XCTAssertEqual(f.queue.count, 1)
    }

    // MARK: Whose turn it is

    private func origin(_ agent: AgentID, _ records: String...) -> TurnOrigin {
        StoreGuideGateSeams.origin(in: records.enumerated().map { SourceLine(offset: $0.offset * 1000, text: $0.element) }, agent: agent)
    }

    private func claudeUser(_ text: String, origin: String? = nil) -> String {
        let mark = origin.map { #","origin":{"kind":"\#($0)"}"# } ?? ""
        return #"{"type":"user"\#(mark),"message":{"role":"user","content":[{"type":"text","text":"\#(text)"}]}}"#
    }

    /// Claude marks each message with who sent it. What wakes it is a `user` record like any other.
    func testOnlyThePersonsOwnMessageStartsANewCount() {
        let person = claudeUser("Build it", origin: "human"), guide = claudeUser(Self.offer, origin: "human")
        let mine = TurnOrigin(person: "0#0", hasFollowUp: false)
        XCTAssertEqual(origin(.claude, person), mine)
        XCTAssertEqual(origin(.claude, claudeUser("Build it")), mine, "an older claude marks nothing")
        for other in [claudeUser("Check the build", origin: "task-notification"), claudeUser("Check the build", origin: "scheduled"),
                      claudeUser("[Request interrupted by user for tool use]"), claudeUser("<task-notification>done</task-notification>"),
                      claudeUser(PeerMessageEnvelope.transportNoticeHeader + #"\n{\"action\":\"peer_idle_notice\"}"#, origin: "human"),
                      claudeUser(SessionStore.resumePrompt, origin: "human"), claudeUser(SessionStore.accountSwitchContinuePrompt, origin: "human")] {
            XCTAssertEqual(origin(.claude, person, other), mine, other)
        }
        XCTAssertEqual(origin(.claude, person, guide), TurnOrigin(person: "0#0", hasFollowUp: true))
        XCTAssertEqual(origin(.claude, person, guide, person), TurnOrigin(person: "2000#0", hasFollowUp: false))
        XCTAssertEqual(origin(.claude, guide), TurnOrigin(person: nil, hasFollowUp: true))
        XCTAssertEqual(origin(.grok, grokUser("Go")), mine)
    }

    private func grokUser(_ text: String) -> String {
        #"{"params":{"update":{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"\#(text)"}}}}"#
    }

    /// Flight Control's notices and nudges, and the peer notices, are typed where the agent has no inbox,
    /// so they read as user turns. Counted as the person's, each would bring another redirect and three more refusals.
    func testFlightDecksOwnTypedNoticesStartNoNewCount() {
        let mine = TurnOrigin(person: "0#0", hasFollowUp: false)
        for text in [DeliveryPlanner.asNotice("Task fx-a changed."), LeaseKeeper.nudgeText(task: "fx-a"),
                     WorkWait.text(.landed(["fx-b"]), task: "fx-a", isForWork: true), WorkWait.text(.lookAgain, task: "fx-a", isForWork: false),
                     PeerMessageEnvelope.transportNoticeHeader + #"\n{}"#] {
            XCTAssertEqual(origin(.grok, grokUser("Go"), grokUser(text)), mine, text)
        }
    }

    /// Each agent's own record of the stop hook sending a turn back. Claude's two are as its transcripts
    /// hold them. Codex's is as 0.177.4 writes a hook's message. No grok block has been captured, so both
    /// forms its stream may take are here: the annotation, as for a refused tool, and two runs for one prompt.
    private static func hookBlocks(_ rule: TurnVerdict.Rule) -> [(AgentID, [String])] {
        let reason = TurnJudge.reasons[rule]!
        func grok(_ update: String) -> String { #"{"params":{"update":{\#(update)}}}"# }
        return [
            (.claude, [#"{"type":"user","isMeta":true,"message":{"role":"user","content":"Stop hook feedback:\n\#(reason)"}}"#]),
            (.claude, [#"{"type":"attachment","attachment":{"type":"hook_blocking_error","hookEvent":"Stop","blockingError":{"blockingError":"\#(reason)"}}}"#]),
            (.codex, [#"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<hook_prompt hook_run_id=\"r\">\#(reason)</hook_prompt>"}]}}"#]),
            (.grok, [grok(#""sessionUpdate":"hook_annotation","message":"stop blocked: \#(reason)""#)]),
        ]
    }

    private static func grokStop(_ prompt: String, file: String = "flightdeck-guide") -> String {
        #"{"params":{"update":{"sessionUpdate":"hook_execution","event_name":"stop","prompt_id":"\#(prompt)","runs":[{"name":"global/\#(file):stop[0].hooks[0]","status":{"status":"success"}}]}}}"#
    }

    func testTheHooksOwnRedirectIsReadFromEachAgentsTranscript() {
        func asked(_ agent: AgentID, _ records: [String]) -> Bool {
            StoreGuideGateSeams.origin(in: records.enumerated().map { SourceLine(offset: $0.offset * 1000, text: $0.element) }, agent: agent).hookAskedForTheStep
        }
        // A question's reason asks for such a line too: "Please enter the code" is then what it asked for.
        for rule in [TurnVerdict.Rule.clickInstruction, .handback, .question] {
            for (agent, records) in Self.hookBlocks(rule) { XCTAssertTrue(asked(agent, records), "\(agent) \(rule)") }
        }
        for (agent, records) in Self.hookBlocks(.offer) { XCTAssertFalse(asked(agent, records), "\(agent): it was told to decide") }
        let reason = TurnJudge.reasons[.clickInstruction]!
        XCTAssertFalse(asked(.claude, [claudeUser(reason)]), "quoted by the person, not said by the hook")

        XCTAssertTrue(asked(.grok, [Self.grokStop("p1"), Self.grokStop("p1")]))
        XCTAssertFalse(asked(.grok, [Self.grokStop("p1"), Self.grokStop("p2")]), "two turns, each let go")
        XCTAssertFalse(asked(.grok, [Self.grokStop("p1", file: "settings"), Self.grokStop("p1", file: "settings")]), "somebody else's hook")
        let grok = [Self.grokStop("p1"), Self.grokStop("p1"), grokUser("Next")]
        XCTAssertFalse(asked(.grok, grok), "before the person's last message")
    }

    /// The whole way round: one line that says what only the person can do is said once.
    func testAStepTheHookAlreadySentBackIsNotSentBackAgain() async {
        let step = "Go to vercel.com and click Sign up."
        for (agent, person, hook) in [(AgentID.claude, claudeUser("Build it"), Self.hookBlocks(.clickInstruction)[0].1),
                                      (.grok, grokUser("Build it"), [Self.grokStop("p1"), Self.grokStop("p1")])] {
            for (records, expected) in [([person], 1), ([person] + hook, 0)] {
                let f = standUp(agent, reply: step)
                f.seams.transcript = { _ in records.enumerated().map { SourceLine(offset: $0.offset * 1000, text: $0.element) } }
                await f.commit(.busy)
                await f.commit(.idle)
                XCTAssertEqual((f.queue + f.spy.sent).count, expected, "\(agent) \(records.count)")
            }
        }
    }

    /// From a real claude 2.1 transcript: both wakes in it are task notifications.
    func testACapturedTaskNotificationIsNotThePerson() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "agent-async-launch.captured", withExtension: "jsonl", subdirectory: "Fixtures/Claude"))
        let records = String(decoding: try Data(contentsOf: url), as: UTF8.self).split(separator: "\n").map(String.init)
        let wakes = records.filter { $0.contains("task-notification\"}") }
        XCTAssertEqual(wakes.count, 2)
        for wake in wakes { XCTAssertEqual(origin(.claude, wake), TurnOrigin(person: nil, hasFollowUp: false)) }
    }

    func testTheSeamReadsTheTabsOwnTranscript() async {
        let f = standUp()
        f.seams.transcript = { [line = claudeUser("Build it")] _ in [SourceLine(offset: 7, text: line)] }
        let origin = await f.seams.turnOrigin(of: f.tab)
        XCTAssertEqual(origin, TurnOrigin(person: "7#0", hasFollowUp: false))
        let gone = await f.seams.turnOrigin(of: UUID())
        XCTAssertNil(gone)
    }

    // MARK: Each agent's own tools, as each agent writes them

    /// `tool-calls.captured.jsonl` is what grok 1.0.30 wrote for one call of each tool.
    func testEveryKnownGrokToolIsStillAnswered() throws {
        let records = try GrokFixture.lines("tool-calls.captured.jsonl")
        var decisions: [String: PolicyDecision?] = [:]
        for record in records.map({ $0.replacingOccurrences(of: "/proj", with: p) }) {
            let update = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(record.utf8)) as? [String: Any])
                .flatMap { $0["params"] as? [String: Any] }?["update"] as? [String: Any])
            let id = try XCTUnwrap(update["toolCallId"] as? String), tool = try XCTUnwrap(update["title"] as? String)
            decisions[tool] = decide(GrokOpenPromptReader().pendingCalls(
                for: .permission(callID: id, tool: tool, summary: nil), inTranscriptAt: nowhere, tail: lines(record)) ?? [])
        }
        XCTAssertEqual(decisions["run_terminal_command"], .some(nil), "a shell's is the person's")
        for tool in ["read_file", "list_dir", "grep", "write", "search_replace"] {
            XCTAssertEqual(decisions[tool], .allow, tool)
        }
        XCTAssertEqual(decisions["use_tool"], .some(nil), "the same write, by an MCP server")
        XCTAssertEqual(decisions.count, 7)
    }

    func testAGrokToolThatIsNotItsOwnIsLeftToThePerson() {
        for namespace in ["mcp", ""] {
            let calls = GrokOpenPromptReader().pendingCalls(
                for: .permission(callID: "w", tool: "write", summary: nil), inTranscriptAt: nowhere,
                tail: lines(grokCall("w", "write", #"{"file_path":"\#(p)/a","content":"x"}"#, namespace: namespace)))
            XCTAssertNil(decide(calls ?? []), namespace)
        }
    }

    /// Every call agy made in a captured run, and the two inputs its approval dialogs were captured on.
    func testEveryKnownAgyToolIsStillAnswered() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "gemini-stream-schema", withExtension: "jsonl", subdirectory: "Fixtures/Intake"))
        var seen: Set<String> = []
        for line in String(decoding: try Data(contentsOf: url), as: UTF8.self).split(separator: "\n") {
            guard let record = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let info = (record["step_update"] as? [String: Any])?["tool_info"] as? [String: Any],
                  let tool = info["name"] as? String, let input = info["parameters"] as? [String: Any] else { continue }
            guard ["run_command", "write_to_file", "view_file"].contains(tool) else { continue }
            seen.insert(tool)
            // The run looked outside its project too, and those calls are the person's, as is every command.
            let isAsked = tool == "run_command" || input.values.contains { ($0 as? String).map { text in ["/scratch", "/.gemini/"].contains(where: text.contains) } ?? false }
            let own = input.mapValues { ($0 as? String)?.replacingOccurrences(of: "/proj", with: p) ?? $0 }
            XCTAssertEqual(decide([PendingToolCall(agent: .gemini, tool: tool, input: own)]), isAsked ? nil : .allow, "\(tool) \(input)")
        }
        XCTAssertEqual(seen, ["run_command", "write_to_file", "view_file"])
        XCTAssertEqual(decide([PendingToolCall(agent: .gemini, tool: "write_to_file", input: ["TargetFile": "\(p)/a.txt", "CodeContent": "hi", "toolSummary": "Create a.txt"])]), .allow)
        // The worked example in agy 1.5.31's own system prompt. A deny rule reads the command, and not the words.
        let example: [String: Any] = ["CommandLine": "npm test", "Cwd": p + "/", "Blocking": true, "WaitMsBeforeAsync": 0, "explanation": "/.ssh/ is not read."]
        XCTAssertNil(decide([PendingToolCall(agent: .gemini, tool: "run_command", input: example)]))
    }

    /// `bash` is a captured event. The rest are the calls OpenCode 1.18.34's own code makes to ask.
    func testEveryKnownOpenCodePermissionIsStillAnswered() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "global-events.captured", withExtension: "jsonl", subdirectory: "Fixtures/OpenCode"))
        let asked = try XCTUnwrap(String(decoding: try Data(contentsOf: url), as: UTF8.self).split(separator: "\n")
            .first { $0.contains("permission.asked") }.map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? nil)
        let properties = try XCTUnwrap((asked["payload"] as? [String: Any])?["properties"] as? [String: Any])
        func decide(_ permission: String, _ metadata: [String: Any]) throws -> PolicyDecision? {
            let record: [String: Any] = ["type": "prompt.asked", "kind": "permission", "id": "per_1", "permission": permission,
                                         "patterns": ["x"], "metadata": metadata, "call": "c1"]
            return self.decide(openCode(String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self), Self.started("bash")))
        }
        XCTAssertNil(try decide(try XCTUnwrap(properties["permission"] as? String), try XCTUnwrap(properties["metadata"] as? [String: Any])), "a shell's is the person's")
        for (permission, metadata) in [
            ("edit", ["filepath": "\(p)/a.txt", "diff": "+x"]), ("glob", ["pattern": "**/*.ts"]),
            ("grep", ["pattern": "TODO", "path": p, "include": "*.ts"]),
            ("webfetch", ["url": "https://example.com", "format": "markdown", "timeout": 30]),
            ("websearch", ["query": "swift", "numResults": 8, "livecrawl": "fallback", "type": "auto", "provider": "exa"]),
        ] as [(String, [String: Any])] {
            XCTAssertEqual(try decide(permission, metadata), .allow, "\(permission) \(metadata)")
        }
    }

    // MARK: What each reader hands the policy

    private func lines(_ texts: String...) -> [SourceLine] {
        texts.enumerated().map { SourceLine(offset: $0.offset * 1000, text: $0.element) }
    }

    private let nowhere = URL(fileURLWithPath: "/nowhere/session/updates.jsonl")

    private func grokCall(_ id: String, _ tool: String, _ input: String, namespace: String = "grok_build") -> String {
        #"{"params":{"update":{"sessionUpdate":"tool_call","toolCallId":"\#(id)","title":"\#(tool)","rawInput":\#(input),"_meta":{"x.ai/tool":{"name":"\#(tool)","namespace":"\#(namespace)"}}}}}"#
    }

    func testGrokHandsOverEveryOpenCallOfTheTurnWhole() {
        let user = #"{"params":{"update":{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"Go"}}}}"#
        let closed = #"{"params":{"update":{"sessionUpdate":"tool_call_update","toolCallId":"done","status":"completed"}}}"#
        let open = OpenPrompt.permission(callID: "b", tool: "write", summary: "/p/a.txt")
        XCTAssertEqual(
            GrokOpenPromptReader().pendingCalls(for: open, inTranscriptAt: nowhere, tail: lines(
                grokCall("stale", "run_terminal_command", #"{"command":"old"}"#), user,
                grokCall("done", "run_terminal_command", #"{"command":"ls"}"#), closed,
                grokCall("sub", "spawn_subagent", #"{"prompt":"x"}"#),
                grokCall("a", "run_terminal_command", #"{"command":"npm test\ngit push -f"}"#),
                grokCall("b", "write", #"{"file_path":"/p/a.txt","content":"x"}"#))),
            [PendingToolCall(agent: .grok, tool: "run_terminal_command", input: ["command": "npm test\ngit push -f"]),
             PendingToolCall(agent: .grok, tool: "write", input: ["file_path": "/p/a.txt", "content": "x"])])
    }

    /// grok draws a child's card in the parent's terminal, where the parent's own may be up instead.
    func testGrokJudgesTheParentsCallsWithAChildsCard() throws {
        func childIn(_ directory: String) -> URL {
            root.appendingPathComponent("sessions/\(GrokSessionFiles.encodedDirectoryName(forWorkingDirectory: directory))/child", isDirectory: true)
        }
        let child = childIn(p)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let user = #"{"params":{"update":{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"Go"}}}}"#
        try Data((user + "\n" + grokCall("c", "write", #"{"file_path":"src/a.ts","content":"x"}"#) + "\n").utf8)
            .write(to: child.appendingPathComponent(GrokSessionFiles.transcriptName))
        var reader = GrokOpenPromptReader()
        reader.childrenHoldingPermission = { _ in [child] }
        func decision(_ parent: String...) -> PolicyDecision? {
            let calls = reader.pendingCalls(
                for: .permission(callID: "c", tool: "write", summary: "src/a.ts"), inTranscriptAt: nowhere,
                tail: ([user] + parent + [grokCall("sub", "spawn_subagent", #"{"prompt":"x"}"#)])
                    .enumerated().map { SourceLine(offset: $0.offset * 1000, text: $0.element) })
            return decide(calls ?? [])
        }
        XCTAssertEqual(decision(), .allow)
        XCTAssertEqual(decision(grokCall("p", "write", #"{"file_path":"src/b.ts","content":"x"}"#)), .allow)
        XCTAssertNil(decision(grokCall("p", "run_terminal_command", #"{"command":"npm run build"}"#)), "the card may be the parent's command")
        guard case .deny? = decision(grokCall("p", "run_terminal_command", #"{"command":"git push --force"}"#))
        else { return XCTFail("the card may be the parent's push") }
        XCTAssertNil(decision(grokCall("p", "use_tool", #"{"tool_name":"mail__send"}"#)), "the parent's cannot be judged")
        XCTAssertNil(decision(grokCall("p", "exit_plan_mode", "{}")))

        // The child may have been started somewhere else.
        let stray = childIn("/Users/x")
        try FileManager.default.createDirectory(at: stray.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: child, to: stray)
        reader.childrenHoldingPermission = { _ in [stray] }
        XCTAssertNil(decision())
    }

    /// A call raised before the window began would be missed, so the window grows until it holds the
    /// start of the turn.
    func testTheWindowGrowsToTheStartOfTheTurn() {
        let user = #"{"params":{"update":{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"Go"}}}}"#
        let turn = [user, grokCall("a", "run_terminal_command", #"{"command":"git push -f"}"#),
                    grokCall("b", "run_terminal_command", #"{"command":"ls"}"#)]
            .enumerated().map { SourceLine(offset: 5000 + $0.offset * 1000, text: $0.element) }
        let f = standUp(.grok)
        f.store.applyRegistryForTesting([f.tab: SessionStatus(activity: .waiting)])
        let open = OpenPrompt.permission(callID: "b", tool: "run_terminal_command", summary: "ls")
        f.prompts.tail = { _, limit in limit > 256 ? (turn, true) : ([turn[2]], true) }
        guard case .deny? = decide(f.prompts.pendingCalls(for: open, inSession: f.tab))
        else { return XCTFail("the push is outside the first window") }
        let limits = Limits()
        f.prompts.tail = { _, limit in limits.asked.append(limit); return ([turn[2]], true) }
        XCTAssertEqual(f.prompts.pendingCalls(for: open, inSession: f.tab), [], "never reached")
        XCTAssertEqual(limits.asked, [256, 2048, PromptService.maxTailRecords])
    }

    private final class Limits: @unchecked Sendable { var asked: [Int] = [] }

    /// A plan review is the person's, and a call outside the window was not read.
    func testGrokHandsOverNothingItCannotVouchFor() {
        let reader = GrokOpenPromptReader()
        XCTAssertEqual(reader.pendingCalls(for: .permission(callID: "p", tool: "exit_plan_mode", summary: nil),
                                           inTranscriptAt: nowhere, tail: lines(grokCall("p", "exit_plan_mode", "{}"))), [])
        XCTAssertEqual(reader.pendingCalls(for: .permission(callID: "gone", tool: "write", summary: nil),
                                           inTranscriptAt: nowhere, tail: lines(grokCall("b", "write", "{}"))), [])
    }

    func testAgyHandsOverEveryWaitingStep() throws {
        let paths = GeminiPaths(root: root.appendingPathComponent("agy")), conversation = UUID()
        let store = paths.stepStore(conversation)
        func pending() -> [PendingToolCall] {
            GeminiOpenPromptReader().pendingCalls(for: .permission(callID: "c2", tool: "run_command", summary: "List"),
                                                  inTranscriptAt: paths.transcript(conversation), tail: []) ?? []
        }
        let push = GeminiAdapterTests.payload(callID: "c1", tool: "run_command", args: #"{"CommandLine":"git push -f","Cwd":"/p"}"#)
        let list = GeminiAdapterTests.payload(callID: "c2", tool: "run_command", args: #"{"CommandLine":"ls","toolSummary":"List"}"#)
        try GeminiAdapterTests.makeStore(store, rows: [(1, 132, 9, push), (2, 132, 9, list)])
        XCTAssertEqual(pending(), [PendingToolCall(agent: .gemini, tool: "run_command", input: ["CommandLine": "git push -f", "Cwd": "/p"]),
                                   PendingToolCall(agent: .gemini, tool: "run_command", input: ["CommandLine": "ls", "toolSummary": "List"])])
        try GeminiAdapterTests.makeStore(store, rows: [(1, 132, 9, Data([0xFF])), (2, 132, 9, list)])
        XCTAssertEqual(pending(), [], "a step that cannot be decoded may be the one on screen")
        let ask = GeminiAdapterTests.payload(callID: "c2", tool: "ask_question", args: "{}")
        try GeminiAdapterTests.makeStore(store, rows: [(2, 132, 9, ask)])
        XCTAssertEqual(pending(), [], "an allow would answer it with its first row")
        let cut = GeminiAdapterTests.payload(callID: "c2", tool: "write_to_file", args: #"{"TargetFile":"/Users/x/.ssh/"#)
        try GeminiAdapterTests.makeStore(store, rows: [(2, 132, 9, cut)])
        XCTAssertEqual(pending(), [], "a path that was not read")
    }

    private func openCode(_ records: String...) -> [PendingToolCall] {
        OpenCodeOpenPromptReader().pendingCalls(
            for: .permission(callID: "per_1", tool: nil, summary: nil), inTranscriptAt: nowhere,
            tail: records.enumerated().map { SourceLine(offset: $0.offset * 1000, text: $0.element) }) ?? []
    }

    /// The mirror's record of the call `c1`.
    private static func started(_ tool: String, in directory: String? = nil) -> String {
        #"{"call":"c1","tool":"\#(tool)","type":"prompt.call"\#(directory.map { #","workdir":"\#($0)""# } ?? "")}"#
    }

    /// The call's record says where a shell runs, which its request does not. A real server's events, where the
    /// model's provider sent something of its own with the call.
    func testTheRecordOfACallReachesItsRequest() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "provider-metadata-events.captured", withExtension: "jsonl", subdirectory: "Fixtures/OpenCode"))
        let records = String(decoding: try Data(contentsOf: url), as: UTF8.self).split(separator: "\n")
            .flatMap { OpenCodeEventStream.batch(fromLine: "data: " + $0)?.signals ?? [] }.compactMap { signal -> String? in
                switch signal {
                case .prompt(_, let line), .toolStarted(_, _, let line): line.replacingOccurrences(of: "per_27a83057a0019T5EPDa6OUQPaa", with: "per_1")
                default: nil
                }
            }
        guard records.count == 2 else { return XCTFail("\(records)") }
        XCTAssertEqual(openCode(records[0], records[1]).map(\.directory), ["src"])
        guard case .deny? = decide(openCode(records[0].replacingOccurrences(of: #""workdir":"src""#, with: #""workdir":"/Users/x/.ssh""#), records[1]))
        else { return XCTFail("a folder no command may run in") }
    }

    /// The shapes are OpenCode 1.18.34's own: a shell asks with `metadata.command`, a file tool
    /// outside the project with `metadata.filepath`.
    func testOpenCodeHandsOverTheCommandOrTheFile() {
        XCTAssertEqual(openCode(#"{"type":"prompt.asked","kind":"permission","id":"per_1","permission":"bash","patterns":["ls"],"metadata":{"command":"ls\nrm -rf ~"},"call":"c1"}"#, Self.started("bash")),
                       [PendingToolCall(agent: .opencode, tool: "bash", input: ["command": "ls\nrm -rf ~"])])
        // The command is what matters here: the pattern alone names only a folder.
        XCTAssertEqual(decide(openCode(#"{"type":"prompt.asked","kind":"permission","id":"per_1","permission":"external_directory","patterns":["/Users/x/*"],"metadata":{"command":"rm -rf ~","directories":["/Users/x"]}}"#)),
                       CommandPolicy.decide(tool: "bash", summary: "rm -rf ~"))
        XCTAssertNil(decide(openCode(#"{"type":"prompt.asked","kind":"permission","id":"per_1","permission":"external_directory","patterns":["/Users/x/*"],"metadata":{}}"#)),
                     "a shell may have raised it")
        XCTAssertEqual(openCode(#"{"type":"prompt.asked","kind":"permission","id":"per_2","permission":"bash","patterns":["ls"],"metadata":{"command":"ls"}}"#), [])
        XCTAssertNil(decide(openCode(#"{"type":"prompt.asked","kind":"permission","id":"per_1","permission":"bash","patterns":["ls"],"metadata":{}}"#)),
                     "patterns leave out `cd` and how the commands are joined")
    }

    /// OpenCode asks this when an agent repeats itself, whatever the call: it is a person's question,
    /// and the only record of the call is inside it. An MCP tool asks with nothing at all.
    func testOpenCodesLoopAndMcpPermissionsAreLeftToThePerson() {
        for asked in [#""permission":"doom_loop","patterns":["read"],"metadata":{"tool":"read","input":{"filePath":"/p/a"}}"#,
                      #""permission":"doom_loop","patterns":["bash"],"metadata":{"tool":"bash","input":{"command":"ls"}}"#,
                      #""permission":"github_merge_pr","patterns":["*"],"metadata":{}"#,
                      #""permission":"websearch","patterns":["*"],"metadata":{}"#,
                      #""permission":"bash","patterns":["*"],"metadata":{}"#] {
            XCTAssertNil(decide(openCode(#"{"type":"prompt.asked","kind":"permission","id":"per_1",\#(asked)}"#)), asked)
        }
        XCTAssertEqual(decide(openCode(#"{"type":"prompt.asked","kind":"permission","id":"per_1","permission":"edit","patterns":["a.txt"],"metadata":{"filepath":"\#(p)/a.txt","diff":"+git push --force"}}"#)), .allow)
        guard case .deny? = decide(openCode(#"{"type":"prompt.asked","kind":"permission","id":"per_1","permission":"edit","patterns":["a, b"],"metadata":{"filepath":"a, b","files":[{"filePath":"/p/a"},{"filePath":"/Users/x/.ssh/config"}]}}"#))
        else { return XCTFail("one file of a patch") }
    }

    /// A server started before the project was guided does not list the guide skills, so the agent
    /// opens their files, which are outside the project.
    func testOpenCodeMayReadTheGuidesOwnSkillFiles() {
        let skill = GuidePluginLocation.skillFile("guide-start", in: GuidePluginLocation.materializedDirectory)
        let folder = skill.deletingLastPathComponent().path
        let asked = #"{"type":"prompt.asked","kind":"permission","id":"per_1","permission":"external_directory","patterns":["\#(folder)/*"],"metadata":{"filepath":"\#(skill.path)","parentDir":"\#(folder)"},"call":"c1"}"#
        XCTAssertEqual(decide(openCode(asked, Self.started("read"))), .allow)
        // By default this is the only question OpenCode asks before it writes there.
        for tool in ["edit", "write", "apply_patch"] { XCTAssertNil(decide(openCode(asked, Self.started(tool))), tool) }
        XCTAssertNil(decide(openCode(asked)), "which tool is not known")
    }

    // MARK: Where the project ends

    /// The bounds are the tab's own project folder, whether or not a brief was found for it.
    func testTheProjectIsTheTabsOwnFolder() throws {
        let f = standUp(.grok)
        XCTAssertEqual(f.seams.workspace(of: f.tab), GuideWorkspace(root: project.path, directory: project.path))
        let inner = project.appendingPathComponent("src")
        let nested = f.store.newSession(in: inner, agent: .grok).id
        XCTAssertNil(f.seams.projectRoot(of: nested), "the brief further up is another project's")
        XCTAssertEqual(f.seams.workspace(of: nested)?.root, inner.path)
        XCTAssertNil(f.seams.workspace(of: UUID()))
    }

    func testAWorktreeOfTheProjectIsItsOwnRoot() throws {
        let files = FileManager.default
        let real = root.resolvingSymlinksInPath()
        let project = real.appendingPathComponent("project"), tree = real.appendingPathComponent("elsewhere/feat")
        let note = project.appendingPathComponent(".git/worktrees/feat")
        for folder in [note, tree.appendingPathComponent("src"), real.appendingPathComponent("other/.git")] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        func bound(_ directory: String) -> String { StoreGuideGateSeams.root(project: project.path, directory: directory) }
        try Data("gitdir: \(note.path)\n".utf8).write(to: tree.appendingPathComponent(".git"))
        XCTAssertEqual(bound(tree.path), project.path, "git does not know of it")
        try Data("\(tree.path)/.git\n".utf8).write(to: note.appendingPathComponent("gitdir"))
        XCTAssertEqual(bound(tree.path), tree.path)
        XCTAssertEqual(bound(tree.appendingPathComponent("src").path), tree.path)
        XCTAssertEqual(StoreGuideGateSeams.root(project: tree.appendingPathComponent("src").path, directory: tree.path), tree.appendingPathComponent("src").path,
                       "the same checkout")
        try Data("gitdir: ../../project/.git/worktrees/feat\n".utf8).write(to: tree.appendingPathComponent(".git"))
        try Data("../../../../elsewhere/feat/.git\n".utf8).write(to: note.appendingPathComponent("gitdir"))
        XCTAssertEqual(bound(tree.path), tree.path, "with relative paths")
        for directory in ["project", "project/src", "other", ""] { XCTAssertEqual(bound(real.appendingPathComponent(directory).path), project.path, directory) }
        XCTAssertEqual(StoreGuideGateSeams.root(project: real.appendingPathComponent("other").path, directory: tree.path),
                       real.appendingPathComponent("other").path, "another repository's")
    }
}
