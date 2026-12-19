import FleetKit
import XCTest
@testable import FlightDeckMobile

/// What an utterance does to the target (spec §4.3, §4.4, §4.6, §4.7, §6.2): the commander over
/// a real `VoiceSession`, with a fake fleet, speaker and clock.
@MainActor
final class VoiceCommanderTests: XCTestCase {
    private var fleet: FakeFleetPort!
    private var speaker: FakeSpeaker!
    private var clock: ManualClock!
    private var settings: VoiceSettings!
    private var voice: VoiceSession!
    private var commander: VoiceCommander!

    private let seed = UUID()
    private let auth = UUID()

    private let rustOrGo = PromptQuestion(
        question: "Which language?", options: [.init(label: "Rust"), .init(label: "Go (Recommended)"), .init(label: "Zig")]
    )

    override func setUp() async throws {
        try await super.setUp()
        fleet = FakeFleetPort()
        speaker = FakeSpeaker()
        clock = ManualClock()
        settings = isolatedVoiceSettings()
        // No follow-up window: it opens the mic and holds the queue, which is VoiceSession's to test.
        settings.followUpSeconds = 0
        voice = VoiceSession(
            fleet: fleet, settings: settings, makeListener: { FakeListener() },
            speaker: speaker, audio: FakeVoiceAudio(), permissions: FakePermissions(),
            scheduler: clock.scheduler
        )
        fleet.voiceSessions = [session(seed, "Seed", "idle"), session(auth, "Auth", "idle")]
        let on = await voice.turnOn()
        XCTAssertTrue(on)
        fleet.publish(fleet.voiceSessions)
        commander = VoiceCommander(fleet: fleet, session: voice, scheduler: clock.scheduler)
        voice.focusedSession = seed
    }

    private func session(
        _ id: UUID, _ title: String, _ activity: String?, planGate: WirePlanGate? = nil,
        call: OpenPromptIdentity = .unreported
    ) -> WireSession {
        WireSession(id: id, title: title, agent: "claude", activity: activity, planGate: planGate, openPromptCall: call)
    }

    /// Replaces one session in the fleet without telling the announcer, so only the commander
    /// sees the change.
    private func set(_ id: UUID, _ change: (inout WireSession) -> Void) {
        guard let i = fleet.voiceSessions.firstIndex(where: { $0.id == id }) else { return }
        change(&fleet.voiceSessions[i])
    }

    private func waiting(on prompt: OpenPrompt, _ id: UUID? = nil) {
        let id = id ?? seed
        set(id) {
            $0.activity = "waiting"
            $0.openPromptCall = .call(prompt.callID)
        }
        fleet.prompts[id] = prompt
    }

    private func gate(_ call: String = "toolu_plan", plan: String? = "# Seed the cache\n\nSteps.") -> WirePlanGate {
        WirePlanGate(callID: call, tier: "verdict", plan: plan, startedAt: "", annotationCount: 0)
    }

    private let userTurn = TimelineItem(id: "1#0", kind: .userTurn, status: .complete, body: .init(text: "go"))

    private func reply(_ text: String, _ id: String = "2#0") -> TimelineItem {
        TimelineItem(id: id, kind: .assistantText, status: .complete, body: .init(text: text))
    }

    /// The `ExitPlanMode` call a verdict-tier gate names, holding the plan in its input.
    private func exitPlanMode(_ callID: String, plan: String, id: String = "3#0") -> TimelineItem {
        let escaped = plan
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        return TimelineItem(
            id: id, kind: .toolCall, status: .complete,
            body: .init(text: "{\"plan\": \"\(escaped)\"}", tool: "ExitPlanMode", callID: callID)
        )
    }

    /// Thirty one-line items: several chunks of about forty words.
    private var longPlan: String {
        "# Big plan\n\n" + (1...30).map { "- Item number \($0) is here" }.joined(separator: "\n")
    }

    private func openPlan(_ gate: WirePlanGate) {
        set(seed) { $0.activity = "waiting"; $0.planGate = gate }
    }

    /// Every line spoken so far, letting each finish so the queue moves on.
    private var spoken: [String] {
        for _ in 0..<40 { speaker.finishCurrent() }
        return speaker.spoken
    }

    private func say(_ text: String) { commander.handle(text) }

    // MARK: Prompts (§4.6, §4.7 implicit)

    func testSentPromptCarriesVoiceTrue() {
        say("fix the build")
        XCTAssertTrue(fleet.sentCommands.isEmpty, "a prompt waits out the undo")
        guard case .undo(let text, let deadline)? = commander.pending else { return XCTFail("no undo pending") }
        XCTAssertEqual(text, "fix the build")
        XCTAssertEqual(deadline, clock.now.addingTimeInterval(2))

        clock.advance(2)
        guard case .prompt(let id, let token, let text2, let isVoice)? = fleet.sentCommands.first else {
            return XCTFail("sent \(fleet.sentCommands)")
        }
        XCTAssertEqual(id, seed)
        XCTAssertEqual(text2, "fix the build")
        XCTAssertTrue(isVoice)
        XCTAssertNil(commander.pending)
        XCTAssertEqual(spoken.last, "Sent.")

        // The ack is not the turn; the Mac typing the prompt is (§6.2).
        XCTAssertTrue(voice.turns.active.isEmpty)
        fleet.onPromptTyped?(seed, token)
        XCTAssertEqual(voice.turns.active, [seed])
    }

    func testEachSendHasAFreshToken() {
        say("one thing")
        clock.advance(2)
        say("another thing")
        clock.advance(2)
        let tokens = fleet.sentCommands.compactMap { command -> UUID? in
            if case .prompt(_, let token, _, _) = command { return token }
            return nil
        }
        XCTAssertEqual(tokens.count, 2)
        XCTAssertNotEqual(tokens[0], tokens[1])
    }

