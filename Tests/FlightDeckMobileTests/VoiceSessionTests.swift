import FleetKit
import SwiftUI
import XCTest
@testable import FlightDeckMobile

/// Voice mode's controller (spec §4.1-§4.5, §6.1, §6.2), with a fake fleet, speaker, listener,
/// audio session, permission check and clock.
@MainActor
final class VoiceSessionTests: XCTestCase {
    private var fleet: FakeFleetPort!
    private var speaker: FakeSpeaker!
    private var audio: FakeVoiceAudio!
    private var permissions: FakePermissions!
    private var clock: ManualClock!
    private var settings: VoiceSettings!
    private var listeners: [FakeListener] = []
    private var listenersFail = false
    private var voice: VoiceSession!

    private let seed = UUID()
    private let auth = UUID()

    override func setUp() async throws {
        try await super.setUp()
        fleet = FakeFleetPort()
        speaker = FakeSpeaker()
        audio = FakeVoiceAudio()
        permissions = FakePermissions()
        clock = ManualClock()
        settings = isolatedVoiceSettings()
        listeners = []
        voice = VoiceSession(
            fleet: fleet, settings: settings,
            makeListener: { [unowned self] in
                let l = FakeListener()
                l.failsToStart = listenersFail
                listeners.append(l)
                return l
            },
            speaker: speaker, audio: audio, permissions: permissions, scheduler: clock.scheduler
        )
        fleet.voiceSessions = [session(seed, "flight-deck seed work now", "idle"), session(auth, "Auth", "idle")]
    }

    private func session(
        _ id: UUID, _ title: String, _ activity: String?, planGate: WirePlanGate? = nil, agent: String = "claude"
    ) -> WireSession {
        WireSession(id: id, title: title, agent: agent, activity: activity, planGate: planGate)
    }

    /// A spoken prompt to `seed` is typed, the tab works, and goes idle with `reply` as its
    /// last assistant text.
    private func voiceTurn(replying reply: String, agent: String = "claude") {
        let token = UUID()
        voice.turns.sent(token: token, session: seed, at: clock.now)
        fleet.onPromptTyped?(seed, token)
        fleet.publish([session(seed, "Seed", "busy", agent: agent), session(auth, "Auth", "idle")])
        fleet.items[seed] = [
            TimelineItem(id: "1#0", kind: .userTurn, status: .complete, body: .init(text: "go")),
            TimelineItem(id: "2#0", kind: .assistantText, status: .complete, body: .init(text: reply)),
        ]
        fleet.publish([session(seed, "Seed", "idle", agent: agent), session(auth, "Auth", "idle")])
    }

    private func turnedOn() async throws {
        let on = await voice.turnOn()
        XCTAssertTrue(on)
        // The first snapshot after turning on is a baseline.
        fleet.publish(fleet.voiceSessions)
    }

    private var listener: FakeListener? { listeners.last }

    // MARK: On and off (§4.1)

    func testTurnOnFailsVisiblyWhenPermissionDenied() async {
        permissions.microphone = false
        let on = await voice.turnOn()
        XCTAssertFalse(on)
        XCTAssertFalse(voice.isOn)
        XCTAssertEqual(voice.lastError, "Microphone access is off. Turn it on in Settings.")
        XCTAssertEqual(audio.begins, 0, "no audio session without permission")

        permissions.microphone = true
        permissions.speech = false
        let again = await voice.turnOn()
        XCTAssertFalse(again)
        XCTAssertEqual(voice.lastError, "Speech recognition is off. Turn it on in Settings.")

        permissions.speech = true
        let finally = await voice.turnOn()
        XCTAssertTrue(finally)
        XCTAssertTrue(voice.isOn)
        XCTAssertNil(voice.lastError, "a successful start clears the old reason")
        XCTAssertEqual(audio.begins, 1)
    }

