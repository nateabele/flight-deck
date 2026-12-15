import FleetKit
import GuideKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// The gate's rules, against a recorded app. What the app does with them is `GuideGateWiringTests`.
@MainActor
final class GuideGateTests: XCTestCase {
    private final class FakeSeams: GuideGateSeams {
        var guided = true, worker = false
        var agentID: AgentID = .claude
        var idle = true, queued = false
        var reply: String?
        /// Runs while the reply is being read, which in the app is a trip off the main actor.
        var duringRead: () -> Void = {}
        var prompt: OpenPrompt?
        /// What the transcript holds for the open dialog; nil stands for "the summary, whole".
        var calls: [PendingToolCall]?
        var acceptsAnswers = true, acceptsFollowUps = true
        /// Whether an accepted follow-up stays queued rather than being typed at once.
        var holdsFollowUps = false

        private(set) var answers: [PromptAnswer] = []
        private(set) var attempts = 0
        private(set) var followUps: [String] = []
        private(set) var withdrawn = 0
        var followUpQueued = false

        func isGuidedTab(_ id: UUID) -> Bool { guided && !worker }
        func isGuidedWorker(_ id: UUID) -> Bool { guided && worker }
        func projectRoot(of id: UUID) -> URL? { URL(fileURLWithPath: "/p") }
        func agent(of id: UUID) -> AgentID? { agentID }
        func isIdle(_ id: UUID) -> Bool { idle }
        func hasQueuedPrompt(_ id: UUID) -> Bool { queued || followUpQueued }
        func lastReply(of id: UUID) async -> String? {
            duringRead()
            return reply
        }
        func openCall(of id: UUID) -> String? { prompt?.callID }
        func openPrompt(of id: UUID) -> OpenPrompt? { prompt }
        func pendingCalls(for open: OpenPrompt, in id: UUID) -> [PendingToolCall] {
            if let calls { return calls }
            guard case .permission(_, let tool?, let summary?) = open else { return [] }
            return [PendingToolCall(tool: tool, command: summary)]
        }
        func answer(_ open: OpenPrompt, _ answer: PromptAnswer, in id: UUID) -> Bool {
            attempts += 1
            guard acceptsAnswers else { return false }
            answers.append(answer)
            return true
        }
        func submitFollowUp(_ text: String, to id: UUID) -> Bool {
            guard acceptsFollowUps else { return false }
            followUps.append(text)
            followUpQueued = holdsFollowUps
            return true
        }
        func isFollowUpQueued(_ id: UUID) -> Bool { followUpQueued }
        func withdrawFollowUp(from id: UUID) -> Bool {
            guard followUpQueued else { return false }
            followUpQueued = false
            withdrawn += 1
            return true
        }
    }

    private let tab = UUID()
    private let seams = FakeSeams()
    private var confirmed = true
    private var briefReads = 0
    /// Runs in the wait before the gate acts, where a person or another event can get in first.
    private var duringPause: () -> Void = {}
    private lazy var gate = GuideGate(
        seams: seams,
        briefState: { [unowned self] _ in
            briefReads += 1
            return confirmed
                ? .confirmed(BriefConfirmation(digest: "d", confirmedAt: Date(timeIntervalSince1970: 0), via: "test"))
                : .draft(digest: "d")
        },
        pause: { [unowned self] in duringPause() })

    private static let offer = GuideGate.followUpPrefix + TurnJudge.reasons[.offer]!
    private static let question = GuideGate.followUpPrefix + TurnJudge.reasons[.question]!

    private func edge(_ old: SessionActivity?, _ new: SessionActivity?) -> StatusTransition {
        StatusTransition(id: tab, old: old.map { SessionStatus(activity: $0) }, new: new.map { SessionStatus(activity: $0) })
    }

    private func observeAndSettle(_ transitions: StatusTransition...) async {
        gate.observe(transitions)
        await gate.settle()
    }

    private func permission(_ summary: String?, tool: String = "Bash", call: String = "call-1") -> OpenPrompt {
        .permission(callID: call, tool: tool, summary: summary)
    }

    private let ask = OpenPrompt.question(callID: "call-q", [PromptQuestion(question: "Red or blue?", options: [.init(label: "Red")])])

    // MARK: A turn that ends on a question, an offer or a hand-back