    func testUndoCancelsBeforeSend() {
        say("fix the build")
        clock.advance(1)
        commander.undo()
        XCTAssertNil(commander.pending)
        clock.advance(5)
        XCTAssertTrue(fleet.sentCommands.isEmpty)
        XCTAssertFalse(spoken.contains("Sent."))

        // "stop" cancels it too.
        say("fix the build")
        say("stop")
        clock.advance(5)
        XCTAssertTrue(fleet.sentCommands.isEmpty)
        XCTAssertNil(commander.pending)
    }

    func testVoiceOffDropsPendingCommand() {
        say("fix the build")
        voice.turnOff()
        clock.advance(5)
        XCTAssertTrue(fleet.sentCommands.isEmpty)
        XCTAssertTrue(spoken.isEmpty)
    }

    /// N-3: turning voice off cancels a pending readback, so a "confirm" after turning it back
    /// on inside the 8 s fires nothing from the earlier session.
    func testVoiceOffCancelsPendingReadback() async {
        set(seed) { $0.activity = "busy" }
        say("interrupt")
        XCTAssertNotNil(commander.pending)
        voice.turnOff()
        XCTAssertNil(commander.pending)
        let on = await voice.turnOn()
        XCTAssertTrue(on)
        clock.advance(1)
        say("confirm")
        XCTAssertTrue(fleet.interrupts.isEmpty)
        XCTAssertEqual(spoken.last, VoiceLines.nothingToConfirm)
    }

    /// N-3: the undo is cancelled too, at once rather than at fire time.
    func testVoiceOffCancelsPendingUndo() {
        say("fix the build")
        voice.turnOff()
        XCTAssertNil(commander.pending)
    }

    func testDisconnectedRefusesAndQueuesNothing() {
        fleet.isConnected = false
        say("fix the build")
        XCTAssertEqual(spoken.last, VoiceLines.notConnected)
        XCTAssertNil(commander.pending)
        clock.advance(5)
        XCTAssertTrue(fleet.sentCommands.isEmpty)
    }

    func testDisconnectedFailureSpeaksNotConnected() {
        fleet.reply = .failure(.disconnected)
        say("fix the build")
        clock.advance(2)
        XCTAssertEqual(fleet.sentCommands.count, 1)
        XCTAssertEqual(spoken.last, VoiceLines.notConnected)
        XCTAssertFalse(spoken.contains("Sent."))
    }

    // MARK: Permission (§4.6)

    func testAllowSendsAtOnceAndBeginsTurn() {
        waiting(on: .permission(callID: "toolu_1", tool: "Bash", summary: "ls"))
        say("yes")
        guard case .answerPrompt(let id, _, let call, let answer, _, let isVoice)? = fleet.sentCommands.first else {
            return XCTFail("sent \(fleet.sentCommands)")
        }
        XCTAssertEqual(id, seed)
        XCTAssertEqual(call, "toolu_1")
        XCTAssertEqual(answer, .allow)
        XCTAssertTrue(isVoice)
        XCTAssertNil(commander.pending, "allow does not wait out an undo")
        XCTAssertEqual(spoken.last, VoiceLines.allowed)
        XCTAssertEqual(voice.turns.active, [seed], "an acked allow begins the voice turn")
    }

    func testDenyIsNotAVoiceTurn() {
        waiting(on: .permission(callID: "toolu_1", tool: "Bash", summary: "ls"))
        say("deny")
        guard case .answerPrompt(_, _, _, let answer, _, _)? = fleet.sentCommands.first else {
            return XCTFail("sent \(fleet.sentCommands)")
        }
        XCTAssertEqual(answer, .deny)
        XCTAssertEqual(spoken.last, VoiceLines.denied)
        XCTAssertTrue(voice.turns.active.isEmpty)
    }

    func testPromptChangedFailureSpeaksMovedOnAndRereads() {
        waiting(on: .permission(callID: "toolu_1", tool: "Bash", summary: "ls"))
        fleet.reply = nil
        say("allow")
        // The Mac had already moved to the next dialog.
        waiting(on: .permission(callID: "toolu_2", tool: "Edit", summary: "main.swift"))
        fleet.release(.failure(.server(code: "prompt_changed")))
        XCTAssertEqual(Array(spoken.suffix(2)), [
            VoiceLines.movedOn,
            VoiceLines.permission("Seed", tool: "Edit", summary: "main.swift"),
        ])
        XCTAssertTrue(voice.turns.active.isEmpty)
    }

    /// Waiting, but no dialog or gate could be found: words aimed at the dialog are never
    /// typed to the agent as a prompt.
    func testWaitingTargetWithoutPromptRefusesFreeText() {
        set(seed) { $0.activity = "waiting"; $0.openPromptCall = .call("toolu_unseen") }
        say("yes")
        say("two")
        clock.advance(5)
        XCTAssertTrue(fleet.sentCommands.isEmpty)
        XCTAssertNil(commander.pending)
        XCTAssertEqual(spoken, [VoiceLines.useScreen, VoiceLines.useScreen])
    }

    func testLateConfirmIsSwallowed() {
        set(seed) { $0.activity = "busy" }
        say("interrupt")
        speaker.finishCurrent()
        clock.advance(8)
        XCTAssertNil(commander.pending)
        say("confirm")
        clock.advance(5)
        XCTAssertTrue(fleet.sentCommands.isEmpty, "a bare confirm never reaches the agent")
        XCTAssertTrue(fleet.interrupts.isEmpty)
        XCTAssertEqual(spoken.last, VoiceLines.nothingToConfirm)
    }

    func testDisconnectDuringUndoSendsNothing() {
        say("fix the build")
        fleet.isConnected = false
        clock.advance(2)
        XCTAssertTrue(fleet.sentCommands.isEmpty)
        XCTAssertTrue(spoken.contains(VoiceLines.notConnected))
        XCTAssertFalse(spoken.contains(VoiceLines.sent))
    }

    // MARK: Questions (§4.6, §4.7)