    func testEndsWhenSceneLeavesActive() async throws {
        try await turnedOn()
        voice.scenePhaseChanged(to: .active)
        XCTAssertTrue(voice.isOn)

        voice.scenePhaseChanged(to: .inactive)
        XCTAssertFalse(voice.isOn)
        XCTAssertEqual(audio.ends, 1)
        XCTAssertEqual(speaker.earcons.last, .listenEnd, "the off earcon plays")

        voice.scenePhaseChanged(to: .active)
        XCTAssertFalse(voice.isOn, "coming back does not turn it on again")
    }

    func testTurnOffCutsSpeechAndListening() async throws {
        try await turnedOn()
        voice.tap()
        voice.turnOff()
        XCTAssertEqual(listener?.cancelled, true)
        XCTAssertEqual(voice.phase, .idle)
        XCTAssertEqual(audio.ends, 1)
    }

    func testHeadsetButtonActsAsTap() async throws {
        try await turnedOn()
        audio.headsetButton?()
        XCTAssertEqual(listener?.started, true)
        XCTAssertEqual(voice.phase, .listening(partial: ""))
    }

    // MARK: Speaking (§4.5)

    func testTapListensThroughPausesUntilTheNextTap() async throws {
        try await turnedOn()
        var heard: [String] = []
        voice.onUtterance = { heard.append($0) }

        voice.tap()
        listener?.say("who's")
        clock.advance(5)
        listener?.say("who's waiting")
        XCTAssertEqual(voice.phase, .listening(partial: "who's waiting"))
        clock.advance(VoiceSession.silenceTimeout * 3)
        XCTAssertEqual(heard, [], "a pause never ends a tapped listen")
        XCTAssertEqual(listener?.cancelled, false)
        voice.tap()

        XCTAssertEqual(heard, ["who's waiting"])
        XCTAssertEqual(listener?.finished, true)
        XCTAssertEqual(voice.phase, .idle)
    }

    /// Clear drops what was heard and keeps the mic open in the same mode; the next tap sends
    /// only what was said after it.
    func testClearDiscardsWhatWasHeardAndKeepsListening() async throws {
        try await turnedOn()
        var heard: [String] = []
        voice.onUtterance = { heard.append($0) }

        voice.tap()
        listener?.say("open the wrong tab")
        let first = listener
        voice.clearHeard()
        XCTAssertEqual(first?.cancelled, true)
        XCTAssertEqual(listeners.count, 2, "a fresh listener takes over")
        XCTAssertEqual(voice.phase, .listening(partial: ""))
        XCTAssertTrue(voice.queue.isHeld, "the mic never closed, so held lines stay held")

        listener?.say("open the API tab")
        voice.tap()
        XCTAssertEqual(heard, ["open the API tab"])
    }

    /// With the mic closed there is nothing to clear.
    func testClearDoesNothingWhileNotListening() async throws {
        try await turnedOn()
        voice.clearHeard()
        XCTAssertTrue(listeners.isEmpty)
        XCTAssertEqual(voice.phase, .idle)
    }

    /// Nothing the phone says, and no tone, cuts in while the person is talking, however long
    /// they talk: every line waits for the mic to close.
    func testNothingSpeaksWhileListening() async throws {
        try await turnedOn()
        voice.tap()
        listener?.say("add a test for")
        let earconsBefore = speaker.earcons.count
        voice.queue.enqueue("Seed needs you.", tier: 1, earcon: .needsYou)
        voice.queue.enqueue("Auth finished.", tier: 4, earcon: .done)
        clock.advance(120)
        XCTAssertEqual(speaker.spoken, [], "no line while the mic is open")
        XCTAssertEqual(speaker.earcons.count, earconsBefore, "no tone while the mic is open")

        voice.tap()
        XCTAssertEqual(speaker.spoken.first, "Seed needs you.", "held lines play once the mic closes")
    }

