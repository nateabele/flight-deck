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
    private final class Pause { var during: () -> Void = {} }

    private final class MemoryPreferences: PreferencesPersisting {
        func load() -> Preferences? { nil }
        func save(_ preferences: Preferences) {}
    }

    private var root: URL!
    private var project: URL { root.appendingPathComponent("project", isDirectory: true) }
    private var keep: [AnyObject] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("guide-gate-\(UUID().uuidString)", isDirectory: true)
        for folder in ["project/.guide", "project/src", "agy/conversations", "transcripts"] {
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
        let pause = Pause()
        let gate = GuideGate(seams: seams, pause: { pause.during() })
        let notices = NoticeSpy()
        store.notifier = notices
        store.appIsActive = { false }
        store.guideGate = gate
        let tab = store.newSession(in: project, agent: agent).id
        spy.events.removeAll()
        keep += [store, prompts, timeline, spy]
        return Fixture(store: store, prompts: prompts, seams: seams, gate: gate, spy: spy, notices: notices, pause: pause, tab: tab)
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
        let worker = f.store.newSession(in: project, openedBySwarm: true).id
        XCTAssertTrue(f.seams.isGuidedTab(f.tab))
        XCTAssertFalse(f.seams.isGuidedWorker(f.tab))
        XCTAssertFalse(f.seams.isGuidedTab(worker))
        XCTAssertTrue(f.seams.isGuidedWorker(worker))
    }

    func testTheBriefIsFoundFromASubfolder() {
        let f = standUp()
        let nested = f.store.newSession(in: project.appendingPathComponent("src")).id
        for tab in [f.tab, nested] {
            XCTAssertEqual(f.seams.projectRoot(of: tab)?.resolvingSymlinksInPath().path, project.resolvingSymlinksInPath().path)
        }
        let outside = f.store.newSession(in: root.appendingPathComponent("transcripts")).id
        XCTAssertNil(f.seams.projectRoot(of: outside))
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
        for (command, keys) in [("git push --force", [.arrow(1), .arrow(1), .arrow(1), .ret]), ("git status", [.ret])] as [(String, [SpyInjector.Event])] {
            let f = standUp(.gemini)
            let conversation = UUID()
            f.store.apply(.rebound(AgentBinding(conversationID: conversation, transcriptURL: f.store.geminiPaths.transcript(conversation))), to: f.tab)
            try GeminiAdapterTests.makeStore(f.store.geminiPaths.stepStore(conversation), rows: [
                (1, 132, 9, GeminiAdapterTests.payload(callID: "call_1", tool: "run_command",
                                                       args: #"{"CommandLine":"\#(command)","toolSummary":"List files"}"#)),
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

    private func agy(_ command: String, screen: String = GeminiScreens.commandDialog) throws -> Fixture {
        let f = standUp(.gemini), conversation = UUID()
        f.store.apply(.rebound(AgentBinding(conversationID: conversation, transcriptURL: f.store.geminiPaths.transcript(conversation))), to: f.tab)
        try GeminiAdapterTests.makeStore(f.store.geminiPaths.stepStore(conversation), rows: [
            (1, 132, 9, GeminiAdapterTests.payload(callID: "call_1", tool: "run_command", args: #"{"CommandLine":"\#(command)"}"#)),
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
        let f = try agy("git status")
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

    /// The answer was sent and the dialog is still there.
    func testAnAnswerThatDidNotTakeIsPosted() async throws {
        let f = try agy("git status")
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
        let f = try agy("git status")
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

    func testTheTranscriptSaysWhoStartedTheTurn() async {
        let f = standUp()
        func answers(_ items: TimelineItem...) async -> Bool? {
            let timeline = TimelineService(store: f.store)
            timeline.reader = { session, _, _, _, _, _ in
                .success(TimelinePage(session: session, items: items, start: 0, end: 1, hasMore: false, reset: false))
            }
            return await StoreGuideGateSeams(store: f.store, prompts: f.prompts, timeline: timeline).turnAnswersFollowUp(f.tab)
        }
        let person = Self.item(.userTurn, "Build it"), guide = Self.item(.userTurn, Self.offer), reply = Self.item(.assistantText, "Done")
        let a = await answers(person, reply, guide, reply), b = await answers(guide, reply, person, reply), c = await answers(reply)
        XCTAssertEqual([a, b, c], [true, false, nil])
    }

    // MARK: What each reader hands the policy

    private func lines(_ texts: String...) -> [SourceLine] {
        texts.enumerated().map { SourceLine(offset: $0.offset * 1000, text: $0.element) }
    }

    private let nowhere = URL(fileURLWithPath: "/nowhere/session/updates.jsonl")

    private func grokCall(_ id: String, _ tool: String, _ input: String) -> String {
        #"{"params":{"update":{"sessionUpdate":"tool_call","toolCallId":"\#(id)","title":"\#(tool)","rawInput":\#(input)}}}"#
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
            [PendingToolCall(tool: "run_terminal_command", command: "npm test\ngit push -f"),
             PendingToolCall(tool: "write", paths: ["/p/a.txt"])])
    }

    /// grok draws a child's card in the parent's terminal, where the parent's own may be up instead.
    func testGrokJudgesTheParentsCallsWithAChildsCard() throws {
        let child = root.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let user = #"{"params":{"update":{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"Go"}}}}"#
        try Data((user + "\n" + grokCall("c", "run_terminal_command", #"{"command":"npm test"}"#) + "\n").utf8)
            .write(to: child.appendingPathComponent(GrokSessionFiles.transcriptName))
        var reader = GrokOpenPromptReader()
        reader.childrenHoldingPermission = { _ in [child] }
        func decision(_ parent: String...) -> PolicyDecision? {
            let calls = reader.pendingCalls(
                for: .permission(callID: "c", tool: "run_terminal_command", summary: "npm test"), inTranscriptAt: nowhere,
                tail: ([user] + parent + [grokCall("sub", "spawn_subagent", #"{"prompt":"x"}"#)])
                    .enumerated().map { SourceLine(offset: $0.offset * 1000, text: $0.element) })
            return GuideGate.decide(calls ?? [])
        }
        XCTAssertEqual(decision(), .allow)
        XCTAssertEqual(decision(grokCall("p", "run_terminal_command", #"{"command":"npm run build"}"#)), .allow)
        guard case .deny? = decision(grokCall("p", "run_terminal_command", #"{"command":"git push --force"}"#))
        else { return XCTFail("the card may be the parent's push") }
        XCTAssertNil(decision(grokCall("p", "use_tool", #"{"tool_name":"mail__send"}"#)), "the parent's cannot be judged")
        XCTAssertNil(decision(grokCall("p", "exit_plan_mode", "{}")))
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
        guard case .deny? = GuideGate.decide(f.prompts.pendingCalls(for: open, inSession: f.tab))
        else { return XCTFail("the push is outside the first window") }
        f.prompts.tail = { _, _ in ([turn[2]], true) }
        XCTAssertEqual(f.prompts.pendingCalls(for: open, inSession: f.tab), [], "never reached")
    }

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
        XCTAssertEqual(pending(), [PendingToolCall(tool: "run_command", command: "git push -f", paths: ["/p"]),
                                   PendingToolCall(tool: "run_command", input: ["CommandLine": "ls", "toolSummary": "List"])])
        try GeminiAdapterTests.makeStore(store, rows: [(1, 132, 9, Data([0xFF])), (2, 132, 9, list)])
        XCTAssertEqual(pending(), [], "a step that cannot be decoded may be the one on screen")
        let ask = GeminiAdapterTests.payload(callID: "c2", tool: "ask_question", args: "{}")
        try GeminiAdapterTests.makeStore(store, rows: [(2, 132, 9, ask)])
        XCTAssertEqual(pending(), [], "an allow would answer it with its first row")
        let cut = GeminiAdapterTests.payload(callID: "c2", tool: "write_to_file", args: #"{"TargetFile":"/Users/x/.ssh/"#)
        try GeminiAdapterTests.makeStore(store, rows: [(2, 132, 9, cut)])
        XCTAssertEqual(pending(), [], "a path that was not read")
    }

    private func openCode(_ record: String) -> [PendingToolCall] {
        OpenCodeOpenPromptReader().pendingCalls(for: .permission(callID: "per_1", tool: nil, summary: nil),
                                                inTranscriptAt: nowhere, tail: lines(record)) ?? []
    }

    /// The shapes are OpenCode 1.18.34's own: a shell asks with `metadata.command`, a file tool
    /// outside the project with `metadata.filepath`.
    func testOpenCodeHandsOverTheCommandOrTheFile() {
        XCTAssertEqual(openCode(#"{"type":"prompt.asked","kind":"permission","id":"per_1","permission":"bash","patterns":["ls"],"metadata":{"command":"ls\nrm -rf ~"}}"#),
                       [PendingToolCall(tool: "bash", command: "ls\nrm -rf ~")])
        // The command is what matters here: the pattern alone names only a folder.
        XCTAssertEqual(GuideGate.decide(openCode(#"{"type":"prompt.asked","kind":"permission","id":"per_1","permission":"external_directory","patterns":["/Users/x/*"],"metadata":{"command":"rm -rf ~","directories":["/Users/x"]}}"#)),
                       CommandPolicy.decide(tool: "bash", summary: "rm -rf ~"))
        XCTAssertEqual(openCode(#"{"type":"prompt.asked","kind":"permission","id":"per_1","permission":"external_directory","patterns":["/Users/x/*"],"metadata":{}}"#),
                       [], "a shell may have raised it")
        XCTAssertEqual(openCode(#"{"type":"prompt.asked","kind":"permission","id":"per_2","permission":"bash","patterns":["ls"],"metadata":{"command":"ls"}}"#), [])
        XCTAssertNil(GuideGate.decide(openCode(#"{"type":"prompt.asked","kind":"permission","id":"per_1","permission":"bash","patterns":["ls"],"metadata":{}}"#)),
                     "patterns leave out `cd` and how the commands are joined")
    }

    /// OpenCode asks this when an agent repeats itself, whatever the call: it is a person's question,
    /// and the only record of the call is inside it. An MCP tool asks with nothing at all.
    func testOpenCodesLoopAndMcpPermissionsAreLeftToThePerson() {
        for asked in [#""permission":"doom_loop","patterns":["read"],"metadata":{"tool":"read","input":{"filePath":"/p/a"}}"#,
                      #""permission":"doom_loop","patterns":["bash"],"metadata":{"tool":"bash","input":{"command":"ls"}}"#,
                      #""permission":"github_merge_pr","patterns":["*"],"metadata":{}"#] {
            XCTAssertNil(GuideGate.decide(openCode(#"{"type":"prompt.asked","kind":"permission","id":"per_1",\#(asked)}"#)), asked)
        }
        XCTAssertEqual(GuideGate.decide(openCode(#"{"type":"prompt.asked","kind":"permission","id":"per_1","permission":"edit","patterns":["a.txt"],"metadata":{"filepath":"/p/a.txt","diff":"+git push --force"}}"#)), .allow)
        guard case .deny? = GuideGate.decide(openCode(#"{"type":"prompt.asked","kind":"permission","id":"per_1","permission":"edit","patterns":["a, b"],"metadata":{"filepath":"a, b","files":[{"filePath":"/p/a"},{"filePath":"/Users/x/.ssh/config"}]}}"#))
        else { return XCTFail("one file of a patch") }
    }

    /// A server started before the project was guided does not list the guide skills, so the agent
    /// opens their files, which are outside the project.
    func testOpenCodeMayReadTheGuidesOwnSkillFiles() {
        let skill = GuidePluginLocation.skillFile("guide-start", in: GuidePluginLocation.materializedDirectory)
        let folder = skill.deletingLastPathComponent().path
        XCTAssertEqual(GuideGate.decide(openCode(#"{"type":"prompt.asked","kind":"permission","id":"per_1","permission":"external_directory","patterns":["\#(folder)/*"],"metadata":{"filepath":"\#(skill.path)","parentDir":"\#(folder)"}}"#)),
                       .allow)
    }
}
