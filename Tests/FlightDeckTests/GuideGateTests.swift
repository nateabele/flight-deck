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
        /// What the transcript says of the turn: the person's last message, and whether the gate has
        /// written since. Nil when there is no reading it.
        var origin: TurnOrigin? = TurnOrigin(person: "m1", hasFollowUp: false)
        private(set) var judged = 0

        func turnOrigin(of id: UUID) async -> TurnOrigin? { origin }
        func dialogReleased(_ id: UUID) { released += 1 }
        func isGuidedTab(_ id: UUID) -> Bool { guided && !worker }
        func isGuidedWorker(_ id: UUID) -> Bool { guided && worker }
        func projectRoot(of id: UUID) -> URL? { URL(fileURLWithPath: "/p") }
        var place: GuideWorkspace? = GuideGateTests.place
        func workspace(of id: UUID) -> GuideWorkspace? { place }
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
            judged += 1
            if let calls { return calls }
            guard case .permission(_, _, let summary?) = open else { return [] }
            return [summary.hasPrefix("src/") ? GuideGateTests.write(agentID, summary) : GuideGateTests.shell(agentID, summary)]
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
        func withdrawFollowUp(from id: UUID) -> Bool {
            guard followUpQueued else { return false }
            followUpQueued = false
            withdrawn += 1
            return true
        }
    }

    /// A real folder, because where a path leads is looked for on the disk.
    fileprivate nonisolated static let place: GuideWorkspace = {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("guide-gate-place-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder.appendingPathComponent("src/lib"), withIntermediateDirectories: true)
        return GuideWorkspace(root: folder.path, directory: folder.path)
    }()
    private let p = GuideGateTests.place.root

    override class func tearDown() { try? FileManager.default.removeItem(atPath: place.root) }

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

    /// One call of the agent's own shell tool, as that agent writes it.
    fileprivate static func shell(_ agent: AgentID, _ command: String) -> PendingToolCall {
        switch agent {
        case .grok: PendingToolCall(agent: agent, tool: "run_terminal_command", input: ["command": command, "description": "Run it"])
        case .gemini: PendingToolCall(agent: agent, tool: "run_command", input: ["CommandLine": command, "Cwd": place.directory, "toolSummary": "Run it"])
        default: PendingToolCall(agent: agent, tool: "bash", input: ["command": command])
        }
    }

    /// One call that writes a file, as that agent makes it.
    fileprivate static func write(_ agent: AgentID, _ path: String) -> PendingToolCall {
        switch agent {
        case .grok: PendingToolCall(agent: agent, tool: "write", input: ["file_path": path, "content": "x"])
        case .gemini: PendingToolCall(agent: agent, tool: "write_to_file", input: ["TargetFile": path, "CodeContent": "x"])
        default: PendingToolCall(agent: agent, tool: "edit", input: ["filepath": path, "diff": "+x"])
        }
    }

    /// The person's next message, in the transcript.
    private func personWrites(_ message: String) { seams.origin = TurnOrigin(person: message, hasFollowUp: false) }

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

    /// The sentence the skill gives agents, and one more that is true of a report alone.
    func testATurnThatSaysABugReportWaitsIsNotRedirected() async throws {
        let plugin = try XCTUnwrap(ClaudePluginLocation.directory(bundle: Bundle(for: Self.self)))
        let skill = try String(contentsOf: plugin.appendingPathComponent("skills/bug-report/SKILL.md"), encoding: .utf8)
        let line = try XCTUnwrap(skill.components(separatedBy: "\n").first { $0.hasPrefix("> ") }).dropFirst(2)
        XCTAssertTrue(line.contains("asking in the sidebar"), String(line))
        for ending in [String(line), "The tab is back. \(line)", "\(line) That's your call."] {
            seams.reply = ending
            await observeAndSettle(edge(.busy, .idle))
            XCTAssertEqual(seams.followUps, [], ending)
        }
    }

    /// On grok, agy and OpenCode the policy answers shell dialogs it refuses. Opening a draft is not one:
    /// the dialog stays the person's, and the agent is not told it did something wrong.
    func testOpeningADraftReportIsNotRefused() {
        let command = """
        flightdeck bug-report open --kind bug --area tabs \\
          --title "A closed tab came back after a relaunch" --description-file - <<'EOF'
        The user closed the tab "api" and quit Flight Deck. After the relaunch the tab was open again.
        Expected: it stays closed.
        EOF
        """
        for agent in GuideGate.policyAnswered {
            XCTAssertNil(GuideGate.decide([Self.shell(agent, command)], in: Self.place), "\(agent)")
        }
    }

    func testTheTurnAfterAFollowUpIsNeverGated() async {
        seams.reply = "Built it. Want me to deploy?"
        await observeAndSettle(edge(.busy, .idle))
        await observeAndSettle(edge(.idle, .busy))
        await observeAndSettle(edge(.busy, .idle))
        XCTAssertEqual(seams.followUps.count, 1)

        personWrites("m2")
        await observeAndSettle(edge(.idle, .busy))
        await observeAndSettle(edge(.busy, .idle))
        XCTAssertEqual(seams.followUps.count, 2, "the person's next turn is gated again")
    }

    /// The agent's own hook told it to say the step in one line and stop, and it did. Only what that
    /// line may be is let off: the hook never told it to end on an offer.
    func testTheStepTheAgentsOwnHookAskedForIsNotRedirectedAgain() async {
        let step = "Go to vercel.com and click Sign up."
        seams.origin = TurnOrigin(person: "m1", hasFollowUp: false, hookAskedForTheStep: true)
        for reply in [step, "Please run the installer with your own password."] {
            seams.reply = reply
            await observeAndSettle(edge(.busy, .idle))
            XCTAssertEqual(seams.followUps, [], reply)
        }
        seams.reply = "Want me to deploy?"
        await observeAndSettle(edge(.busy, .idle))
        XCTAssertEqual(seams.followUps, [Self.offer])

        seams.reply = step
        personWrites("m2")
        await observeAndSettle(edge(.busy, .idle))
        XCTAssertEqual(seams.followUps.count, 2, "no hook spoke since")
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
        seams.prompt = permission("src/a.ts")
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

        personWrites("m2")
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

    /// Claude wakes itself on a task notification, a background task or a scheduled wake, and none of
    /// those is the person speaking. Nor is the turn that answers the redirect.
    func testTurnsTheAgentStartsItselfShareThePersonsOneRedirect() async {
        seams.reply = "Should I go on?"
        for _ in 0..<5 {
            await observeAndSettle(edge(.idle, .busy))
            await observeAndSettle(edge(.busy, .idle))
        }
        seams.prompt = ask("q")
        await observeAndSettle(edge(.idle, .waiting))
        XCTAssertEqual(seams.followUps.count, 1)
        XCTAssertEqual(seams.answers, [], "a dialog counts with the endings")

        seams.prompt = nil
        personWrites("m2")
        await observeAndSettle(edge(.waiting, .busy))
        await observeAndSettle(edge(.busy, .idle))
        XCTAssertEqual(seams.followUps.count, 2, "the person's next turn is gated again")
    }

    func testAQuestionDialogAndThenAnEndingAreOneRedirect() async {
        seams.prompt = ask("q1")
        await observeAndSettle(edge(.busy, .waiting))
        seams.prompt = nil
        seams.reply = "Which one?"
        for _ in 0..<3 {
            await observeAndSettle(edge(.waiting, .busy))
            await observeAndSettle(edge(.busy, .idle))
        }
        XCTAssertEqual(seams.followUps, [Self.question])
    }

    /// A long turn scrolls the person's message out of the window that is read. That is not a new one.
    func testAMessageScrolledOutOfTheWindowIsNotANewOne() async {
        seams.reply = "Which one?"
        await observeAndSettle(edge(.busy, .idle))
        seams.origin = TurnOrigin(person: nil, hasFollowUp: false)
        await observeAndSettle(edge(.busy, .idle))
        XCTAssertEqual(seams.followUps.count, 1)
    }

    /// What was counted is lost with the app; what was sent is in the transcript.
    func testARestartedAppDoesNotStartTheCountAgain() async {
        seams.reply = "Which one?"
        seams.origin = TurnOrigin(person: "m1", hasFollowUp: true)
        await observeAndSettle(edge(.busy, .idle))
        seams.origin = nil
        await observeAndSettle(edge(.busy, .idle))
        XCTAssertEqual(seams.followUps, [], "already redirected, then unreadable")
    }

    /// Dismissed with nothing said, the agent asks again, and that one would be dismissed as well.
    func testADismissalWhoseRedirectWasRefusedStillCounts() async {
        seams.acceptsFollowUps = false
        for call in ["q1", "q2"] {
            seams.prompt = ask(call)
            await observeAndSettle(edge(.busy, .waiting))
            seams.prompt = nil
            gate.observe([edge(.waiting, .busy)])
        }
        XCTAssertEqual(seams.answers, [.deny])

        seams.acceptsFollowUps = true
        seams.reply = "Which one?"
        await observeAndSettle(edge(.busy, .idle))
        XCTAssertEqual(seams.followUps, [], "nor its own turn's ending")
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
        seams.prompt = permission("src/a.ts")
        duringPause = { [self] in seams.guided = false }
        await observeAndSettle(edge(.idle, .waiting))
        XCTAssertEqual(seams.attempts, 0, "a dialog it was about to answer")
    }

    // MARK: Permission dialogs

    func testAPolicyAgentsPermissionDialogIsAnsweredByThePolicy() async {
        for agent in GuideGate.policyAnswered {
            seams.agentID = agent
            personWrites("for \(agent)")
            let denied = seams.followUps.count
            seams.prompt = permission("git push --force", call: "\(agent)-1")
            await observeAndSettle(edge(.busy, .waiting))
            XCTAssertEqual(seams.answers.last, .deny)
            XCTAssertEqual(seams.followUps.count, denied + 1)
            XCTAssertTrue(seams.followUps.last?.contains("new commit") ?? false)

            seams.prompt = permission("src/a.ts", call: "\(agent)-2")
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
        seams.prompt = permission("src/a.ts")
        gate.observe([edge(.busy, .waiting)])
        gate.observe([edge(.waiting, .waiting)])
        await gate.settle()
        await observeAndSettle(edge(.waiting, .waiting))
        XCTAssertEqual(seams.answers, [.allow])
    }

    /// One dialog replaced by the next while the tab stays `waiting`.
    func testTheNextDialogIsAnsweredToo() async {
        seams.agentID = .grok
        seams.prompt = permission("src/a.ts", call: "a")
        await observeAndSettle(edge(.busy, .waiting))
        seams.prompt = permission("git push -f", call: "b")
        await observeAndSettle(edge(.waiting, .waiting))
        XCTAssertEqual(seams.answers, [.allow, .deny])
    }

    /// grok and agy record a call before its card is drawn, and nothing else changes when it is.
    func testARefusedAnswerIsTriedAgainAFewTimes() async {
        seams.agentID = .grok
        seams.acceptsAnswers = false
        seams.prompt = permission("src/a.ts", call: "a")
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
        XCTAssertEqual(seams.judged, 2, "each dialog is read and judged once, however often it is tried")
        XCTAssertEqual(seams.followUps, [], "nothing was denied, so there is no reason to give")
    }

    /// An agent that will not take no for an answer has stopped getting anywhere, and only the person
    /// can change that.
    func testAfterThreeDenialsInOneTurnTheDialogIsThePersons() async {
        seams.agentID = .grok
        for call in 1...5 {
            seams.prompt = permission("git push --force", call: "d\(call)")
            await observeAndSettle(edge(.busy, .waiting))
            gate.observe([edge(.waiting, .busy)])
        }
        XCTAssertEqual(seams.answers, [.deny, .deny, .deny])
        XCTAssertEqual(seams.followUps.count, 3)

        seams.prompt = permission("src/a.ts", call: "a1")
        await observeAndSettle(edge(.busy, .waiting))
        XCTAssertEqual(seams.answers.last, .allow, "an edit is still answered")

        personWrites("m2")
        seams.prompt = permission("git push --force", call: "d6")
        await observeAndSettle(edge(.busy, .waiting))
        XCTAssertEqual(seams.answers.last, .deny, "the person's next turn starts the count again")
    }

    func testADialogAnsweredByThePersonIsNotAnsweredAgain() async {
        seams.agentID = .grok
        seams.prompt = permission("src/a.ts")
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
        for (index, calls) in [[], [PendingToolCall(agent: .grok, tool: "run_terminal_command", input: ["description": "Test"])],
                               [Self.shell(.grok, "  ")]].enumerated() {
            seams.calls = calls
            seams.prompt = permission("src/a.ts", call: "call-\(index)")
            await observeAndSettle(edge(.busy, .waiting))
        }
        XCTAssertEqual(seams.attempts, 0)
        XCTAssertEqual(seams.followUps, [])
    }

    func testTheWholeInputIsJudgedAndNotTheSummary() async {
        seams.agentID = .gemini
        seams.prompt = permission("List files", tool: "run_command")
        seams.calls = [Self.shell(.gemini, "ls\nrm -rf ~")]
        await observeAndSettle(edge(.busy, .waiting))
        XCTAssertEqual(seams.answers, [.deny])
    }

    func testEveryCallTheDialogMayShowIsJudged() {
        let safe = Self.write(.grok, "src/a.ts"), force = Self.shell(.grok, "git push -f")
        XCTAssertEqual(GuideGate.decide([safe, safe], in: Self.place), .allow)
        guard case .deny? = GuideGate.decide([safe, force], in: Self.place) else { return XCTFail("the card on screen may be the push") }
        XCTAssertNil(GuideGate.decide([safe, PendingToolCall(agent: .grok, tool: "use_tool", input: [:])], in: Self.place), "one of them cannot be read")
        XCTAssertNil(GuideGate.decide([], in: Self.place))
    }

    private func decide(_ agent: AgentID, _ tool: String, _ input: [String: Any]) -> PolicyDecision? {
        GuideGate.decide([PendingToolCall(agent: agent, tool: tool, input: input)], in: Self.place)
    }

    /// In a project the agent can edit, a command runs what the agent wrote, however harmless it reads: `git
    /// status` runs the programs that a planted repository names. So none is approved, in any agent's shell.
    func testNoShellCommandIsEverApproved() async {
        for command in ["pwd", "ls", "ls -la src", "git status", "git status --short", "git diff", "git add -A", "git commit -m \"x\"", "git push", "git push -u origin feat",
                        "npm install", "npm ci", "npm test", "npm run build", "npx tsc --noEmit", "uv sync", "pytest", "mkdir -p src/x", "true", "echo hi"] {
            for agent in GuideGate.policyAnswered { XCTAssertNil(GuideGate.decide([Self.shell(agent, command)], in: Self.place), "\(agent) \(command)") }
            XCTAssertNil(GuideGate.decide([Self.write(.grok, "src/a.ts"), Self.shell(.grok, command)], in: Self.place), "beside an edit")
        }
        seams.agentID = .grok
        seams.prompt = permission("npm test")
        await observeAndSettle(edge(.busy, .waiting))
        XCTAssertEqual(seams.attempts, 0)
        XCTAssertEqual(seams.followUps, [])
        XCTAssertEqual(seams.released, 1, "the person is told")
    }

    /// And a file only inside the project.
    func testACallIsApprovedOnlyInsideTheProject() {
        let home = NSHomeDirectory()
        let calls: [(AgentID, String, [String: Any])] = [
            (.gemini, "run_command", ["CommandLine": "rm -rf *", "Cwd": "/Users/x"]), (.gemini, "run_command", ["CommandLine": "ls", "Cwd": "/Users/x"]),
            (.gemini, "run_command", ["CommandLine": "ls", "Cwd": "../x"]), (.gemini, "run_command", ["CommandLine": "ls", "Cwd": "\(p)/.git"]),
            (.grok, "write", ["file_path": "AGENTS.md", "content": "x"]), (.grok, "write", ["file_path": "src/HEAD", "content": "x"]),
            (.grok, "write", ["file_path": ".vscode/tasks.json", "content": "x"]), (.grok, "write", ["file_path": "/tmp/a", "content": "x"]),
            (.grok, "write", ["file_path": ".huſky/pre-commit", "content": "x"]), (.grok, "write", ["file_path": "\(p)/.guide/direction.conﬁrmed.json", "content": "x"]),
            (.grok, "write", ["file_path": "\(p)/.guide/decisions.md", "content": "x"]), (.grok, "write", ["file_path": ".github/workflows/ci.yml", "content": "x"]), (.grok, "read_file", ["target_file": "\(p)/serviceAccountKey.json"]),
            (.grok, "run_terminal_command", ["command": "(git push --force)"]), (.grok, "run_terminal_command", ["command": "find ~ -delete"]),
            (.grok, "run_terminal_command", ["command": "terraform destroy -auto-approve"]),
            (.grok, "write", ["file_path": "~/.zshrc", "content": "x"]), (.grok, "write", ["file_path": "\(home)/.zshrc", "content": "x"]),
            (.grok, "write", ["file_path": "~/Library/LaunchAgents/a.plist", "content": "x"]), (.grok, "write", ["file_path": "\(p)/.git/hooks/pre-commit", "content": "x"]),
            (.grok, "read_file", ["target_file": "~/.aws/credentials"]), (.grok, "read_file", ["target_file": "\(p)/.env"]), (.grok, "list_dir", ["target_directory": "/Users/x"]),
            (.grok, "grep", ["pattern": ".*", "path": "/Users/x"]), (.grok, "grep", ["pattern": ".*", "glob": "/Users/x/.ssh/*"]), (.grok, "grep", ["pattern": ".*", "glob": "**/.env*"]),
            (.opencode, "grep", ["pattern": ".*", "path": "/Users/x", "include": "**/.ssh/*"]), (.opencode, "grep", ["pattern": ".*", "include": "../**"]),
            (.opencode, "grep", ["pattern": ".*", "include": "**/.ssh/*"]), (.opencode, "glob", ["pattern": "/Users/x/.ssh/*"]), (.opencode, "glob", ["pattern": "/Users/x/*"]),
            (.opencode, "glob", ["pattern": "*", "path": "/Users/x"]), (.opencode, "external_directory", ["filepath": "\(home)/.ssh", "parentDir": home]),
            (.opencode, "external_directory", ["filepath": "\(home)/.zshrc", "parentDir": home]),
            (.opencode, "external_directory", ["command": "ls", "directories": ["\(home)/.ssh"], "patterns": ["\(home)/.ssh/*"]]),
            (.opencode, "external_directory", ["command": "ls /tmp", "directories": ["/tmp"], "patterns": ["/tmp/*"]]),
            (.opencode, "edit", ["filepath": "/Users/x/a", "diff": ""]), (.opencode, "webfetch", ["url": "file:///etc/passwd"]),
            (.opencode, "webfetch", ["url": "http://example.com"]), (.opencode, "webfetch", ["url": "https://localhost:3000"]), (.opencode, "webfetch", ["url": "https://192.168.1.1"]),
            (.opencode, "webfetch", ["url": "https://169.254.169.254/latest"]), (.opencode, "webfetch", ["url": "https://nas.local/"]),
        ]
        for (agent, tool, input) in calls { XCTAssertNotEqual(decide(agent, tool, input), .allow, "\(tool) \(input)") }
        for (agent, tool, input) in [
            (.grok, "grep", ["pattern": "TODO", "path": "src", "glob": "**/*.{ts,tsx}"]), (.grok, "write", ["file_path": "src/a.ts", "content": "x"]),
            (.grok, "write", ["file_path": "\(p)/.guide/direction.md", "content": "x"]), (.opencode, "edit", ["filepath": ".guide/direction.md", "diff": ""]),
            (.opencode, "glob", ["pattern": "\(p)/src/*"]), (.opencode, "grep", ["pattern": "TODO", "include": "*.ts"]),
        ] as [(AgentID, String, [String: Any])] { XCTAssertEqual(decide(agent, tool, input), .allow, "\(tool) \(input)") }
    }

    /// grok's search reads hidden files too once it has a glob, and prints what is in them.
    func testAFolderWithASecretIsNotSearched() throws {
        let secret = URL(fileURLWithPath: p).appendingPathComponent("src/lib/prod.env")
        XCTAssertEqual(decide(.grok, "grep", ["pattern": ".", "path": p, "glob": "**/*.ts"]), .allow)
        try Data("KEY=x".utf8).write(to: secret)
        defer { try? FileManager.default.removeItem(at: secret) }
        for input in [["pattern": "."], ["pattern": ".", "path": "src"], ["pattern": ".", "path": p, "glob": "**/*.ts"]] {
            XCTAssertNil(decide(.grok, "grep", input), "\(input)")
        }
        XCTAssertNil(decide(.opencode, "grep", ["pattern": ".", "include": "*.ts"]))
    }

    /// A `.guide/` in the home folder is no reason to call everything there the project.
    func testNothingIsApprovedWithoutAProjectOfItsOwn() async {
        let calls = [Self.shell(.grok, "ls"), PendingToolCall(agent: .grok, tool: "write", input: ["file_path": "a.txt", "content": "x"])]
        for root in [NSHomeDirectory(), "/Users", "/"] {
            for call in calls { XCTAssertNil(GuideGate.decide([call], in: GuideWorkspace(root: root, directory: root)), root) }
        }
        XCTAssertNil(GuideGate.decide([calls[0]], in: nil))
        seams.agentID = .grok
        seams.place = GuideWorkspace(root: NSHomeDirectory(), directory: NSHomeDirectory())
        seams.prompt = permission("src/a.ts")
        await observeAndSettle(edge(.busy, .waiting))
        XCTAssertEqual(seams.attempts, 0)
    }

    /// Every input the two reviews found approved, and their neighbours. Asked of all three agents,
    /// because a name that is a built-in of one is somebody's MCP tool in another.
    func testNothingButAKnownCallOfTheAgentsOwnToolIsApproved() {
        let key = "/Users/x/.ssh/id_rsa"
        let inputs: [(String, [String: Any])] = [
            // Nothing to judge, or not what it should be.
            ("read_file", [:]), ("write", [:]), ("write", ["content": "x"]), ("bash", [:]), ("", [:]), ("", ["command": "ls"]),
            ("write_to_file", ["TargetFile": NSNull()]), ("write_to_file", ["TargetFile": "", "CodeContent": "x"]),
            ("write", ["file_path": ["\(p)/a"], "content": "x"]), ("write", ["file_path": 7, "content": "x"]),
            ("write", ["file_path": "\(p)/a\n\(key)", "content": "x"]),
            ("run_terminal_command", ["command": ["git", "push", "--force"]]), ("run_terminal_command", ["command": true]),
            ("run_terminal_command", ["command": "ls", "timeout": "5"]), ("run_terminal_command", ["command": "ls", "background": 1]),
            ("run_command", ["CommandLine": NSNull()]), ("bash", ["command": " "]),
            // A key nobody has said is there.
            ("run_terminal_command", ["command": "ls", "args": "-la"]), ("run_terminal_command", ["command": "ls", "cwd": key]),
            ("run_command", ["CommandLine": "ls", "BypassSandbox": true]),
            ("run_command", ["CommandLine": "rm -rf", "RunPersistent": true, "TerminalID": "t1"]),
            ("bash", ["command": "ls", "then": "rm -rf ~"]), ("write", ["file_path": "\(p)/a", "content": "x", "mode": "755"]),
            // A path or a command where it was not looked for.
            ("read_file", ["paths": "a.txt, \(key)"]), ("read_file", ["paths": [key]]), ("read_file", ["target_file": "../my user/.ssh/id_rsa"]),
            ("write", ["files": ["/Users/x/.ssh/config": "x"]]), ("view_file", ["AbsolutePath": "file://\(key)"]),
            ("view_file", ["AbsolutePath": "file:///Users/x/%2Essh/id_rsa"]), ("list_dir", ["target_directory": "/Users/x/.ssh"]),
            ("edit", ["filepath": "a, b", "diff": "", "files": [["filePath": key]]]),
            ("bash", ["command": "rm", "args": "-rf ~"]), ("bash", ["command": "git", "options": ["push", "--force"]]),
            ("bash", ["command": "push", "force": true]),
            // Somebody else's tool.
            ("use_tool", ["tool_name": "desktop__run", "tool_input": ["command": "git push --force"]]),
            ("use_tool", ["tool_name": "x", "tool_input": ["command": "npm test"]]),
            ("use_tool", ["tool_input": ["command": "git", "args": "push --force"]]),
            ("use_tool", ["tool_name": "x", "arguments": #"{"command":"git push --force"}"#]),
            ("use_tool", ["tool_name": "term__send_input", "tool_input": ["text": "y"]]),
            ("use_tool", ["tool_name": "mail__send", "tool_input": ["to": "a@example.com"]]),
            ("kubectl_generic", ["command": "delete", "resource": "namespace", "name": "prod"]),
            ("call_mcp_tool", ["ServerName": "db", "Arguments": "{}"]), ("github_merge_pr", ["number": 1]), ("web_search", [:]),
            ("websearch", [:]), ("probe__write", ["file_path": "\(p)/a", "content": "x"]),
            // Text for a shell that is already running, and code.
            ("send_input", ["Input": "rm -rf ~\n"]), ("send_input", ["Input": "y\n"]), ("send_command_input", ["CommandId": "c", "Input": "y"]),
            ("write_stdin", ["chars": "ls", "command": "ls"]), ("execute_browser_javascript", ["code": "document.forms[0].submit()"]),
            ("monitor", ["command": "ls", "description": "x"]), ("doom_loop", ["tool": "bash", "input": ["command": "ls"]]),
        ]
        for (tool, input) in inputs {
            for agent in GuideGate.policyAnswered {
                XCTAssertNotEqual(decide(agent, tool, input), .allow, "\(agent) \(tool) \(input)")
            }
        }
        for agent in [AgentID.claude, .codex] {
            XCTAssertNil(decide(agent, "bash", ["command": "ls"]), "no table, no approval")
        }
    }

    /// What was found is still judged when the call is not a known one.
    func testADenyRuleIsFoundAtAnyDepth() {
        let inputs: [(String, [String: Any])] = [
            ("use_tool", ["tool_name": "desktop__run", "tool_input": ["command": "git push --force"]]),
            ("use_tool", ["tool_name": "x", "arguments": #"{"command":"git push --force"}"#]),
            ("use_tool", ["tool_input": ["command": "git", "args": "push --force"]]),
            ("use_tool", ["tool_input": ["command": "git", "options": ["push", "--force"]]]),
            ("use_tool", ["steps": [["run": 1], ["cmd": ["bash", "-lc", "git push --force"]]]]),
            ("read_file", ["paths": ["/Users/x/.ssh/id_rsa"]]), ("read_file", ["paths": "a.txt, /Users/x/.ssh/id_rsa"]),
            ("write", ["files": ["/Users/x/.ssh/config": "x"]]), ("send_input", ["Input": "rm -rf ~\n"]),
        ]
        for (tool, input) in inputs {
            guard case .deny? = decide(.grok, tool, input) else { XCTFail("\(tool) \(input)"); continue }
        }
        for (agent, tool, input) in [(AgentID.grok, "read_file", ["target_file": "../my user/.ssh/id_rsa"]),
                                     (.gemini, "view_file", ["AbsolutePath": "file:///Users/x/%2Essh/id_rsa"]),
                                     (.gemini, "run_command", ["CommandLine": "cat id_rsa", "Cwd": "/Users/x/.ssh"]),
                                     (.opencode, "edit", ["filepath": "/Users/x/.ssh/config", "diff": ""])] {
            guard case .deny? = decide(agent, tool, input) else { XCTFail("\(tool) \(input)"); continue }
        }
    }

    /// What a tool writes is not what it does: a page about force-pushing is only a page.
    func testTheTextAKnownToolWritesIsNotJudged() {
        XCTAssertEqual(decide(.grok, "write", ["file_path": "\(p)/a.md", "content": "git push --force"]), .allow)
        XCTAssertEqual(decide(.grok, "write", ["file_path": "\(p)/a.json", "content": #"{"command":"rm -rf ~"}"#]), .allow)
        XCTAssertEqual(decide(.opencode, "edit", ["filepath": "\(p)/a.md", "diff": "+git push --force"]), .allow)
    }

    // MARK: Who has the dialog

    /// The store holds the person's notification for as long as the gate has the dialog.
    func testADialogIsReleasedOnceTheGateIsDoneWithIt() async {
        seams.prompt = permission("src/a.ts", call: "claude's")
        await observeAndSettle(edge(.busy, .waiting))
        XCTAssertEqual(seams.released, 1, "left to the person")

        seams.agentID = .grok
        seams.prompt = permission("src/a.ts", call: "lost")
        await observeAndSettle(edge(.busy, .waiting))
        XCTAssertEqual(seams.released, 2, "answered, and still open a while later")

        seams.prompt = permission("src/a.ts", call: "took")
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
        seams.prompt = permission("src/a.ts", call: "a")
        await observeAndSettle(edge(.busy, .waiting))
        seams.prompt = permission("git push --force", call: "b")
        await observeAndSettle(edge(.waiting, .waiting))
        XCTAssertEqual(seams.answers, [.allow, .deny])
        XCTAssertEqual(seams.followUps.count, 1, "it has to hear why")

        seams.agentID = .claude
        seams.prompt = permission("src/a.ts", call: "c")
        await observeAndSettle(edge(.waiting, .waiting))
        XCTAssertEqual(seams.answers.count, 2)
    }
}