    func testTapWithNoSpeechGivesUp() async throws {
        try await turnedOn()
        var heard: [String] = []
        voice.onUtterance = { heard.append($0) }
        voice.tap()
        clock.advance(VoiceSession.silenceTimeout + 0.1)
        XCTAssertEqual(listener?.cancelled, true)
        XCTAssertEqual(voice.phase, .idle)
        XCTAssertEqual(heard, [])
    }

    func testHoldFinalizesOnRelease() async throws {
        try await turnedOn()
        var heard: [String] = []
        voice.onUtterance = { heard.append($0) }

        voice.pressBegan()
        listener?.say("send it")
        clock.advance(3)
        XCTAssertEqual(heard, [], "a hold does not endpoint on silence")
        voice.pressEnded()

        XCTAssertEqual(heard, ["send it"])
        XCTAssertEqual(voice.phase, .idle)
    }

    func testPressWhileSpeakingCutsThenListens() async throws {
        try await turnedOn()
        voice.queue.enqueue("Seed finished.", tier: 4, earcon: nil)
        voice.queue.enqueue("Auth finished.", tier: 4, earcon: nil)
        XCTAssertEqual(voice.phase, .speaking("Seed finished."))

        voice.pressBegan()

        XCTAssertEqual(speaker.stops, 1)
        XCTAssertFalse(voice.queue.isSpeaking)
        XCTAssertEqual(listener?.started, true)
        XCTAssertEqual(voice.phase, .listening(partial: ""))
        speaker.finishCurrent()
        XCTAssertEqual(speaker.spoken, ["Seed finished."], "the queue was cleared")
    }

    func testFollowUpOpensAfterPromptLineAndClosesAfterWindow() async throws {
        settings.followUpSeconds = 5
        try await turnedOn()
        voice.queue.enqueue("Seed wants to run Bash. Allow?", tier: 1, earcon: nil, opensFollowUp: true)
        XCTAssertTrue(listeners.isEmpty)

        speaker.finishCurrent()

        XCTAssertEqual(listener?.started, true, "the window opens when the prompt line ends")
        XCTAssertEqual(speaker.earcons.last, .listenStart)
        XCTAssertEqual(voice.phase, .listening(partial: ""))
        clock.advance(4.9)
        XCTAssertEqual(voice.phase, .listening(partial: ""))
        clock.advance(0.2)

        XCTAssertEqual(listener?.cancelled, true)
        XCTAssertEqual(speaker.earcons.last, .listenEnd)
        XCTAssertEqual(voice.phase, .idle)
    }

    func testFollowUpSpeechWaitsForATap() async throws {
        settings.followUpSeconds = 3
        try await turnedOn()
        var heard: [String] = []
        voice.onUtterance = { heard.append($0) }
        voice.queue.enqueue("Allow?", tier: 1, earcon: nil, opensFollowUp: true)
        speaker.finishCurrent()

        clock.advance(2.5)
        listener?.say("allow")
        clock.advance(10)
        XCTAssertEqual(heard, [], "speech inside the window outlives the window")
        voice.tap()

        XCTAssertEqual(heard, ["allow"])
        XCTAssertEqual(listener?.cancelled, false)
    }

    func testFollowUpOffWhenSettingIsZero() async throws {
        settings.followUpSeconds = 0
        try await turnedOn()
        voice.queue.enqueue("Allow?", tier: 1, earcon: nil, opensFollowUp: true)
        speaker.finishCurrent()
        XCTAssertTrue(listeners.isEmpty)
    }

    // MARK: Announcements (§4.2)

    func testAnnouncesNeedsYouThenReadsTargetsPrompt() async throws {
        try await turnedOn()
        fleet.prompts[seed] = .permission(callID: "c1", tool: "Bash", summary: "git push origin master")

        fleet.publish([session(seed, "flight-deck seed work now", "waiting"), session(auth, "Auth", "idle")])
        XCTAssertEqual(speaker.spoken, [], "tier 1 waits out the 2 s coalescing window")
        clock.advance(2.5)

        XCTAssertEqual(voice.target, seed, "the announced session becomes the target")
        XCTAssertEqual(speaker.earcons, [.needsYou])
        XCTAssertEqual(speaker.spoken, ["flight-deck seed work now needs you."])
        speaker.finishCurrent()
        XCTAssertEqual(speaker.spoken.last, "flight-deck seed work now wants to run Bash: git push origin master. Allow?")
        speaker.finishCurrent()
        XCTAssertEqual(listener?.started, true, "the read-out opens the follow-up window")
    }