    func testAnOfferEndingGetsOneFollowUp() async {
        seams.reply = "Built it. Want me to deploy?"
        await observeAndSettle(edge(.busy, .idle))
        XCTAssertEqual(seams.followUps, [Self.offer])
    }

    func testTheTurnAfterAFollowUpIsNeverGated() async {
        seams.reply = "Built it. Want me to deploy?"
        await observeAndSettle(edge(.busy, .idle))
        await observeAndSettle(edge(.idle, .busy))
        await observeAndSettle(edge(.busy, .idle))
        XCTAssertEqual(seams.followUps.count, 1)

        await observeAndSettle(edge(.idle, .busy))
        await observeAndSettle(edge(.busy, .idle))
        XCTAssertEqual(seams.followUps.count, 2, "only that one turn is let off")
    }

    func testACleanEndingAndAnUnreadableOneGetNothing() async {
        seams.reply = "Deployed it."
        await observeAndSettle(edge(.busy, .idle))
        seams.reply = nil
        await observeAndSettle(edge(.busy, .idle))
        XCTAssertEqual(seams.followUps, [])
    }

    func testNothingHappensBeforeTheBriefIsConfirmed() async {
        confirmed = false
        seams.agentID = .grok
        seams.reply = "Want me to deploy?"
        await observeAndSettle(edge(.busy, .idle))
        seams.prompt = ask
        await observeAndSettle(edge(.busy, .waiting))
        seams.prompt = permission("npm test")
        await observeAndSettle(edge(.waiting, .waiting))
        XCTAssertEqual(seams.followUps, [])
        XCTAssertEqual(seams.attempts, 0)
    }

    func testANonGuidedTabIsIgnored() async {
        seams.guided = false
        seams.agentID = .grok
        seams.reply = "Want me to deploy?"
        await observeAndSettle(edge(.busy, .idle))
        seams.prompt = permission("git push --force")
        await observeAndSettle(edge(.busy, .waiting))
        XCTAssertEqual(seams.followUps, [])
        XCTAssertEqual(seams.attempts, 0)
        XCTAssertEqual(briefReads, 0, "a developer's tab costs no disk read")
    }

    /// A fleet commits on any tab's change, and every commit names every tab.
    func testTheBriefIsReadOnlyForATurnEndOrAnOpenDialog() async {
        await observeAndSettle(edge(.idle, .idle), edge(.idle, .busy), edge(.busy, .busy), edge(.waiting, .waiting),
                               edge(nil, .idle), edge(.busy, nil), edge(nil, nil))
        XCTAssertEqual(briefReads, 0)
    }

    // MARK: A person who got there first

    /// The reply is read a moment after the turn ends, and the person may have moved by then.
    func testNothingIsSentOnceThePersonHasMovedOn() async {
        seams.reply = "Want me to deploy?"
        let moves: [(String, () -> Void)] = [
            ("a new turn", { [self] in gate.observe([edge(.idle, .busy)]) }),
            ("not idle", { [self] in seams.idle = false }),
            ("a message of theirs is queued", { [self] in seams.queued = true }),
            ("a message of theirs was accepted", { [self] in gate.promptAccepted(for: tab) }),
            ("guided mode went off", { [self] in seams.guided = false }),
            ("the brief is being amended", { [self] in confirmed = false }),
            ("the tab closed", { [self] in gate.tabClosed(tab) }),
        ]
        for (name, move) in moves {
            (seams.idle, seams.queued, seams.guided, confirmed) = (true, false, true, true)
            seams.duringRead = move
            await observeAndSettle(edge(.busy, .idle))
            XCTAssertEqual(seams.followUps, [], name)
        }
    }

    /// Esc is a person stopping the agent. The abort is reported after the turn's end by codex and
    /// grok, and before it by OpenCode.
    func testAnInterruptedTurnIsNotGated() async {
        seams.reply = "Want me to deploy?"
        duringPause = { [self] in gate.turnAborted(tab) }
        await observeAndSettle(edge(.busy, .idle))
        XCTAssertEqual(seams.followUps, [], "reported after the end")

        duringPause = {}
        seams.idle = false
        gate.turnAborted(tab)
        seams.idle = true
        await observeAndSettle(edge(.busy, .idle))
        XCTAssertEqual(seams.followUps, [], "reported before it")

        await observeAndSettle(edge(.idle, .busy))
        await observeAndSettle(edge(.busy, .idle))
        XCTAssertEqual(seams.followUps.count, 1, "the next turn is gated again")
    }

