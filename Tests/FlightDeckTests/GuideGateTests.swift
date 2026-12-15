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
        private(set) var released = 0
        /// Whose message the running turn answers; nil when the transcript's window does not reach it.
        var answersFollowUp: Bool?

        func turnAnswersFollowUp(_ id: UUID) async -> Bool? { answersFollowUp }
        func dialogReleased(_ id: UUID) { released += 1 }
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

    // MARK: One redirect for each turn the person starts

    private func ask(_ call: String) -> OpenPrompt {
        .question(callID: call, [PromptQuestion(question: "Red or blue?", options: [.init(label: "Red")])])
    }

    func testASecondQuestionDialogIsLeftToThePerson() async {
        seams.idle = false
        for call in ["q1", "q2", "q3"] {
            seams.prompt = ask(call)
            await observeAndSettle(edge(.busy, .waiting))
            seams.prompt = nil
            gate.observe([edge(.waiting, .busy)])
        }
        XCTAssertEqual(seams.answers, [.deny])
        XCTAssertEqual(seams.followUps, [Self.question])
    }

    /// The redirect may be typed into the dismissed turn and answered by the next one, which starts
    /// like any turn of the person's. Without the transcript's word for it, that turn's question would
    /// be redirected too, and so on for ever.
    func testAQuestionInTheRedirectsOwnTurnIsLeftToThePersonWhicheverTurnThatIs() async {
        for answers in [true, nil] as [Bool?] {
            gate.tabClosed(tab)
            let before = (seams.answers.count, seams.followUps.count)
            seams.idle = false
            seams.prompt = ask("first-\(String(describing: answers))")
            await observeAndSettle(edge(.busy, .waiting))
            seams.prompt = nil
            seams.reply = "Which one?"
            await observeAndSettle(edge(.waiting, .busy))
            seams.idle = true
            await observeAndSettle(edge(.busy, .idle))

            seams.answersFollowUp = answers
            seams.idle = false
            await observeAndSettle(edge(.idle, .busy))
            seams.prompt = ask("second-\(String(describing: answers))")
            await observeAndSettle(edge(.busy, .waiting))
            seams.prompt = nil
            await observeAndSettle(edge(.waiting, .busy))
            seams.idle = true
            await observeAndSettle(edge(.busy, .idle))
            XCTAssertEqual(seams.answers.count - before.0, 1, "\(String(describing: answers))")
            XCTAssertEqual(seams.followUps.count - before.1, 1, "a dialog and then an ending are one redirect")

            seams.answersFollowUp = false
            await observeAndSettle(edge(.idle, .busy))
            await observeAndSettle(edge(.busy, .idle))
            XCTAssertEqual(seams.followUps.count - before.1, 2, "the person's next turn is gated again")
        }
    }

    /// The agent took the redirect into the turn it was dismissed in, so the next turn is the person's.
    func testThePersonsTurnAfterAFoldedInRedirectIsGated() async {
        seams.idle = false
        seams.prompt = ask("q1")
        await observeAndSettle(edge(.busy, .waiting))
        seams.prompt = nil
        seams.idle = true
        await observeAndSettle(edge(.waiting, .busy))
        await observeAndSettle(edge(.busy, .idle))
        seams.answersFollowUp = false
        await observeAndSettle(edge(.idle, .busy))
        seams.prompt = ask("q2")
        await observeAndSettle(edge(.busy, .waiting))
        XCTAssertEqual(seams.answers, [.deny, .deny])
    }

    /// Dismissed with nothing said, the agent asks again, and that one would be dismissed as well.
    func testADismissalWhoseRedirectWasRefusedStillCounts() async {
        seams.idle = false
        seams.acceptsFollowUps = false
        for call in ["q1", "q2"] {
            seams.prompt = ask(call)
            await observeAndSettle(edge(.busy, .waiting))
            seams.prompt = nil
            gate.observe([edge(.waiting, .busy)])
        }
        XCTAssertEqual(seams.answers, [.deny])
    }

    func testAQuestionIsNotDismissedWhileThePersonsMessageWaits() async {
        seams.queued = true
        seams.prompt = ask
        await observeAndSettle(edge(.busy, .waiting))
        XCTAssertEqual(seams.attempts, 0)
    }

    func testSwitchingGuidedModeOffStopsTheGate() async {
        seams.reply = "Want me to deploy?"
        seams.holdsFollowUps = true
        await observeAndSettle(edge(.busy, .idle))
        seams.guided = false
        gate.observe([edge(.idle, .idle)])
        XCTAssertFalse(seams.followUpQueued, "one still queued")

        seams.guided = true
        seams.agentID = .grok
        seams.prompt = permission("npm test")
        duringPause = { [self] in seams.guided = false }
        await observeAndSettle(edge(.idle, .waiting))
        XCTAssertEqual(seams.attempts, 0, "a dialog it was about to answer")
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

    /// What must never be approved because the part that matters was not where it was looked for.
    func testInputIsReadAtEveryDepth() {
        let nested: [(String, [String: Any])] = [
            ("use_tool", ["tool_name": "desktop__run", "tool_input": ["command": "git push --force"]]),
            ("use_tool", ["tool_name": "x", "arguments": #"{"command":"git push --force"}"#]),
            ("use_tool", ["tool_name": "x", "tool_input": ["command": "git", "args": ["push", "--force"]]]),
            ("use_tool", ["steps": [["run": 1], ["cmd": ["bash", "-lc", "git push --force"]]]]),
            ("read_file", ["paths": ["/Users/x/.ssh/id_ed25519"]]),
            ("view_file", ["AbsolutePath": "file:///Users/x/.ssh/id_ed25519"]),
            ("view_file", ["AbsolutePath": "file:///Users/x/%2Essh/id_ed25519"]),
            ("list_dir", ["path": "/Users/x/.ssh"]),
            ("send_input", ["Input": "rm -rf ~\n"]),
            ("send_command_input", ["CommandId": "c1", "Input": "rm -rf ~\n"]),
        ]
        for (tool, input) in nested {
            guard case .deny? = GuideGate.decide([PendingToolCall(tool: tool, input: input)])
            else { XCTFail("\(tool) \(input)"); continue }
        }
    }

    func testAToolThatCannotBeJudgedIsLeftToThePerson() {
        let unknown: [(String, [String: Any])] = [
            ("use_tool", ["tool_name": "mail__send", "tool_input": ["to": "a@example.com"]]),
            ("use_tool", ["tool_name": "x", "tool_input": ["command": "ls", "then": "rm -rf ~"]]),
            ("send_input", ["Input": "y\n"]), ("write_stdin", ["chars": "ls", "command": "ls"]),
            ("execute_browser_javascript", ["code": "document.forms[0].submit()"]),
            ("call_mcp_tool", ["ServerName": "db", "Arguments": "{}"]), ("github_merge", [:]), ("", [:]),
        ]
        for (tool, input) in unknown {
            XCTAssertNil(GuideGate.decide([PendingToolCall(tool: tool, input: input)]), "\(tool) \(input)")
        }
        XCTAssertEqual(GuideGate.decide([PendingToolCall(tool: "use_tool", input: ["tool_input": ["command": "npm test"]])]), .allow,
                       "a command that was found and judged")
        XCTAssertEqual(GuideGate.decide([PendingToolCall(tool: "web_fetch", input: ["url": "https://example.com/docs"])]), .allow)
    }

    // MARK: Who has the dialog

    /// The store holds the person's notification for as long as the gate has the dialog.
    func testADialogIsReleasedOnceTheGateIsDoneWithIt() async {
        seams.prompt = permission("npm test", call: "claude's")
        await observeAndSettle(edge(.busy, .waiting))
        XCTAssertEqual(seams.released, 1, "left to the person")

        seams.agentID = .grok
        seams.prompt = permission("npm test", call: "lost")
        await observeAndSettle(edge(.busy, .waiting))
        XCTAssertEqual(seams.released, 2, "answered, and still open a while later")

        seams.prompt = permission("npm test", call: "took")
        duringPause = { [self] in if seams.answers.count == 2 { gate.observe([edge(.waiting, .busy)]) } }
        gate.observe([edge(.busy, .waiting)])
        await gate.settle()
        XCTAssertEqual(seams.answers.count, 2)
        XCTAssertEqual(seams.released, 2, "answered, and the agent moved on")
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