    func testNeedsYouForANonTargetDoesNotReadItsPrompt() async throws {
        try await turnedOn()
        voice.focusedSession = auth
        fleet.prompts[seed] = .permission(callID: "c1", tool: "Bash", summary: "ls")
        fleet.publish([session(seed, "Seed", "waiting"), session(auth, "Auth", "idle")])
        clock.advance(2.5)
        speaker.finishCurrent()
        XCTAssertEqual(speaker.spoken, ["Seed needs you."])
        XCTAssertEqual(voice.target, auth, "focus wins over the announcement")
        XCTAssertTrue(listeners.isEmpty)
    }

    func testPlanGateReadOut() async throws {
        try await turnedOn()
        let gate = WirePlanGate(callID: "p1", tier: "verdict", plan: "# Ship the thing\n\nbody",
                                startedAt: "2026-11-11T00:00:00Z", annotationCount: 0)
        fleet.publish([session(seed, "Seed", "waiting", planGate: gate), session(auth, "Auth", "idle")])
        clock.advance(2.5)
        speaker.finishCurrent()
        XCTAssertEqual(speaker.spoken.last, "Seed has a plan ready: Ship the thing. Approve, send back, or read it?")
    }

    func testFinishedBatchCoalesces() async throws {
        try await turnedOn()
        fleet.publish([session(seed, "Seed", "busy"), session(auth, "Auth", "busy")])
        fleet.publish([session(seed, "Seed", "idle"), session(auth, "Auth", "idle")])
        clock.advance(2.5)
        XCTAssertEqual(speaker.spoken, ["Two sessions finished."])
        XCTAssertEqual(speaker.earcons, [.done])
    }

    func testStoppedIsImmediateWithFailedEarcon() async throws {
        try await turnedOn()
        fleet.publish([session(seed, "Seed", "busy"), session(auth, "Auth", "idle")])
        var failed = session(seed, "Seed", "idle")
        failed.apiError = SessionAPIError(status: 529, kind: "overloaded_error", isTransient: true)
        fleet.publish([failed, session(auth, "Auth", "idle")])
        XCTAssertEqual(speaker.spoken.count, 1)
        XCTAssertTrue(speaker.spoken[0].hasPrefix("Seed stopped:"), speaker.spoken[0])
        XCTAssertEqual(speaker.earcons, [.failed])
    }

    func testFinishedSilencedBySetting() async throws {
        settings.announceFinished = false
        try await turnedOn()
        fleet.publish([session(seed, "Seed", "busy"), session(auth, "Auth", "idle")])
        fleet.publish([session(seed, "Seed", "idle"), session(auth, "Auth", "idle")])
        clock.advance(2.5)
        XCTAssertEqual(speaker.spoken, [])
    }

    func testVoiceTurnSpeaksWholeCleanedReply() async throws {
        try await turnedOn()
        let token = UUID()
        voice.turns.sent(token: token, session: seed, at: clock.now)
        fleet.onPromptTyped?(seed, token)
        fleet.publish([session(seed, "Seed", "busy"), session(auth, "Auth", "idle")])
        fleet.items[seed] = [
            TimelineItem(id: "1#0", kind: .userTurn, status: .complete, body: .init(text: "how many?")),
            TimelineItem(id: "2#0", kind: .assistantText, status: .complete, body: .init(text: "There are **three**. First one. Second one. Third one.")),
        ]

        fleet.publish([session(seed, "Seed", "idle"), session(auth, "Auth", "idle")])

        XCTAssertEqual(speaker.spoken, ["There are three. First one. Second one. Third one."])
        XCTAssertEqual(speaker.earcons, [], "a voice reply has no earcon")
        XCTAssertTrue(voice.turns.active.isEmpty, "idle ends the turn")
        XCTAssertEqual(voice.target, seed)
        speaker.finishCurrent()
        XCTAssertEqual(listener?.started, true, "a reply opens the follow-up window")
    }