    func testAnAbortReportedLateTakesBackAQueuedFollowUp() async {
        seams.reply = "Want me to deploy?"
        seams.holdsFollowUps = true
        await observeAndSettle(edge(.busy, .idle))
        XCTAssertTrue(seams.followUpQueued)
        gate.turnAborted(tab)
        XCTAssertFalse(seams.followUpQueued)
    }

    /// Queued behind a draft, say. Typed after the person's own message, it would answer a turn
    /// that is over.
    func testAQueuedFollowUpIsDroppedOnceThePersonSendsAMessage() async {
        seams.reply = "Want me to deploy?"
        seams.holdsFollowUps = true
        await observeAndSettle(edge(.busy, .idle))
        await observeAndSettle(edge(.idle, .busy))
        XCTAssertFalse(seams.followUpQueued, "typed at the desk")

        await observeAndSettle(edge(.busy, .idle))
        XCTAssertEqual(seams.followUps.count, 2, "and the turn they started is gated like any other")
        gate.promptAccepted(for: tab)
        XCTAssertFalse(seams.followUpQueued, "sent from the phone")
    }

    func testARefusedFollowUpLeavesTheNextTurnGated() async {
        seams.reply = "Want me to deploy?"
        seams.acceptsFollowUps = false
        await observeAndSettle(edge(.busy, .idle))
        seams.acceptsFollowUps = true
        await observeAndSettle(edge(.busy, .idle))
        XCTAssertEqual(seams.followUps, [Self.offer])
    }

    /// Reopening a closed tab reuses its id, and the store keeps its queue for the reopen.
    func testClosingATabForgetsItsFollowUp() async {
        seams.reply = "Want me to deploy?"
        seams.holdsFollowUps = true
        await observeAndSettle(edge(.busy, .idle))
        gate.tabClosed(tab)
        XCTAssertFalse(seams.followUpQueued)
        seams.holdsFollowUps = false
        await observeAndSettle(edge(.busy, .idle))
        XCTAssertEqual(seams.followUps.count, 2, "the reopened tab's first turn is not let off")
    }

    // MARK: Question dialogs

    func testANativeQuestionDialogIsDismissedAndRedirected() async {
        seams.prompt = ask
        await observeAndSettle(edge(.busy, .waiting))
        XCTAssertEqual(seams.answers, [.deny])
        XCTAssertEqual(seams.followUps, [Self.question])
    }

    /// Dismissing can end the turn (claude, codex) with the redirect still queued. That end is not
    /// the redirect's own turn, so it must not use up the one pass.
    func testTheDismissedTurnsEndDoesNotSpendThePass() async {
        seams.prompt = ask
        seams.holdsFollowUps = true
        await observeAndSettle(edge(.busy, .waiting))
        seams.prompt = nil
        seams.reply = "Which one?"
        await observeAndSettle(edge(.waiting, .busy))
        XCTAssertTrue(seams.followUpQueued, "the same turn going on is not the person's message")
        await observeAndSettle(edge(.busy, .idle))
        seams.followUpQueued = false   // typed
        await observeAndSettle(edge(.idle, .busy))
        await observeAndSettle(edge(.busy, .idle))
        XCTAssertEqual(seams.followUps, [Self.question])
    }

    /// grok ends a denied turn as `cancelled`, which reads as an interrupt. The reason must still arrive.
    func testTheGatesOwnDenyIsNotAnInterrupt() async {
        seams.agentID = .grok
        seams.holdsFollowUps = true
        seams.prompt = permission("git push --force")
        await observeAndSettle(edge(.busy, .waiting))
        seams.prompt = nil
        gate.observe([edge(.waiting, .idle)])
        gate.turnAborted(tab)
        XCTAssertTrue(seams.followUpQueued)
    }

    func testASignInIsLeftToThePerson() async {
        seams.prompt = .signIn(callID: "s", url: "https://example.com")
        await observeAndSettle(edge(.busy, .waiting))
        XCTAssertEqual(seams.attempts, 0)
        XCTAssertEqual(seams.followUps, [])
    }

    // MARK: Permission dialogs

