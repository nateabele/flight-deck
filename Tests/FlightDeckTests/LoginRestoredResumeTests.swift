import XCTest
import IntakeKit
import FleetKit
@testable import FlightDeck

/// An expired login stops every tab on that account at once. Refreshing it in one tab must
/// resume the others, because claude rereads the shared credential on its next request and
/// only needs something typed. Measured 2026-11-11: tab de85e3a3 ran `/login` at 22:38, and tab
/// 4c24007d on the same account answered a plain "Keep going" at 22:44 with no `/login` of its own.
@MainActor
final class LoginRestoredResumeTests: XCTestCase {
    private final class StubProvider: SurfaceProvider {
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? { nil }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }

    private final class MemoryPreferences: PreferencesPersisting {
        var stored: Preferences?
        func load() -> Preferences? { stored }
        func save(_ preferences: Preferences) { stored = preferences }
    }

    private struct SilentReporter: AgentLaunchFailureReporting {
        func report(_ error: AgentLaunchError) {}
    }

    private final class FakeSessionPersistence: SessionPersisting {
        var stored: SessionSnapshot?
        func load() -> SessionSnapshot? { stored }
        func save(_ snapshot: SessionSnapshot) { stored = snapshot }
    }

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private static let expired = SessionAPIError(status: 401, kind: "authentication_failed")
    private static let rateLimited = SessionAPIError(status: 429, kind: "rate_limit")

    // MARK: - Store

    private struct Fleet {
        let store: SessionStore
        let source, stuck, stuckBusy, otherAccount, otherError: UUID
    }

    /// Five claude tabs restored from a snapshot: four on the built-in login, one on a second
    /// account. Restored with no activity, so `restore` queues no "Keep going" of its own.
    private func makeFleet() -> Fleet {
        let preferences = PreferencesStore(persistence: MemoryPreferences())
        let other = AgentAccount(agent: .claude, displayName: "Other",
                                 home: root.appendingPathComponent("claude-other", isDirectory: true))
        XCTAssertNil(preferences.addAccount(other))
        let ids = (0..<5).map { _ in UUID() }
        let dir = root.path
        let persistence = FakeSessionPersistence()
        persistence.stored = SessionSnapshot(
            sessions: [
                .init(id: ids[0], title: "source", workingDirectory: dir, apiError: Self.expired),
                .init(id: ids[1], title: "stuck", workingDirectory: dir, apiError: Self.expired),
                .init(id: ids[2], title: "busy", workingDirectory: dir, apiError: Self.expired),
                .init(id: ids[3], title: "other", workingDirectory: dir, apiError: Self.expired,
                      accountID: other.id),
                .init(id: ids[4], title: "limited", workingDirectory: dir, apiError: Self.rateLimited),
            ],
            selectedSessionID: ids[0], sessionCounter: 5)
        let store = SessionStore(provider: StubProvider(), persistence: persistence, preferences: preferences)
        store.transcriptsRootOverride = root
        store.statusRootOverride = root
        store.launchFailureReporter = SilentReporter()
        store.injectorOverride = SpyInjector()
        store.injectionSettle = { $0() }
        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        store.applyRegistryForTesting([
            ids[0]: SessionStatus(activity: .idle), ids[1]: SessionStatus(activity: .idle),
            ids[2]: SessionStatus(activity: .busy), ids[3]: SessionStatus(activity: .idle),
            ids[4]: SessionStatus(activity: .idle),
        ])
        return Fleet(store: store, source: ids[0], stuck: ids[1], stuckBusy: ids[2],
                     otherAccount: ids[3], otherError: ids[4])
    }

    func testASignInResumesEveryOtherTabStoppedOnTheSameLogin() {
        let fleet = makeFleet()
        XCTAssertTrue(fleet.store.pendingPrompts.isEmpty, "the fixture must start with nothing queued")

        // What the watcher delivers for `/login` in the source tab: the user record clears its
        // own error, then the login is reported restored.
        fleet.store.apply(.apiError(nil), to: fleet.source)
        fleet.store.apply(.loginRestored, to: fleet.source)

        XCTAssertEqual(fleet.store.pendingPrompts[fleet.stuck]?.text, "Keep going")
        XCTAssertNil(fleet.store.pendingPrompts[fleet.source], "the tab that signed in is the user's to drive")
        XCTAssertNil(fleet.store.pendingPrompts[fleet.stuckBusy], "a tab already working needs no nudge")
        XCTAssertNil(fleet.store.pendingPrompts[fleet.otherAccount], "another login's credential is still expired")
        XCTAssertNil(fleet.store.pendingPrompts[fleet.otherError], "only an expired-login turn is fixed by a sign-in")
    }

