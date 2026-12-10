import FleetKit
import XCTest
@testable import FlightDeckMobile

/// What the voice bar shows (spec §4.1, §4.3, §4.7): its pure view state over a real
/// `VoiceSession` and `VoiceCommander`, with a fake fleet, speaker, listener and clock.
@MainActor
final class VoiceBarStateTests: XCTestCase {
    private var fleet: FakeFleetPort!
    private var clock: ManualClock!
    private var voice: VoiceSession!
    private var commander: VoiceCommander!
    private var listeners: [FakeListener] = []

    private let seed = UUID()

    override func setUp() async throws {
        try await super.setUp()
        fleet = FakeFleetPort()
        clock = ManualClock()
        listeners = []
        let settings = isolatedVoiceSettings()
        settings.followUpSeconds = 0
        voice = VoiceSession(
            fleet: fleet, settings: settings,
            makeListener: { [unowned self] in
                let l = FakeListener()
                listeners.append(l)
                return l
            },
            speaker: FakeSpeaker(), audio: FakeVoiceAudio(), permissions: FakePermissions(),
            scheduler: clock.scheduler
        )
        fleet.voiceSessions = [
            WireSession(id: seed, title: "flight-deck seed the cache now", agent: "claude", activity: "busy"),
        ]
        let on = await voice.turnOn()
        XCTAssertTrue(on)
        fleet.publish(fleet.voiceSessions)
        commander = VoiceCommander(fleet: fleet, session: voice, scheduler: clock.scheduler)
    }

    private var state: VoiceBarState {
        VoiceBarState(session: voice, commander: commander, sessions: fleet.voiceSessions)
    }

    func testShowsTalkingToShortTitle() {
        voice.focusedSession = seed
        XCTAssertEqual(state.targetLabel, "Talking to flight-deck seed the cache")
        XCTAssertEqual(state.targetID, seed)
    }

    func testShowsNoSessionWithoutTarget() {
        XCTAssertEqual(state.targetLabel, "No session")
        XCTAssertNil(state.targetID)
    }

    func testShowsClearOnlyOnceWordsAreHeard() {
        XCTAssertFalse(state.showsClear)
        voice.tap()
        XCTAssertFalse(state.showsClear, "an open mic with nothing heard has nothing to clear")
        listeners.last?.say("open the")
        XCTAssertTrue(state.showsClear)
        voice.clearHeard()
        XCTAssertFalse(state.showsClear)
    }

    func testShowsUndoDuringPendingUndo() {
        voice.focusedSession = seed
        XCTAssertFalse(state.showsUndo)
        commander.handle("add a test for the cache")
        XCTAssertTrue(state.showsUndo)
        XCTAssertEqual(state.transcript, "add a test for the cache")
        XCTAssertNil(state.confirmHint)

        commander.undo()
        XCTAssertFalse(state.showsUndo, "Undo goes once the command is cancelled")
    }

    func testShowsSayConfirmDuringReadback() {
        voice.focusedSession = seed
        commander.handle("interrupt")
        XCTAssertEqual(state.confirmHint, "Say confirm")
        XCTAssertEqual(state.tone, .needsYou, "a pending readback is amber")
        XCTAssertFalse(state.showsUndo, "an irreversible act has no Undo, only confirm")
        XCTAssertEqual(state.transcript, "Interrupt the agent for flight-deck seed the cache.")
    }

    /// Heard words replace the prompt rather than running into it ("confirm Say confirm").
    func testListeningDuringReadbackShowsOnlyThePartial() {
        voice.focusedSession = seed
        commander.handle("interrupt")
        voice.tap()
        listeners.last?.say("confirm")
        XCTAssertEqual(state.transcript, "confirm")
        XCTAssertNil(state.confirmHint)
        XCTAssertEqual(state.tone, .needsYou, "the readback still waits")
    }

    /// The bar steps aside while the software keyboard is up: typing and talking are not done
    /// at once, and the timeline lifts its composer by hand, which the bar must not ride under.
    func testHiddenWhileKeyboardIsUp() {
        voice.focusedSession = seed
        XCTAssertTrue(state.isVisible)
        let typing = VoiceBarState(session: voice, commander: commander, sessions: fleet.voiceSessions,
                                   keyboardVisible: true)
        XCTAssertFalse(typing.isVisible)
    }

    func testShowsLivePartial() {
        voice.focusedSession = seed
        XCTAssertEqual(state.tone, .neutral)
        XCTAssertFalse(state.isListening)
        voice.tap()
        listeners.last?.say("fix the")
        XCTAssertEqual(state.transcript, "fix the")
        XCTAssertTrue(state.isListening)
        XCTAssertEqual(state.tone, .live, "listening is accent")
    }

    func testShowsLineBeingSpoken() {
        voice.focusedSession = seed
        commander.handle("status")
        XCTAssertEqual(state.transcript, "Nothing needs you. One working.")
    }

    func testShowsErrorWhenStartFails() async {
        voice.turnOff()
        XCTAssertFalse(state.isVisible, "off, with nothing to say, the bar is gone")
        let refused = VoiceSession(
            fleet: fleet, settings: isolatedVoiceSettings(), makeListener: { FakeListener() },
            speaker: FakeSpeaker(), audio: FakeVoiceAudio(),
            permissions: { let p = FakePermissions(); p.microphone = false; return p }(),
            scheduler: clock.scheduler
        )
        let on = await refused.turnOn()
        XCTAssertFalse(on)
        let failed = VoiceBarState(session: refused, commander: nil, sessions: fleet.voiceSessions)
        XCTAssertTrue(failed.isVisible, "a refused start is shown, though voice mode stays off")
        XCTAssertEqual(failed.error, "Microphone access is off. Turn it on in Settings.")

        refused.dismissError()
        XCTAssertFalse(VoiceBarState(session: refused, commander: nil, sessions: []).isVisible)
    }
}