    /// I-2: a Claude reply over 80 words was not shaped by the voice context, so it gets the
    /// brief and the offer, and the rest is handed on for "read more".
    func testLongClaudeVoiceReplySpeaksBriefAndOffersTheRest() async throws {
        try await turnedOn()
        var handed: (UUID, [String])?
        voice.onReplyRead = { handed = ($0, $1) }
        let long = (1...12).map { "Sentence number \($0) has a few words in it." }.joined(separator: " ")
        voiceTurn(replying: long)

        XCTAssertEqual(speaker.spoken, [
            "Sentence number 1 has a few words in it. Sentence number 2 has a few words in it. "
                + VoiceLines.readMoreOffer,
        ])
        XCTAssertEqual(handed?.0, seed)
        XCTAssertEqual(handed?.1.first, (3...6).map { "Sentence number \($0) has a few words in it." }.joined(separator: " "))
    }

    /// I-2: only Claude replies are conditioned, so a short Codex reply is still cut to its brief.
    func testNonClaudeVoiceReplySpeaksBrief() async throws {
        try await turnedOn()
        var handed: [String]?
        voice.onReplyRead = { handed = $1 }
        voiceTurn(replying: "One done. Two done. Three done.", agent: "codex")
        XCTAssertEqual(speaker.spoken, ["One done. Two done. " + VoiceLines.readMoreOffer])
        XCTAssertEqual(handed, ["Three done."])
    }

    /// I-2: a Claude reply of 80 words or fewer is spoken whole, and "read more" has nothing left.
    func testShortClaudeVoiceReplyIsWholeAndLeavesNothingUnread() async throws {
        try await turnedOn()
        var handed: [String]?
        voice.onReplyRead = { handed = $1 }
        voiceTurn(replying: "One done. Two done. Three done.")
        XCTAssertEqual(speaker.spoken, ["One done. Two done. Three done."])
        XCTAssertEqual(handed, [])
    }

    /// I-4: the turn finished while the phone was away. The reconnect baseline ends it, so a
    /// later desk turn on that tab is announced as finished, never read as a voice reply.
    func testBaselineEndsAVoiceTurnWhoseTabIsNowIdle() async throws {
        try await turnedOn()
        voice.turns.answered(session: seed)
        voice.turns.answered(session: auth)
        fleet.publish([session(seed, "Seed", "busy"), session(auth, "Auth", "busy")])

        fleet.isConnected = false
        clock.advance(0.6)
        speaker.finishCurrent()
        fleet.isConnected = true
        clock.advance(0.6)
        // Seed finished while away; Auth's tab is gone.
        fleet.publish([session(seed, "Seed", "idle")], baseline: true)
        XCTAssertTrue(voice.turns.active.isEmpty, "idle and gone tabs end their turns")

        fleet.items[seed] = [
            TimelineItem(id: "1#0", kind: .userTurn, status: .complete, body: .init(text: "typed at the desk")),
            TimelineItem(id: "2#0", kind: .assistantText, status: .complete, body: .init(text: "Desk answer.")),
        ]
        fleet.publish([session(seed, "Seed", "busy")])
        fleet.publish([session(seed, "Seed", "idle")])
        clock.advance(2.5)
        XCTAssertEqual(speaker.spoken, ["Lost the Mac.", "Seed finished."])
    }

    /// I-4: a baseline does not end a turn that is still working.
    func testBaselineKeepsAVoiceTurnWhoseTabIsBusy() async throws {
        try await turnedOn()
        voice.turns.answered(session: seed)
        fleet.publish([session(seed, "Seed", "busy"), session(auth, "Auth", "idle")], baseline: true)
        XCTAssertEqual(voice.turns.active, [seed])
    }