    func testAPolicyAgentsPermissionDialogIsAnsweredByThePolicy() async {
        for agent in GuideGate.policyAnswered {
            seams.agentID = agent
            let denied = seams.followUps.count
            seams.prompt = permission("git push --force", call: "\(agent)-1")
            await observeAndSettle(edge(.busy, .waiting))
            XCTAssertEqual(seams.answers.last, .deny)
            XCTAssertEqual(seams.followUps.count, denied + 1)
            XCTAssertTrue(seams.followUps.last?.contains("new commit") ?? false)

            seams.prompt = permission("npm test", call: "\(agent)-2")
            await observeAndSettle(edge(.busy, .waiting))
            XCTAssertEqual(seams.answers.last, .allow)
            XCTAssertEqual(seams.followUps.count, denied + 1)
        }
    }

    /// Their own reviewers already decided to ask; approving what they flagged would defeat them.
    func testClaudeAndCodexPermissionDialogsAreLeftToAutoMode() async {
        for agent in [AgentID.claude, .codex] {
            seams.agentID = agent
            for command in ["npm test", "git push --force"] {
                seams.prompt = permission(command, call: "\(agent)-\(command)")
                await observeAndSettle(edge(.busy, .waiting))
            }
        }
        XCTAssertEqual(seams.attempts, 0)
        XCTAssertEqual(seams.followUps, [])
    }

    func testAPromptIsHandledOnceAcrossTicks() async {
        seams.agentID = .grok
        seams.prompt = permission("npm test")
        gate.observe([edge(.busy, .waiting)])
        gate.observe([edge(.waiting, .waiting)])
        await gate.settle()
        await observeAndSettle(edge(.waiting, .waiting))
        XCTAssertEqual(seams.answers, [.allow])
    }

    /// One dialog replaced by the next while the tab stays `waiting`.
    func testTheNextDialogIsAnsweredToo() async {
        seams.agentID = .grok
        seams.prompt = permission("npm test", call: "a")
        await observeAndSettle(edge(.busy, .waiting))
        seams.prompt = permission("git push -f", call: "b")
        await observeAndSettle(edge(.waiting, .waiting))
        XCTAssertEqual(seams.answers, [.allow, .deny])
    }

    /// grok and agy record a call before its card is drawn, and nothing else changes when it is.
    func testARefusedAnswerIsTriedAgainAFewTimes() async {
        seams.agentID = .grok
        seams.acceptsAnswers = false
        seams.prompt = permission("npm test", call: "a")
        duringPause = { [self] in if seams.attempts == 1 { seams.acceptsAnswers = true } }
        await observeAndSettle(edge(.busy, .waiting))
        XCTAssertEqual(seams.answers, [.allow])

        duringPause = {}
        seams.acceptsAnswers = false
        seams.prompt = permission("git push --force", call: "b")
        let before = seams.attempts
        await observeAndSettle(edge(.waiting, .waiting))
        await observeAndSettle(edge(.waiting, .waiting))
        XCTAssertEqual(seams.attempts - before, 3, "then it is the person's")
        XCTAssertEqual(seams.followUps, [], "nothing was denied, so there is no reason to give")
    }

    func testADialogAnsweredByThePersonIsNotAnsweredAgain() async {
        seams.agentID = .grok
        seams.prompt = permission("npm test")
        duringPause = { [self] in
            seams.prompt = nil
            gate.observe([edge(.waiting, .busy)])
        }
        gate.observe([edge(.busy, .waiting)])
        await gate.settle()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(seams.attempts, 0)
    }

    // MARK: What the policy may judge

    func testAnUnreadableCommandIsLeftToThePerson() async {
        seams.agentID = .grok
        for (index, calls) in [[], [PendingToolCall(tool: "run_terminal_command")],
                               [PendingToolCall(tool: "Bash", command: "  ")]].enumerated() {
            seams.calls = calls
            seams.prompt = permission("npm test", call: "call-\(index)")
            await observeAndSettle(edge(.busy, .waiting))
        }
        XCTAssertEqual(seams.attempts, 0)
        XCTAssertEqual(seams.followUps, [])
    }

    func testTheWholeInputIsJudgedAndNotTheSummary() async {
        seams.agentID = .gemini
        seams.prompt = permission("List files", tool: "run_command")
        seams.calls = [PendingToolCall(tool: "run_command", command: "ls\nrm -rf ~")]
        await observeAndSettle(edge(.busy, .waiting))
        XCTAssertEqual(seams.answers, [.deny])
    }