    func testPromptChangedOnHeldAnswerSpeaksMovedOnAndRereads() {
        waiting(on: .question(callID: "toolu_q", [rustOrGo]))
        fleet.reply = nil
        say("go")
        clock.advance(2)
        XCTAssertEqual(fleet.sentCommands.count, 1)
        let next = PromptQuestion(question: "Ship it?", options: [.init(label: "Yes"), .init(label: "No")])
        waiting(on: .question(callID: "toolu_next", [next]))
        fleet.release(.failure(.server(code: "prompt_changed")))
        XCTAssertEqual(Array(spoken.suffix(2)), [VoiceLines.movedOn, VoiceLines.question(next, offerOther: false)])
        XCTAssertFalse(spoken.contains { $0.hasPrefix("Answered") })
        XCTAssertTrue(voice.turns.active.isEmpty)
    }

    func testAnswerWaitsOutUndoThenAcks() {
        waiting(on: .question(callID: "toolu_q", [rustOrGo]))
        say("go")
        XCTAssertTrue(fleet.sentCommands.isEmpty)
        clock.advance(2)
        guard case .answerPrompt(_, _, let call, let answer, _, let isVoice)? = fleet.sentCommands.first else {
            return XCTFail("sent \(fleet.sentCommands)")
        }
        XCTAssertEqual(call, "toolu_q")
        XCTAssertEqual(answer, .answers([[AnswerSelection(index: 1, label: "Go (Recommended)")]]))
        XCTAssertTrue(isVoice)
        XCTAssertEqual(spoken.last, "Answered: Go (Recommended).")
        XCTAssertEqual(voice.turns.active, [seed])
    }

    func testMultiQuestionFormWalksThenSendsOnce() {
        let db = PromptQuestion(header: "Storage", question: "Which database?", options: [.init(label: "Postgres"), .init(label: "SQLite")])
        waiting(on: .question(callID: "toolu_q", [rustOrGo, db]))
        say("one")
        XCTAssertNil(commander.pending, "the form is not done")
        XCTAssertEqual(spoken.last, VoiceLines.question(db, offerOther: false))
        say("two")
        clock.advance(2)
        XCTAssertEqual(fleet.sentCommands.count, 1, "one send for the whole form")
        guard case .answerPrompt(_, _, _, let answer, _, _)? = fleet.sentCommands.first else {
            return XCTFail("sent \(fleet.sentCommands)")
        }
        XCTAssertEqual(answer, .answers([
            [AnswerSelection(index: 0, label: "Rust")],
            [AnswerSelection(index: 1, label: "SQLite")],
        ]))
        XCTAssertEqual(spoken.last, "Answered: Rust, SQLite.")
    }

    func testSomethingElseSendsTypedAnswer() {
        set(seed) { $0.acceptsTypedAnswers = true }
        waiting(on: .question(callID: "toolu_q", [rustOrGo]))
        say("something else: use C")
        clock.advance(2)
        guard case .answerPrompt(_, _, _, let answer, _, _)? = fleet.sentCommands.first else {
            return XCTFail("sent \(fleet.sentCommands)")
        }
        XCTAssertEqual(answer, .answers([[AnswerSelection.typed("use C", optionCount: 3)]]))
        XCTAssertEqual(spoken.last, "Answered: use C.")
    }

    func testNoMatchRetriesThenUseScreen() {
        waiting(on: .question(callID: "toolu_q", [rustOrGo]))
        say("banana")
        say("banana")
        say("banana")
        XCTAssertEqual(spoken, [
            VoiceLines.retry(optionCount: 3),
            VoiceLines.question(rustOrGo, offerOther: false),
            VoiceLines.useScreen,
        ])
        XCTAssertTrue(fleet.sentCommands.isEmpty)
    }

    /// Review Focus: the prompt moves on while undo is pending. Dropped, never sent against
    /// the new prompt, and the new one is read.
    func testPendingAnswerDroppedWhenPromptChanges() {
        waiting(on: .question(callID: "toolu_q", [rustOrGo]))
        say("two")
        clock.advance(1)
        let next = PromptQuestion(question: "Ship it?", options: [.init(label: "Yes"), .init(label: "No")])
        waiting(on: .question(callID: "toolu_next", [next]))
        clock.advance(1)
        XCTAssertTrue(fleet.sentCommands.isEmpty, "never sent against the new prompt")
        XCTAssertNil(commander.pending)
        XCTAssertEqual(Array(spoken.suffix(2)), [VoiceLines.movedOn, VoiceLines.question(next, offerOther: false)])
    }

    // MARK: Plan gate (§4.6, §4.7 readback)

    func testApproveReadsBackAndWaitsForConfirm() {
        set(seed) { $0.activity = "waiting"; $0.planGate = gate() }
        say("approve")
        XCTAssertTrue(fleet.sentCommands.isEmpty)
        XCTAssertEqual(spoken.last, "Approve the plan for Seed. Say confirm.")
        guard case .readback(_, let deadline)? = commander.pending else { return XCTFail("no readback") }
        XCTAssertEqual(deadline, clock.now.addingTimeInterval(8))

        say("confirm")
        guard case .resolvePlan(let id, _, let call, let approve, let feedback, let isVoice)? = fleet.sentCommands.first else {
            return XCTFail("sent \(fleet.sentCommands)")
        }
        XCTAssertEqual(id, seed)
        XCTAssertEqual(call, "toolu_plan")
        XCTAssertTrue(approve)
        XCTAssertNil(feedback)
        XCTAssertTrue(isVoice)
        XCTAssertEqual(spoken.last, VoiceLines.approved)
        XCTAssertNil(commander.pending)
    }

    func testReadbackRefusesYes() {
        set(seed) { $0.activity = "waiting"; $0.planGate = gate() }
        say("approve")
        say("yes")
        XCTAssertNil(commander.pending, "anything but confirm cancels the readback")
        say("confirm")
        clock.advance(10)
        XCTAssertFalse(fleet.sentCommands.contains { if case .resolvePlan = $0 { return true }; return false })
    }