    func testVoiceReplyWithOnlyCodeSaysItIsOnScreen() async throws {
        try await turnedOn()
        voice.turns.answered(session: seed)
        fleet.publish([session(seed, "Seed", "busy"), session(auth, "Auth", "idle")])
        fleet.items[seed] = [TimelineItem(id: "1#0", kind: .userTurn, status: .complete, body: .init(text: "go"))]
        fleet.publish([session(seed, "Seed", "idle"), session(auth, "Auth", "idle")])
        XCTAssertEqual(speaker.spoken, ["Seed replied with code. It's on screen."])
    }

    func testUnknownTypedTokenEndsTheVoiceTurn() async throws {
        try await turnedOn()
        voice.turns.answered(session: seed)
        fleet.onPromptTyped?(seed, UUID())
        XCTAssertTrue(voice.turns.active.isEmpty, "a prompt typed from the Mac is not a voice one")
    }

    func testChangesWhileOffStaySilent() async throws {
        fleet.publish([session(seed, "Seed", "busy"), session(auth, "Auth", "idle")])
        fleet.publish([session(seed, "Seed", "idle"), session(auth, "Auth", "idle")])
        let on = await voice.turnOn()
        XCTAssertTrue(on)
        // The first update after turning on carries a real `previous` from FleetModel, but
        // voice mode was not listening when it changed.
        fleet.publish([session(seed, "Seed", "waiting"), session(auth, "Auth", "idle")])
        clock.advance(2.5)
        XCTAssertEqual(speaker.spoken, [])
    }

    func testLostMacSpokenOnceAndNothingIngestedWhileDisconnected() async throws {
        try await turnedOn()
        fleet.isConnected = false
        clock.advance(0.6)
        XCTAssertEqual(speaker.spoken, ["Lost the Mac."])
        XCTAssertEqual(speaker.earcons, [.failed])
        speaker.finishCurrent()

        fleet.publish([session(seed, "Seed", "waiting"), session(auth, "Auth", "idle")])
        clock.advance(5)
        XCTAssertEqual(speaker.spoken, ["Lost the Mac."], "said once, and nothing is announced offline")

        fleet.isConnected = true
        clock.advance(0.6)
        fleet.publish([session(seed, "Seed", "idle"), session(auth, "Auth", "idle")])
        fleet.publish([session(seed, "Seed", "waiting"), session(auth, "Auth", "idle")])
        clock.advance(2.5)
        XCTAssertEqual(speaker.spoken.last, "Seed needs you.", "after a reconnect baseline, changes speak again")
    }

    func testLosingTheMacDropsQueuedAnnouncements() async throws {
        try await turnedOn()
        voice.queue.enqueue("Playing now.", tier: 4, earcon: nil)
        fleet.publish([session(seed, "Seed", "busy"), session(auth, "Auth", "busy")])
        // Stopped is immediate, so it waits behind the playing line; needs-you is still held
        // in the announcer's 2 s window.
        var failed = session(seed, "Seed", "idle")
        failed.apiError = SessionAPIError(status: 529, kind: "overloaded_error", isTransient: true)
        fleet.publish([failed, session(auth, "Auth", "waiting")])

        fleet.isConnected = false
        clock.advance(0.5)
        XCTAssertEqual(speaker.stops, 0, "the line playing is not cut")
        speaker.finishCurrent()
        XCTAssertEqual(speaker.spoken, ["Playing now.", "Lost the Mac."], "only the loss is said")
        speaker.finishCurrent()

        fleet.isConnected = true
        clock.advance(0.5)
        fleet.publish([failed, session(auth, "Auth", "waiting")])
        clock.advance(3)
        XCTAssertEqual(speaker.spoken, ["Playing now.", "Lost the Mac."],
                       "a batch held before the drop is not spoken after the reconnect")
    }