    func testEveryCallTheDialogMayShowIsJudged() {
        let safe = PendingToolCall(tool: "Bash", command: "ls"), force = PendingToolCall(tool: "Bash", command: "git push -f")
        XCTAssertEqual(GuideGate.decide([safe, safe]), .allow)
        guard case .deny? = GuideGate.decide([safe, force]) else { return XCTFail("the card on screen may be the push") }
        XCTAssertNil(GuideGate.decide([safe, PendingToolCall(tool: "Bash")]), "one of them cannot be read")
        XCTAssertNil(GuideGate.decide([]))
    }

    func testAFileToolIsJudgedByItsPaths() {
        XCTAssertEqual(GuideGate.decide([PendingToolCall(tool: "write", input: ["file_path": "/p/a.txt", "content": "git push --force"])]), .allow)
        guard case .deny? = GuideGate.decide([PendingToolCall(tool: "view_file", input: ["AbsolutePath": "/Users/x/.ssh/id_ed25519"])])
        else { return XCTFail("an SSH key") }
    }

    // MARK: Swarm workers

    /// `BLOCKED:` is how a worker reaches the swarm, so its endings and questions are its own.
    func testASwarmWorkerIsNotGated() async {
        seams.worker = true
        seams.reply = "BLOCKED: need an API key?"
        await observeAndSettle(edge(.busy, .idle))
        seams.prompt = ask
        await observeAndSettle(edge(.busy, .waiting))
        XCTAssertEqual(seams.followUps, [])
        XCTAssertEqual(seams.attempts, 0)
    }

    func testAWorkersPermissionDialogIsStillAnsweredByThePolicy() async {
        seams.worker = true
        seams.agentID = .opencode
        seams.prompt = permission("npm test", call: "a")
        await observeAndSettle(edge(.busy, .waiting))
        seams.prompt = permission("git push --force", call: "b")
        await observeAndSettle(edge(.waiting, .waiting))
        XCTAssertEqual(seams.answers, [.allow, .deny])
        XCTAssertEqual(seams.followUps.count, 1, "it has to hear why")

        seams.agentID = .claude
        seams.prompt = permission("npm test", call: "c")
        await observeAndSettle(edge(.waiting, .waiting))
        XCTAssertEqual(seams.answers.count, 2)
    }
}

/// The gate through the real store, prompt service and readers.
@MainActor
final class GuideGateWiringTests: XCTestCase {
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
        let gate = GuideGate(seams: seams, pause: {})
        store.guideGate = gate
        let tab = store.newSession(in: project, agent: agent).id
        spy.events.removeAll()
        keep += [store, prompts, timeline, spy]
        return Fixture(store: store, prompts: prompts, seams: seams, gate: gate, spy: spy, tab: tab)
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
                                                  inTranscriptAt: paths.transcript(conversation), tail: [])
        }
        let push = GeminiAdapterTests.payload(callID: "c1", tool: "run_command", args: #"{"CommandLine":"git push -f","Cwd":"/p"}"#)
        let list = GeminiAdapterTests.payload(callID: "c2", tool: "run_command", args: #"{"CommandLine":"ls","toolSummary":"List"}"#)
        try GeminiAdapterTests.makeStore(store, rows: [(1, 132, 9, push), (2, 132, 9, list)])
        XCTAssertEqual(Set(pending().map(\.command)), ["git push -f", "ls"])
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
                                                inTranscriptAt: nowhere, tail: lines(record))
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

    /// A server started before the project was guided does not list the guide skills, so the agent
    /// opens their files, which are outside the project.
    func testOpenCodeMayReadTheGuidesOwnSkillFiles() {
        let skill = GuidePluginLocation.skillFile("guide-start", in: GuidePluginLocation.materializedDirectory)
        let folder = skill.deletingLastPathComponent().path
        XCTAssertEqual(GuideGate.decide(openCode(#"{"type":"prompt.asked","kind":"permission","id":"per_1","permission":"external_directory","patterns":["\#(folder)/*"],"metadata":{"filepath":"\#(skill.path)","parentDir":"\#(folder)"}}"#)),
                       .allow)
    }
}
