import XCTest
@testable import FlightDeck

@MainActor
final class FirstRunTests: XCTestCase {
    func testOfferedOnlyOnATrueFirstLaunch() {
        XCTAssertTrue(FirstRun.shouldOffer(launchedWithoutSessions: true, answered: false))
        XCTAssertFalse(FirstRun.shouldOffer(launchedWithoutSessions: false, answered: false))
        XCTAssertFalse(FirstRun.shouldOffer(launchedWithoutSessions: true, answered: true))
    }

    func testPresentedOnlyWhenOpenNotSuppressedAndOffered() {
        for open in [true, false] {
            for suppressed in [true, false] {
                for fresh in [true, false] {
                    for answered in [true, false] {
                        XCTAssertEqual(
                            FirstRun.shouldPresent(open: open, suppressedUnderTest: suppressed,
                                                   launchedWithoutSessions: fresh, answered: answered),
                            open && !suppressed && fresh && !answered,
                            "open=\(open) suppressed=\(suppressed) fresh=\(fresh) answered=\(answered)")
                    }
                }
            }
        }
    }

    func testRecordingAnAnswerSetsTheModeAndCloses() {
        let prefs = PreferencesStore(persistence: nil)
        XCTAssertFalse(prefs.firstRunAnswered)
        FirstRun.record(.guided, in: prefs)
        XCTAssertEqual(prefs.guideMode, .guided)
        XCTAssertTrue(prefs.firstRunAnswered)
    }

    func testAStoreRestoredFromDiskIsNotAFirstLaunch() {
        let restored = StubPersistence()
        restored.stored = SessionSnapshot(
            sessions: [.init(id: UUID(), title: "a", workingDirectory: NSTemporaryDirectory(),
                             pinnedConversationID: UUID())],
            selectedSessionID: nil,
            sessionCounter: 1
        )
        // The convenience init is the one that restores; the designated one never does.
        let fromDisk = SessionStore(ghostty: nil, persistence: restored)
        XCTAssertFalse(fromDisk.launchedWithoutSessions)

        let fresh = SessionStore(ghostty: nil, persistence: StubPersistence())
        XCTAssertTrue(fresh.launchedWithoutSessions)

        // A reset run (UITests) is never a first launch, even with nothing on disk.
        let reset = SessionStore(ghostty: nil, resetState: true, persistence: StubPersistence())
        XCTAssertFalse(reset.launchedWithoutSessions)
    }
}

/// Restores a posed snapshot and discards every write, so nothing here can reach the
/// developer's `sessions.json`.
private final class StubPersistence: SessionPersisting {
    var stored: SessionSnapshot?
    func load() -> SessionSnapshot? { stored }
    func save(_ snapshot: SessionSnapshot) { stored = snapshot }
}