    /// N-1: the 8 s start when the readback line has been spoken, not when it was queued, so a
    /// "confirm" late in the window still lands.
    func testReadbackTimesOutEightSecondsAfterTheLineEnds() {
        set(seed) { $0.activity = "waiting"; $0.planGate = gate() }
        say("approve")
        XCTAssertEqual(speaker.spoken.last, "Approve the plan for Seed. Say confirm.")
        clock.advance(3)                       // the line takes a while to say
        XCTAssertNotNil(commander.pending)
        speaker.finishCurrent()
        guard case .readback(_, let deadline)? = commander.pending else { return XCTFail("no readback") }
        XCTAssertEqual(deadline, clock.now.addingTimeInterval(8), "the deadline is reset to the line's end")
        clock.advance(7.9)
        XCTAssertNotNil(commander.pending)
        clock.advance(0.1)
        XCTAssertNil(commander.pending)
        say("confirm")
        clock.advance(10)
        XCTAssertFalse(fleet.sentCommands.contains { if case .resolvePlan = $0 { return true }; return false })
    }

    func testPendingApproveDroppedWhenGateChanges() {
        set(seed) { $0.activity = "waiting"; $0.planGate = gate() }
        say("approve")
        set(seed) { $0.planGate = self.gate("toolu_plan2") }
        say("confirm")
        XCTAssertTrue(fleet.sentCommands.isEmpty)
        XCTAssertEqual(Array(spoken.suffix(2)), [
            VoiceLines.movedOn, VoiceLines.planReady("Seed", planTitle: "Seed the cache"),
        ])
    }

    func testSendBackWaitsOutUndo() {
        set(seed) { $0.activity = "waiting"; $0.planGate = gate() }
        say("send back, add tests first")
        XCTAssertTrue(fleet.sentCommands.isEmpty)
        clock.advance(2)
        guard case .resolvePlan(_, _, _, let approve, let feedback, let isVoice)? = fleet.sentCommands.first else {
            return XCTFail("sent \(fleet.sentCommands)")
        }
        XCTAssertFalse(approve)
        XCTAssertEqual(feedback, "add tests first")
        XCTAssertTrue(isVoice)
        XCTAssertEqual(spoken.last, VoiceLines.sentBack)
        XCTAssertTrue(voice.turns.active.isEmpty, "a send-back is not a voice turn")
    }

    /// A gate wins over the dialog under it: "approve" on an ExitPlanMode permission is the
    /// plan's approve, read back, never an allow sent at once.
    func testGateWinsOverPermissionUnderIt() {
        waiting(on: .permission(callID: "toolu_plan", tool: "ExitPlanMode", summary: nil))
        set(seed) { $0.planGate = gate() }
        say("approve")
        XCTAssertTrue(fleet.sentCommands.isEmpty)
        guard case .readback? = commander.pending else { return XCTFail("no readback") }
    }

    // MARK: Interrupt (§4.6, §6.1)

    func testInterruptReadsBackOnBusyTarget() {
        set(seed) { $0.activity = "busy" }
        say("cancel that")
        XCTAssertTrue(fleet.interrupts.isEmpty)
        XCTAssertEqual(spoken.last, "Interrupt the agent for Seed. Say confirm.")
        say("confirm")
        XCTAssertEqual(fleet.interrupts, [seed])
        XCTAssertEqual(spoken.last, VoiceLines.interrupted)
    }

    func testInterruptConfirmedAfterSessionWentIdleIsNotSent() {
        set(seed) { $0.activity = "busy" }
        say("interrupt")
        set(seed) { $0.activity = "idle" }
        say("confirm")
        XCTAssertTrue(fleet.interrupts.isEmpty, "a tab that finished inside the readback is not interrupted")
        XCTAssertEqual(spoken.last, VoiceLines.notWorking)
    }

    func testInterruptOnIdleTargetSaysNotWorking() {
        say("interrupt")
        XCTAssertNil(commander.pending)
        XCTAssertEqual(spoken.last, VoiceLines.notWorking)
    }

    func testInterruptOnWaitingTargetSaysWaitingNotWorking() {
        waiting(on: .permission(callID: "toolu_1", tool: "Bash", summary: "ls"))
        say("interrupt")
        XCTAssertNil(commander.pending)
        XCTAssertEqual(spoken.last, VoiceLines.waitingNotWorking)
        XCTAssertTrue(fleet.interrupts.isEmpty)
    }

    // MARK: Target (§4.3)

    /// Review Focus: commands that need a target say so; fleet commands still work.
    func testTargetlessCommandSaysNoSession() {
        voice.focusedSession = nil
        XCTAssertNil(voice.target)
        say("fix the build")
        say("read it")
        clock.advance(5)
        XCTAssertTrue(fleet.sentCommands.isEmpty)
        XCTAssertEqual(spoken, [VoiceLines.noSessionNamed, VoiceLines.noSession])
        say("status")
        XCTAssertEqual(spoken.last, "Nothing needs you.")
    }

    func testSayingANameWithNoFocusSelectsThatSession() {
        voice.focusedSession = nil
        say("talk to auth")
        XCTAssertEqual(voice.target, auth)
        XCTAssertEqual(spoken, ["Talking to Auth."])
        XCTAssertTrue(fleet.sentCommands.isEmpty, "a name is never sent as a prompt")
    }

    func testPickedSessionThatIsWaitingReadsItsQuestion() {
        voice.focusedSession = nil
        waiting(on: .permission(callID: "toolu_A", tool: "Bash", summary: "rm -rf build"), auth)
        say("Auth")
        XCTAssertEqual(voice.target, auth)
        XCTAssertEqual(spoken.first, "Talking to Auth.")
        XCTAssertEqual(spoken.count, 2, "the question it is waiting on follows")
    }