    // MARK: Listener failures

    func testTurnOnFailsWhenOnDeviceRecognitionIsMissing() async {
        permissions.onDevice = false
        let on = await voice.turnOn()
        XCTAssertFalse(on)
        XCTAssertFalse(voice.isOn)
        XCTAssertEqual(voice.lastError, "Speech recognition isn't available on this iPhone for your language.")
        XCTAssertEqual(audio.begins, 0)
    }

    func testListenerThatCannotStartIsHeardAndShown() async throws {
        try await turnedOn()
        listenersFail = true
        voice.queue.enqueue("Seed finished.", tier: 4, earcon: nil)

        voice.tap()

        XCTAssertEqual(speaker.stops, 1, "the press still cuts speech")
        XCTAssertEqual(speaker.earcons.last, .failed)
        XCTAssertEqual(voice.lastError, "Speech recognition isn't available on this iPhone for your language.")
        XCTAssertEqual(voice.phase, .idle)

        listenersFail = false
        voice.tap()
        XCTAssertEqual(voice.phase, .listening(partial: ""))
        XCTAssertNil(voice.lastError, "a mic that opens clears the reason")
    }

    /// `AnalyzerListener` starts its analyzer after `start` has returned; a failure there must
    /// reach the same branch as a `start` that throws, not leave the mic open and silent.
    func testListenerThatFailsAfterStartIsHeardAndShown() async throws {
        try await turnedOn()
        voice.tap()
        let failing = try XCTUnwrap(listener)
        XCTAssertEqual(voice.phase, .listening(partial: ""))

        failing.fail()

        XCTAssertTrue(failing.cancelled, "the failed listener is torn down")
        XCTAssertEqual(speaker.earcons.last, .failed)
        XCTAssertEqual(voice.lastError, "Speech recognition isn't available on this iPhone for your language.")
        XCTAssertEqual(voice.phase, .idle)
        XCTAssertFalse(voice.queue.isHeld, "the queue is released, as on any end of listening")

        clock.advance(10)
        XCTAssertEqual(speaker.earcons.filter { $0 == .listenEnd }.count, 0, "no give-up tone after the failure")

        voice.tap()
        XCTAssertEqual(voice.phase, .listening(partial: ""), "the next listen opens a new listener")
        XCTAssertNil(voice.lastError)
    }

    func testLateFailureFromAnEndedListenerIsIgnored() async throws {
        try await turnedOn()
        voice.tap()
        let first = try XCTUnwrap(listener)
        first.say("status")
        voice.tap()                            // the utterance is finished
        XCTAssertTrue(first.finished)
        voice.tap()                            // a new listen is open

        first.fail()

        XCTAssertEqual(voice.phase, .listening(partial: ""), "an old listener's failure is not news")
        XCTAssertNil(voice.lastError)
    }

    // MARK: Off-screen prompts (§4.4)

    func testUnopenedSessionsNeedsYouReadsItsPrompt() async throws {
        try await turnedOn()
        fleet.unopenedPrompts[seed] = .permission(callID: "c1", tool: "Bash", summary: "ls")
        fleet.publish([session(seed, "Seed", "waiting"), session(auth, "Auth", "idle")])
        clock.advance(2.5)
        speaker.finishCurrent()
        XCTAssertEqual(speaker.spoken, ["Seed needs you.", "Seed wants to run Bash: ls. Allow?"])
    }

    /// A prompt fetch that answers after the Mac was lost reads nothing: "Lost the Mac." is the
    /// last word about a fleet the phone can no longer see (§7).
    func testPromptFetchedAfterLosingTheMacIsNotRead() async throws {
        try await turnedOn()
        fleet.holdsPromptFetches = true
        fleet.unopenedPrompts[seed] = .permission(callID: "c1", tool: "Bash", summary: "ls")
        fleet.publish([session(seed, "Seed", "waiting"), session(auth, "Auth", "idle")])
        clock.advance(2.5)
        speaker.finishCurrent()

        fleet.isConnected = false
        clock.advance(0.6)
        speaker.finishCurrent()
        fleet.releasePromptFetches()
        speaker.finishCurrent()

        XCTAssertEqual(speaker.spoken, ["Seed needs you.", "Lost the Mac."])
    }

