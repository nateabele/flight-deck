import XCTest
@testable import FlightDeck

@MainActor
final class FirstRunTests: XCTestCase {
    private final class MemoryPreferences: PreferencesPersisting {
        var stored: Preferences?
        func load() -> Preferences? { stored }
        func save(_ preferences: Preferences) { stored = preferences }
    }

    func testOfferedOnATrueFirstLaunchOrWhenItWasLeftUnanswered() {
        XCTAssertTrue(FirstRun.shouldOffer(launchedWithoutSessions: true, pending: false, answered: false))
        XCTAssertFalse(FirstRun.shouldOffer(launchedWithoutSessions: false, pending: false, answered: false))
        XCTAssertFalse(FirstRun.shouldOffer(launchedWithoutSessions: true, pending: false, answered: true))
        XCTAssertTrue(FirstRun.shouldOffer(launchedWithoutSessions: false, pending: true, answered: false))
    }

    func testPresentedOnlyWhenOpenNotSuppressedAndOffered() {
        let both = [true, false]
        for open in both { for suppressed in both { for fresh in both { for pending in both { for answered in both { for forced in both {
            XCTAssertEqual(
                FirstRun.shouldPresent(open: open, suppressedUnderTest: suppressed, launchedWithoutSessions: fresh,
                                       pending: pending, answered: answered, forced: forced),
                open && !suppressed && (forced ? fresh : (fresh || pending) && !answered),
                "open=\(open) suppressed=\(suppressed) fresh=\(fresh) pending=\(pending) answered=\(answered) forced=\(forced)")
        } } } } } }
    }

    func testRecordingAnAnswerSetsTheModeAndCloses() {
        let prefs = PreferencesStore(persistence: nil)
        XCTAssertFalse(prefs.firstRunAnswered)
        FirstRun.record(.guided, in: prefs)
        XCTAssertEqual(prefs.guideMode, .guided)
        XCTAssertTrue(prefs.firstRunAnswered)
    }

    /// The app saves the first tab before anyone can answer, so an app that dies with the question
    /// open comes back with sessions, and looked like an upgrade from then on.
    func testAQuestionLeftOpenIsAskedAgainAndAnUpgraderNeverIs() {
        let persistence = MemoryPreferences()
        let first = PreferencesStore(persistence: persistence)
        XCTAssertFalse(first.firstRunPending, "never offered: an upgrading user")
        FirstRun.offered(in: first)

        let relaunched = PreferencesStore(persistence: persistence)
        XCTAssertTrue(relaunched.firstRunPending)
        XCTAssertFalse(relaunched.firstRunAnswered)
        FirstRun.record(.developer, in: relaunched)
        FirstRun.offered(in: relaunched)
        XCTAssertFalse(PreferencesStore(persistence: persistence).firstRunPending)
        XCTAssertTrue(PreferencesStore(persistence: persistence).firstRunAnswered)
    }

    func testAModeChosenInSettingsIsAnAnswer() {
        let prefs = PreferencesStore(persistence: nil)
        FirstRun.offered(in: prefs)
        prefs.guideMode = .developer
        XCTAssertTrue(prefs.firstRunAnswered)
        XCTAssertFalse(prefs.firstRunPending)
    }

    /// UI tests launch the app on an empty directory of their own with no reset flag, and the sheet
    /// would cover the terminal they drive. The app under a UI test has no XCTest variable.
    func testNeverOfferedOnAStateDirectoryOfItsOwnOrUnderXCTest() {
        XCTAssertFalse(FirstRun.suppressed(environment: [:], stateDirectory: nil))
        XCTAssertFalse(FirstRun.suppressed(environment: [:], stateDirectory: ""))
        XCTAssertTrue(FirstRun.suppressed(environment: [:], stateDirectory: "/tmp/fd-smoke-state"))
        XCTAssertTrue(FirstRun.suppressed(environment: ["XCTestConfigurationFilePath": "/x"], stateDirectory: nil))
    }

    /// `-FlightDeckOfferFirstRun YES`, for seeing the first launch in an isolated build.
    func testTheLaunchArgumentAsksOnAnEmptyStateDirectoryWhateverWasAnswered() throws {
        let suite = "FirstRunTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(FlightDeckApp.offersFirstRun(defaults), "off by default")
        defaults.set("YES", forKey: "FlightDeckOfferFirstRun")
        XCTAssertTrue(FlightDeckApp.offersFirstRun(defaults))

        XCTAssertFalse(FirstRun.suppressed(environment: [:], stateDirectory: "/tmp/copy", forced: true))
        XCTAssertTrue(FirstRun.suppressed(environment: ["XCTestConfigurationFilePath": "/x"], stateDirectory: "/tmp/copy", forced: true))
        XCTAssertTrue(FirstRun.shouldOffer(launchedWithoutSessions: true, pending: false, answered: true, forced: true))
        XCTAssertFalse(FirstRun.shouldOffer(launchedWithoutSessions: false, pending: true, answered: false, forced: true), "it has sessions")

        // The installed app reads the same preferences, and would take a note here for its own.
        let prefs = PreferencesStore(persistence: nil)
        FirstRun.offered(in: prefs, forced: true)
        XCTAssertNil(prefs.preferences.guide)
    }

    /// The whole condition as `RootView` puts it together, for a build started on a scratch
    /// `-FlightDeckStateDir`. The launch argument has to lift the suppression and overrule the answer;
    /// with either half missing the sheet never comes, and nothing says why.
    func testTheSheetIsOfferedInAnIsolatedStateDirectoryOnlyWhenAsked() {
        for answered in [true, false] {
            func presented(fresh: Bool, forced: Bool) -> Bool {
                FirstRun.shouldPresent(
                    open: true,
                    suppressedUnderTest: FirstRun.suppressed(environment: [:], stateDirectory: "/tmp/isolated", forced: forced),
                    launchedWithoutSessions: fresh, pending: false, answered: answered, forced: forced)
            }
            XCTAssertTrue(presented(fresh: true, forced: true), "answered=\(answered)")
            XCTAssertFalse(presented(fresh: true, forced: false), "answered=\(answered)")
            XCTAssertFalse(presented(fresh: false, forced: true), "answered=\(answered)")
        }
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