    func testAmbiguousNameAsksWhichOne() {
        let other = UUID()
        fleet.voiceSessions = [session(seed, "Fix login", "idle"), session(other, "Fix logout", "idle")]
        voice.focusedSession = nil
        say("fix")
        XCTAssertNil(voice.target)
        XCTAssertEqual(spoken, ["Which one: Fix login, or Fix logout?"])
    }

    func testPendingCommandForClosedTabSaysNoSession() {
        say("fix the build")
        fleet.voiceSessions.removeAll { $0.id == seed }
        clock.advance(2)
        XCTAssertTrue(fleet.sentCommands.isEmpty)
        XCTAssertEqual(spoken.last, VoiceLines.noSession)
    }

    func testNextMovesTargetToNextWaitingSession() {
        voice.focusedSession = nil
        voice.setTarget(seed)
        waiting(on: .permission(callID: "toolu_a", tool: "Bash", summary: "make"), auth)
        say("next")
        XCTAssertEqual(voice.target, auth)
        XCTAssertEqual(spoken.last, VoiceLines.permission("Auth", tool: "Bash", summary: "make"))
    }

    func testOpenItRequestsOpen() {
        say("open it")
        XCTAssertEqual(voice.requestedOpen, seed)
    }

    // MARK: Status and read-outs

    func testStatusDigest() {
        var stopped = session(UUID(), "Builder", "idle")
        stopped.apiError = SessionAPIError(status: 529, kind: "overloaded_error", isTransient: true)
        fleet.voiceSessions = [
            session(seed, "Seed", "waiting"), session(auth, "Auth work here today", "waiting"),
            stopped, session(UUID(), "A", "busy"), session(UUID(), "B", "busy"),
        ]
        say("who's waiting")
        XCTAssertEqual(spoken.last, "Two need you: Seed, Auth work here today. One stopped. Two working.")
    }

    func testReadItReadsBriefThenMore() {
        let long = (1...12).map { "Sentence number \($0) has a few words in it." }.joined(separator: " ")
        fleet.items[seed] = [
            TimelineItem(id: "1#0", kind: .userTurn, status: .complete, body: .init(text: "go")),
            TimelineItem(id: "2#0", kind: .assistantText, status: .complete, body: .init(text: long)),
        ]
        say("read it")
        XCTAssertEqual(
            spoken.last,
            "Sentence number 1 has a few words in it. Sentence number 2 has a few words in it. "
                + VoiceLines.readMoreOffer
        )
        say("read more")
        XCTAssertEqual(spoken.last, (3...6).map { "Sentence number \($0) has a few words in it." }.joined(separator: " "))
    }

    /// I-2: an announced voice reply cut to its brief continues with "read more" from there.
    func testReadMoreContinuesAnAnnouncedVoiceReply() {
        let long = (1...12).map { "Sentence number \($0) has a few words in it." }.joined(separator: " ")
        let token = UUID()
        voice.turns.sent(token: token, session: seed, at: clock.now)
        fleet.onPromptTyped?(seed, token)
        fleet.publish([session(seed, "Seed", "busy"), session(auth, "Auth", "idle")])
        fleet.items[seed] = [
            TimelineItem(id: "1#0", kind: .userTurn, status: .complete, body: .init(text: "go")),
            TimelineItem(id: "2#0", kind: .assistantText, status: .complete, body: .init(text: long)),
        ]
        fleet.publish([session(seed, "Seed", "idle"), session(auth, "Auth", "idle")])
        XCTAssertTrue(spoken.last?.hasSuffix(VoiceLines.readMoreOffer) == true)

        say("read more")
        XCTAssertEqual(spoken.last, (3...6).map { "Sentence number \($0) has a few words in it." }.joined(separator: " "))
    }

    func testReadItSpeaksAShortReplyWhole() {
        fleet.items[seed] = [
            TimelineItem(id: "2#0", kind: .assistantText, status: .complete, body: .init(text: "Done. Tests pass. Pushed.")),
        ]
        say("read it")
        XCTAssertEqual(spoken.last, "Done. Tests pass. Pushed.")
        say("more")
        XCTAssertEqual(spoken.last, VoiceLines.endOfReply)
    }

    // MARK: "Read it" reads what is open

    /// Before the fix the agent's silence since the prompt made this "Nothing to read.", with a
    /// plan open on screen.
    func testReadItReadsAnOpenPlanWhenTheAgentHasSaidNothing() {
        openPlan(gate())
        fleet.items[seed] = [userTurn]
        say("read it")
        XCTAssertEqual(spoken.last, "Seed the cache. Steps.")
    }

    func testReadItPrefersTheOpenPlanOverAnOlderReply() {
        openPlan(gate())
        fleet.items[seed] = [userTurn, reply("An older reply about something else.")]
        say("read it")
        XCTAssertEqual(spoken.last, "Seed the cache. Steps.")
    }

    func testReadItFindsAPlanHeldOnlyInTheTranscript() {
        openPlan(gate("toolu_plan", plan: nil))
        fleet.items[seed] = [
            userTurn,
            exitPlanMode("toolu_other", plan: "# Some other plan"),
            exitPlanMode("toolu_plan", plan: "# From the transcript\n\nDo it."),
        ]
        say("read it")
        XCTAssertEqual(spoken.last, "From the transcript. Do it.")
    }

    func testReadMoreContinuesThePlanThenEnds() {
        openPlan(gate(plan: longPlan))
        let chunks = SpokenText.planChunks(longPlan)
        XCTAssertGreaterThan(chunks.count, 2)
        say("read it")
        XCTAssertEqual(spoken.last, chunks[0] + " " + VoiceLines.readMoreOffer)
        for chunk in chunks.dropFirst() {
            say("read more")
            XCTAssertEqual(spoken.last, chunk)
        }
        say("read more")
        XCTAssertEqual(spoken.last, VoiceLines.endOfReply)
    }