    // MARK: Focus across pushed screens (§4.3, I-5)

    /// A plan reader or item detail pushed from a timeline keeps that session focused, in
    /// either order SwiftUI delivers the appear and the disappear.
    func testChildScreenKeepsTheSessionFocused() async throws {
        try await turnedOn()
        voice.setTarget(auth)
        voice.screenAppeared(for: seed)
        XCTAssertEqual(voice.target, seed)

        // Push: the child appears, then the timeline disappears.
        voice.screenAppeared(for: seed)
        voice.screenDisappeared(for: seed)
        XCTAssertEqual(voice.focusedSession, seed)

        // An announcement while the plan reader is up does not move the target.
        fleet.publish([session(seed, "Seed", "busy"), session(auth, "Auth", "busy")])
        fleet.publish([session(seed, "Seed", "busy"), session(auth, "Auth", "idle")])
        clock.advance(2.5)
        XCTAssertEqual(voice.target, seed)

        // Pop back to the timeline: it appears, the child disappears.
        voice.screenAppeared(for: seed)
        voice.screenDisappeared(for: seed)
        XCTAssertEqual(voice.focusedSession, seed)

        // Pop the timeline itself.
        voice.screenDisappeared(for: seed)
        XCTAssertNil(voice.focusedSession)
    }

    func testChildScreenKeepsFocusWhenTheTimelineDisappearsFirst() async throws {
        try await turnedOn()
        voice.screenAppeared(for: seed)
        voice.screenDisappeared(for: seed)
        voice.screenAppeared(for: seed)
        XCTAssertEqual(voice.focusedSession, seed)
        voice.screenDisappeared(for: seed)
        XCTAssertNil(voice.focusedSession, "popped to the list")
    }

    /// A timeline replaced by another session's timeline hands focus over, whichever event
    /// comes first.
    func testReplacingTheTimelineMovesFocus() async throws {
        try await turnedOn()
        voice.screenAppeared(for: seed)
        voice.screenAppeared(for: auth)
        voice.screenDisappeared(for: seed)
        XCTAssertEqual(voice.focusedSession, auth)

        voice.screenDisappeared(for: auth)
        voice.screenAppeared(for: seed)
        XCTAssertEqual(voice.focusedSession, seed)
    }

    // MARK: Target (§4.3)

    func testTargetFallsBackToLastAnnounced() async throws {
        try await turnedOn()
        XCTAssertNil(voice.target)

        voice.setTarget(auth)
        XCTAssertEqual(voice.target, auth)

        voice.focusedSession = seed
        XCTAssertEqual(voice.target, seed, "on a timeline, that session")

        voice.focusedSession = nil
        XCTAssertEqual(voice.target, auth, "elsewhere, the last announced or read")

        fleet.publish([session(seed, "Seed", "busy"), session(auth, "Auth", "busy")])
        fleet.publish([session(seed, "Seed", "busy"), session(auth, "Auth", "waiting")])
        fleet.publish([session(seed, "Seed", "waiting"), session(auth, "Auth", "waiting")])
        clock.advance(2.5)
        XCTAssertEqual(voice.target, auth, "a batch makes its first session the target")
    }

    func testTargetClearedWhenSessionDisappears() async throws {
        try await turnedOn()
        voice.setTarget(auth)
        voice.focusedSession = seed

        fleet.publish([session(auth, "Auth", "idle")])
        XCTAssertEqual(voice.target, auth, "a focused session that left falls back")

        fleet.publish([])
        XCTAssertNil(voice.target)
        fleet.publish([session(auth, "Auth", "idle")])
        XCTAssertNil(voice.target, "a session that came back is not the target again by itself")
    }
}