    func testTheNudgeIsTypedOnceTheComposerIsThere() {
        let fleet = makeFleet()
        let spy = SpyInjector()
        fleet.store.injectorOverride = spy
        fleet.store.apply(.loginRestored, to: fleet.source)

        fleet.store.flushPendingResumePromptsForTesting()

        XCTAssertEqual(spy.sent, ["Keep going"], "exactly one tab is owed a nudge")
        XCTAssertNil(fleet.store.pendingPrompts[fleet.stuck], "one-shot")
    }

    // MARK: - Parser

    func testLoginSuccessIsASignIn() {
        let line = #"{"type":"user","message":{"role":"user","content":"<local-command-stdout>Login successful</local-command-stdout>"}}"#
        XCTAssertEqual(ClaudeSession.events(inLine: line, sessionID: UUID()), [.signedIn, .progressed])
    }

    func testASyntheticAssistantRecordIsNotAReply() {
        let line = #"{"type":"assistant","message":{"model":"<synthetic>","content":[{"type":"text","text":"No response requested."}]}}"#
        XCTAssertEqual(ClaudeSession.events(inLine: line, sessionID: UUID()), [.progressed])
    }

    // MARK: - Watcher

    private static let authFailure = #"{"type":"assistant","isApiErrorMessage":true,"error":"authentication_failed","message":{"model":"<synthetic>","content":[{"type":"text","text":"Login reached its time limit · Please run /login"}]}}"#
    private static let loginSuccess = #"{"type":"user","message":{"role":"user","content":"<local-command-stdout>Login successful</local-command-stdout>"}}"#
    private static let prompt = #"{"type":"user","message":{"role":"user","content":"Keep going"}}"#
    private static let reply = #"{"type":"assistant","message":{"model":"claude-opus-5-5","content":[{"type":"text","text":"Resuming."}]}}"#

    private final class Counter { var count = 0 }

    /// A watcher on a transcript that does not exist yet, so every line written is new.
    private func watcher(_ url: URL, _ counter: Counter) -> TranscriptWatcher {
        let watcher = TranscriptWatcher(sessionID: UUID(), url: url, onTitle: { _ in },
                                        onLoginRestored: { counter.count += 1 })
        watcher.drain()
        return watcher
    }

    private func append(_ lines: [String], to url: URL) throws {
        let data = Data(lines.map { $0 + "\n" }.joined().utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            try handle.seekToEnd(); try handle.write(contentsOf: data); try handle.close()
        } else {
            try data.write(to: url)
        }
    }

    func testLoginInThisTabReportsRestoredOnce() throws {
        let url = root.appendingPathComponent("t.jsonl")
        let counter = Counter()
        let w = watcher(url, counter)
        try append([Self.authFailure], to: url); w.drain()
        XCTAssertEqual(counter.count, 0)
        try append([Self.loginSuccess], to: url); w.drain()
        XCTAssertEqual(counter.count, 1)
        try append([Self.prompt, Self.reply], to: url); w.drain()
        XCTAssertEqual(counter.count, 1, "the reply after a sign-in already reported is not a second recovery")
    }

    /// The login was refreshed somewhere with no transcript (the Accounts pane, a terminal),
    /// and the user typed into this stopped tab: the model answering is the proof.
    func testAReplyAfterAnExpiredLoginReportsRestored() throws {
        let url = root.appendingPathComponent("t.jsonl")
        let counter = Counter()
        let w = watcher(url, counter)
        try append([Self.authFailure, Self.prompt], to: url); w.drain()
        XCTAssertEqual(counter.count, 0, "typing into a dead tab proves nothing")
        try append([Self.reply], to: url); w.drain()
        XCTAssertEqual(counter.count, 1)
    }

    func testAPromptThatFailsAgainIsNotARecovery() throws {
        let url = root.appendingPathComponent("t.jsonl")
        let counter = Counter()
        let w = watcher(url, counter)
        try append([Self.authFailure, Self.prompt, Self.authFailure], to: url); w.drain()
        XCTAssertEqual(counter.count, 0)
    }

    func testAnOrdinaryReplyWithNoExpiredLoginReportsNothing() throws {
        let url = root.appendingPathComponent("t.jsonl")
        let counter = Counter()
        let w = watcher(url, counter)
        try append([Self.prompt, Self.reply], to: url); w.drain()
        XCTAssertEqual(counter.count, 0)
    }

    /// History is never replayed: a transcript that already held a sign-in when the watcher
    /// attached (an app relaunch) must not resume anything.
    func testASignInAlreadyInTheFileIsNotReported() throws {
        let url = root.appendingPathComponent("t.jsonl")
        try append([Self.authFailure, Self.loginSuccess], to: url)
        let counter = Counter()
        let w = TranscriptWatcher(sessionID: UUID(), url: url, onTitle: { _ in },
                                  onLoginRestored: { counter.count += 1 })
        w.drain()
        XCTAssertEqual(counter.count, 0)
    }
}