    func testReadMoreDoesNotContinueAPlanThatClosedOrChanged() {
        openPlan(gate(plan: longPlan))
        say("read it")
        // A different plan is up now: "read more" is a fresh "read it" for that one.
        set(seed) { $0.planGate = self.gate("toolu_plan2", plan: "# Second plan\n\nShort.") }
        say("read more")
        XCTAssertEqual(spoken.last, "Second plan. Short.")

        // The plan was answered: nothing of it is continued, the reply is read instead.
        openPlan(gate(plan: longPlan))
        say("read it")
        set(seed) { $0.planGate = nil; $0.activity = "idle" }
        fleet.items[seed] = [userTurn, reply("All done here.")]
        say("read more")
        XCTAssertEqual(spoken.last, "All done here.")
    }

    /// The other direction: a reply cut to its brief is not continued once a plan is open.
    func testReadMoreDoesNotContinueAReplyOnceAPlanIsOpen() {
        let long = (1...12).map { "Sentence number \($0) has a few words in it." }.joined(separator: " ")
        fleet.items[seed] = [userTurn, reply(long)]
        say("read it")
        openPlan(gate())
        say("read more")
        XCTAssertEqual(spoken.last, "Seed the cache. Steps.")
    }

    func testReadItReadsAnOpenQuestion() {
        waiting(on: .question(callID: "toolu_q", [rustOrGo]))
        fleet.items[seed] = [userTurn, reply("An older reply.")]
        say("read it")
        XCTAssertEqual(spoken.last, VoiceLines.question(rustOrGo, offerOther: false))
    }

    func testReadItReadsAnOpenPermissionRequest() {
        waiting(on: .permission(callID: "toolu_a", tool: "Bash", summary: "make"))
        say("read it")
        XCTAssertEqual(spoken.last, VoiceLines.permission("Seed", tool: "Bash", summary: "make"))
    }

    func testReadItFallsBackToTheReplyWhenNoDialogIsFound() {
        set(seed) { $0.activity = "waiting" }
        fleet.items[seed] = [userTurn, reply("Done. Tests pass. Pushed.")]
        say("read it")
        XCTAssertEqual(spoken.last, "Done. Tests pass. Pushed.")
    }

    func testReadItSaysItCouldNotGetTheTextWhenTheFetchFails() {
        fleet.itemsFailure = .disconnected
        openPlan(gate("toolu_plan", plan: nil))
        say("read it")
        XCTAssertEqual(spoken.last, VoiceLines.couldNotRead)

        set(seed) { $0.planGate = nil; $0.activity = "idle" }
        say("read it")
        XCTAssertEqual(Array(spoken.suffix(2)), [VoiceLines.couldNotRead, VoiceLines.couldNotRead])
    }

    /// The fetch worked and the gate's call is not in the page: the text is unknown, not absent.
    func testReadItSaysItCouldNotGetTheTextWhenAPlanIsNowhere() {
        openPlan(gate("toolu_plan", plan: nil))
        fleet.items[seed] = [userTurn]
        say("read it")
        XCTAssertEqual(spoken.last, VoiceLines.couldNotRead)
    }

    /// The fetch answers after the gate was approved elsewhere: the plan's text is stale news.
    func testReadItSaysNothingStaleWhenThePlanClosesDuringTheFetch() {
        openPlan(gate("toolu_plan", plan: nil))
        fleet.items[seed] = [userTurn, exitPlanMode("toolu_plan", plan: "# Old plan")]
        fleet.holdsItemFetches = true
        say("read it")
        set(seed) { $0.planGate = nil; $0.activity = "busy" }
        fleet.holdsItemFetches = false
        fleet.releaseItemFetches()
        XCTAssertFalse(spoken.contains { $0.contains("Old plan") }, "spoke \(spoken)")
    }

    /// The plan was replaced while its text was fetched: the new one is read, never the old.
    func testReadItReadsTheReplacementWhenThePlanIsReplacedDuringTheFetch() {
        openPlan(gate("toolu_plan", plan: nil))
        fleet.items[seed] = [userTurn, exitPlanMode("toolu_plan", plan: "# Old plan")]
        fleet.holdsItemFetches = true
        say("read it")
        set(seed) { $0.planGate = gate("toolu_new", plan: "# New plan\n\nShip it.") }
        fleet.holdsItemFetches = false
        fleet.releaseItemFetches()
        XCTAssertEqual(spoken.last, "New plan. Ship it.")
        XCTAssertFalse(spoken.contains { $0.contains("Old plan") }, "spoke \(spoken)")
    }

    /// The plan closed while its text was fetched: "read it" falls to the last reply, not silence.
    func testReadItReadsTheReplyWhenThePlanClosesDuringTheFetch() {
        openPlan(gate("toolu_plan", plan: nil))
        fleet.items[seed] = [userTurn, exitPlanMode("toolu_plan", plan: "# Old plan"), reply("Done. All pushed.", "4#0")]
        fleet.holdsItemFetches = true
        say("read it")
        set(seed) { $0.planGate = nil; $0.activity = "busy" }
        fleet.holdsItemFetches = false
        fleet.releaseItemFetches()
        XCTAssertEqual(spoken.last, "Done. All pushed.")
        XCTAssertFalse(spoken.contains { $0.contains("Old plan") }, "spoke \(spoken)")
    }

    /// A gate that changes under every fetch ends in "could not read", not in a loop.
    func testReadItGivesUpWhenThePlanKeepsChangingUnderEveryFetch() {
        openPlan(gate("toolu_a", plan: nil))
        fleet.items[seed] = [userTurn]
        fleet.holdsItemFetches = true
        say("read it")
        for n in 0..<5 {
            set(seed) { $0.planGate = gate("toolu_b\(n)", plan: nil) }
            fleet.releaseItemFetches()
        }
        XCTAssertEqual(spoken.last, VoiceLines.couldNotRead)
    }

    /// "Read more" after a question was read reads the question again: nothing is left to continue.
    func testReadMoreAfterReadingAQuestionReadsTheQuestionAgain() {
        waiting(on: .question(callID: "q1", [rustOrGo]))
        say("read it")
        guard let first = spoken.last else { return XCTFail("nothing spoken") }
        XCTAssertTrue(first.contains("Which language?"), first)
        say("read more")
        XCTAssertEqual(Array(spoken.suffix(2)), [first, first])
    }

    /// A dialog fetch started by "read it" lands after voice went off or the link dropped.
    func testLateDialogFetchFromReadItSaysNothingOnceVoiceIsOff() {
        waiting(on: .permission(callID: "c1", tool: "Bash", summary: "ls"))
        fleet.holdsPromptFetches = true
        say("read it")
        let before = spoken.count
        voice.turnOff()
        fleet.holdsPromptFetches = false
        fleet.releasePromptFetches()
        XCTAssertEqual(spoken.count, before)
    }

    func testLateDialogFetchFromReadItSaysNothingOnceTheLinkIsDown() {
        waiting(on: .permission(callID: "c1", tool: "Bash", summary: "ls"))
        fleet.holdsPromptFetches = true
        say("read it")
        let before = spoken
        fleet.isConnected = false
        fleet.holdsPromptFetches = false
        fleet.releasePromptFetches()
        XCTAssertEqual(spoken, before)
    }

    /// A fetch that fails after the loss was reported. The real connector fails its fetches first,
    /// while `isConnected` still reads true; see `VoiceCommander.read`.
    func testFailedDialogFetchFromReadItSaysNothingOnceTheLinkIsDown() {
        waiting(on: .permission(callID: "c1", tool: "Bash", summary: "ls"))
        fleet.holdsPromptFetches = true
        say("read it")
        let before = spoken
        fleet.isConnected = false
        fleet.prompts = [:]
        fleet.itemsFailure = .disconnected
        fleet.releasePromptFetches()
        XCTAssertEqual(spoken, before)
    }

    /// The link was down before "read it" was said: a question the phone still holds is not read
    /// (the Mac may have moved on), and the silence is explained.
    func testReadItSaysNotConnectedWithACachedQuestion() {
        waiting(on: .question(callID: "toolu_q", [rustOrGo]))
        fleet.isConnected = false
        say("read it")
        XCTAssertEqual(spoken, [VoiceLines.notConnected])
    }

    /// "Read more" needs no link: the chunks are already on the phone.
    func testReadMoreContinuesWithTheLinkDown() {
        openPlan(gate(plan: longPlan))
        say("read it")
        fleet.isConnected = false
        say("read more")
        XCTAssertEqual(spoken.last, SpokenText.planChunks(longPlan)[1])
    }

    /// The question was answered at the desk while the fetch was out: the last reply is read.
    func testReadItReadsTheReplyWhenTheSessionStopsWaitingDuringTheFetch() {
        waiting(on: .question(callID: "toolu_q", [rustOrGo]))
        fleet.items[seed] = [userTurn, reply("Going with Rust.")]
        fleet.holdsPromptFetches = true
        say("read it")
        set(seed) { $0.activity = "busy" }
        fleet.releasePromptFetches()
        XCTAssertEqual(spoken, ["Going with Rust."])
    }

    func testReadItSaysNoSessionWhenTheSessionLeavesDuringTheFetch() {
        for prompt in [OpenPrompt.question(callID: "toolu_q", [rustOrGo]), nil] {
            fleet.voiceSessions = [session(seed, "Seed", "waiting")]
            fleet.holdsPromptFetches = true
            say("read it")
            let before = spoken.count
            fleet.voiceSessions = []
            fleet.prompts[seed] = prompt
            fleet.releasePromptFetches()
            XCTAssertEqual(Array(spoken.dropFirst(before)), [VoiceLines.noSession])
        }
    }

    func testApproveStillWorksAfterReadingPartOfAPlan() {
        openPlan(gate(plan: longPlan))
        say("read it")
        say("approve")
        XCTAssertEqual(spoken.last, "Approve the plan for Seed. Say confirm.")
        say("confirm")
        guard case .resolvePlan(_, _, let call, let approve, _, _)? = fleet.sentCommands.first else {
            return XCTFail("sent \(fleet.sentCommands)")
        }
        XCTAssertEqual(call, "toolu_plan")
        XCTAssertTrue(approve)
    }

    // MARK: A spoken prompt the Mac never typed

    /// "Sent" was said at the ack; 900 s later the Mac drops the prompt. Voice says so.
    private func sendRunTheTests() -> UUID? {
        say("run the tests")
        clock.advance(2)
        for case .prompt(_, let token, _, _) in fleet.sentCommands { return token }
        XCTFail("nothing sent: \(fleet.sentCommands)")
        return nil
    }

    func testExpiredSpokenPromptIsAnnounced() {
        guard let token = sendRunTheTests() else { return }
        fleet.onPromptExpired?(seed, token)
        XCTAssertEqual(spoken.last, "Seed never got your message: run the tests.")
    }

    func testExpiredTypedPromptIsNotAnnounced() {
        _ = sendRunTheTests()
        let before = spoken
        fleet.onPromptExpired?(seed, UUID())
        XCTAssertEqual(spoken, before)
    }

    func testTypedThenExpiredTokenIsNotAnnounced() {
        guard let token = sendRunTheTests() else { return }
        fleet.onPromptTyped?(seed, token)
        let before = spoken
        fleet.onPromptExpired?(seed, token)
        XCTAssertEqual(spoken, before)
    }

    func testRefusedSendIsNotAnnouncedWhenItExpires() {
        fleet.reply = .failure(.server(code: "unknown_session"))
        guard let token = sendRunTheTests() else { return }
        let before = spoken
        fleet.onPromptExpired?(seed, token)
        XCTAssertEqual(spoken, before, "a refused send was already spoken as such")
    }

    /// A dropped link says nothing about what the Mac got: it may hold the prompt and drop it.
    func testExpiryAfterADisconnectedSendIsStillAnnounced() {
        fleet.reply = .failure(.disconnected)
        guard let token = sendRunTheTests() else { return }
        XCTAssertEqual(spoken.last, VoiceLines.notConnected)
        fleet.onPromptExpired?(seed, token)
        XCTAssertEqual(spoken.last, "Seed never got your message: run the tests.")
    }

    /// A record kept after a failed send still ends: 30 minutes on, it is dropped.
    func testRecordOfAFailedSendIsDroppedAfterThirtyMinutes() {
        fleet.reply = .failure(.disconnected)
        guard let stale = sendRunTheTests() else { return }
        clock.advance(31 * 60)
        fleet.reply = .success(())
        say("fix the build")
        clock.advance(2)
        let before = spoken
        fleet.onPromptExpired?(seed, stale)
        XCTAssertEqual(spoken, before, "a record 31 minutes old was dropped")
    }

    /// A session that left the fleet without a publish: the line has no title to name.
    func testExpiryOfASessionMissingFromTheFleetIsNotAnnouncedWithoutAPublish() {
        guard let token = sendRunTheTests() else { return }
        fleet.voiceSessions = [session(auth, "Auth", "idle")]
        let before = spoken
        fleet.onPromptExpired?(seed, token)
        XCTAssertEqual(spoken, before)
    }

    /// A close and reopen: the Mac keeps the queue under the same id, so the phone must keep
    /// its record through the gap or the later expiry is silent.
    func testExpiryAfterTheSessionLeftAndReturnedIsAnnounced() {
        guard let token = sendRunTheTests() else { return }
        fleet.publish([session(auth, "Auth", "idle")])
        fleet.publish([session(seed, "Seed", "idle"), session(auth, "Auth", "idle")])
        fleet.onPromptExpired?(seed, token)
        XCTAssertEqual(spoken.last, "Seed never got your message: run the tests.")
    }

    /// The record outlives the session, but a line about a session that is gone has no title.
    func testExpiryOfASessionThatLeftTheFleetIsNotAnnounced() {
        guard let token = sendRunTheTests() else { return }
        fleet.publish([session(auth, "Auth", "idle")])
        let before = spoken
        fleet.onPromptExpired?(seed, token)
        XCTAssertEqual(spoken, before)
    }

    func testPromptExpiredWhileVoiceOffIsAnnouncedOnceAtNextTurnOn() async {
        guard let first = sendRunTheTests() else { return }
        say("fix the build")
        clock.advance(2)
        let tokens = fleet.sentCommands.compactMap { command -> UUID? in
            if case .prompt(_, let token, _, _) = command { return token }
            return nil
        }
        XCTAssertEqual(tokens.count, 2)
        voice.turnOff()
        let before = spoken.count
        fleet.onPromptExpired?(seed, first)
        fleet.onPromptExpired?(seed, tokens[1])
        XCTAssertEqual(spoken.count, before, "voice is off")

        let on = await voice.turnOn()
        XCTAssertTrue(on)
        XCTAssertEqual(Array(spoken.suffix(2)), [
            "Seed never got your message: run the tests.",
            "Seed never got your message: fix the build.",
        ])

        voice.turnOff()
        let again = await voice.turnOn()
        XCTAssertTrue(again)
        XCTAssertEqual(spoken.count, before + 2, "said once, not at every turn on")
    }

    private let lostTests = "Seed never got your message: run the tests."
    private let lostBuild = "Seed never got your message: fix the build."

    /// Two spoken prompts sent and everything said so far finished.
    private func sendTwo() -> [UUID] {
        for text in ["run the tests", "fix the build"] {
            say(text)
            clock.advance(2)
        }
        _ = spoken
        return fleet.sentCommands.compactMap {
            if case .prompt(_, let token, _, _) = $0 { return token }
            return nil
        }
    }

    /// Only a line that started counts as said: a tap that cuts the first must not lose the second.
    func testALostPromptLineCutBeforeItStartsIsSaidAtTheNextTurnOn() async {
        let tokens = sendTwo()
        voice.turnOff()
        tokens.forEach { fleet.onPromptExpired?(seed, $0) }
        let before = speaker.spoken.count

        _ = await voice.turnOn()
        XCTAssertEqual(Array(speaker.spoken.dropFirst(before)), [lostTests], "the premise: the second is waiting")
        voice.tap()
        voice.turnOff()

        _ = await voice.turnOn()
        XCTAssertEqual(Array(spoken.dropFirst(before)), [lostTests, lostBuild], "only the second is said again")

        voice.turnOff()
        _ = await voice.turnOn()
        XCTAssertEqual(spoken.count, before + 2)
    }

    /// A dropped link clears what is waiting too.
    func testALostPromptLineDroppedWithTheLinkIsSaidAtTheNextTurnOn() async {
        let tokens = sendTwo()
        voice.turnOff()
        tokens.forEach { fleet.onPromptExpired?(seed, $0) }
        let before = speaker.spoken.count

        _ = await voice.turnOn()
        fleet.isConnected = false
        clock.advance(0.6)
        XCTAssertEqual(Array(spoken.dropFirst(before)), [lostTests, VoiceLines.lostMac])
        voice.turnOff()

        _ = await voice.turnOn()
        XCTAssertEqual(Array(spoken.dropFirst(before)), [lostTests, VoiceLines.lostMac, lostBuild])
    }

    /// The same loss with voice on throughout: a line queued behind another and cut.
    func testALostPromptLineQueuedWhileOnAndCutIsSaidAtTheNextTurnOn() async {
        let tokens = sendTwo()
        let before = speaker.spoken.count
        tokens.forEach { fleet.onPromptExpired?(seed, $0) }
        voice.tap()
        voice.turnOff()

        _ = await voice.turnOn()
        XCTAssertEqual(Array(spoken.dropFirst(before)), [lostTests, lostBuild])
    }
}
