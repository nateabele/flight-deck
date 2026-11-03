import FleetKit
import XCTest
import IntakeKit
@testable import FlightDeck

/// Codex has no status registry behind it: it reports what it is doing outright, and those
/// reports have to land on the same machinery a claude registry tick drives — the diff that
/// `applyReadState`, `deliverNotifications` and `cancelSupersededPrompts` all read.
///
/// Writing `statuses` directly instead is the bug these tests exist to prevent: the written
/// value becomes the `previous` snapshot the next tick diffs against, so a later tick
/// fabricates or swallows an edge.
@MainActor
final class CodexStatusRoutingTests: XCTestCase {
    private let thread = UUID(uuidString: "01a01705-bd49-7b70-a0a1-4514d4bda5dd")!

    /// Codex's shape with the protocol removed: identity is *returned* by `prepare`, and the
    /// tab that comes back is pinned to it. No transport, so nothing here can spawn or hang.
    private struct StubCodexAdapter: AgentAdapter {
        static let id: AgentID = .codex
        nonisolated static var profile: any AgentProfile { AgentProfiles.profile(for: .codex) }
        /// Codex's answers, because this stands in for codex. The store reads both
        /// capabilities off `AgentID`, not off the injected adapter, so a stub that said
        /// otherwise would be describing an agent that does not exist.
        static let textChannel: AgentTextChannel? = nil
        static let renameTyping: AgentRenameTyping? = nil
        static let dialogDriver: AgentDialogDriver? = nil
        static let turnRecovery: AgentTurnRecovery? = CodexAdapter.turnRecovery
        static let negotiatesIdentity = true
        static let needsRuntimeStart = true
        static let hasStatusRegistry = false
        nonisolated static func sanitizedTitle(_ raw: String) -> String? {
            CodexAdapter.sanitizedTitle(raw)
        }
        nonisolated static func title(fromTranscriptAt url: URL) -> String? {
            CodexAdapter.title(fromTranscriptAt: url)
        }
        nonisolated static func timelineItems(inLine line: String, at offset: Int) -> [TimelineItem] {
            CodexAdapter.timelineItems(inLine: line, at: offset)
        }
        nonisolated static let homeMarkerFile = CodexAdapter.homeMarkerFile
        nonisolated static func identity(fromHomeData data: Data) -> AccountIdentity? {
            CodexAdapter.identity(fromHomeData: data)
        }
        static let openPromptReader: AgentOpenPromptReader? = CodexAdapter.openPromptReader
        static let searchCorpus: AgentSearchCorpus? = CodexAdapter.searchCorpus
        static let cloudCatalog: AgentCloudCatalog? = nil
        static let promptResponder: AgentPromptResponder? = CodexAdapter.promptResponder
        let thread: UUID

        func prepare(for session: Session, options: AgentOptions) async throws -> AgentBinding {
            AgentBinding(conversationID: thread, transcriptURL: nil)
        }

        func binding(for session: Session) -> AgentBinding {
            AgentBinding(conversationID: session.pinnedConversationID, transcriptURL: nil)
        }

        func location(for session: Session) -> AgentLocation {
            AgentLocation(workingDirectory: session.transcriptDirectory, binding: binding(for: session))
        }

        func launchCommand(_ b: AgentBinding, _: Session, _: AgentOptions) -> String {
            "codex resume \(b.conversationID.uuidString.lowercased())\n"
        }

        func resumeCommand(_ b: AgentBinding, _ s: Session, _ o: AgentOptions) -> String {
            launchCommand(b, s, o)
        }

        func rename(_: AgentBinding, to: String) async throws {}
        func loginInvocation(for account: AgentAccount) -> LoginInvocation { LoginInvocation(command: "", inject: nil) }
    }

    private final class SpyNotifier: Notifying {
        var notified: [UUID] = []
        var withdrawn: [UUID] = []
        func requestAuthorization() {}
        func notify(sessionID: UUID, title: String, subtitle: String, body: String) { notified.append(sessionID) }
        func withdraw(sessionID: UUID) { withdrawn.append(sessionID) }
    }

    private var projectsRoot: URL!
    private var tmp: URL { URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true) }

    override func setUpWithError() throws {
        projectsRoot = tmp.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: projectsRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: projectsRoot)
    }

    /// Swallows what the default reporter would put on screen. Nothing here is *meant* to
    /// fail a creation, but the default is a real `NSAlert`, and a test suite that can raise
    /// a panel on the machine running it is a test suite that will.
    private struct SilentReporter: AgentLaunchFailureReporting {
        func report(_ error: AgentLaunchError) {}
    }

    private func makeStore() -> SessionStore {
        let store = SessionStore(provider: nil, persistence: nil)
        store.transcriptsRootOverride = projectsRoot
        store.launchFailureReporter = SilentReporter()
        // Deterministic rather than whatever `NSApp` reports under `xctest`: read state and
        // notification delivery both branch on it.
        store.appIsActive = { false }
        store.titleResolver = { _, _, done in done(nil) }
        return store
    }

    /// Returns the tab id and the fake runtime feeding it.
    private func makeCodexTab(in store: SessionStore) async throws -> (UUID, FakeAgentRuntime) {
        let runtime = FakeAgentRuntime()
        store.overrideAdapter(StubCodexAdapter(thread: thread), for: .codex, account: nil)
        store.overrideRuntime(runtime, for: .codex, account: nil)
        let result = await store.createSession(agent: .codex, in: tmp.path)
        guard case .success(let id) = result else {
            throw XCTSkip("createSession failed: \(result)")
        }
        return (id, runtime)
    }

    private func entry(_ conversation: UUID, _ activity: SessionActivity, pid: pid_t = 1)
        -> ClaudeStatusFile.Entry {
        .init(pid: pid, sessionID: conversation, activity: activity, waitingFor: nil,
              startedAt: 1, cwd: tmp.path, procStart: "start-a")
    }

    func testAnActivityReportMovesTheTabsStatus() async throws {
        let store = makeStore()
        let (tab, runtime) = try await makeCodexTab(in: store)

        runtime.emit(.activity(.busy), for: thread)

        XCTAssertEqual(store.status(for: tab)?.activity, .busy)
    }

    /// The unread mark is what tells you a session finished while you were away, and for
    /// codex it can only come from here: there is no registry tick to produce the edge.
    func testATurnEndingMarksTheTabUnread() async throws {
        let store = makeStore()
        let (tab, runtime) = try await makeCodexTab(in: store)

        runtime.emit(.activity(.busy), for: thread)
        runtime.emit(.turnEnded, for: thread)

        XCTAssertEqual(store.status(for: tab)?.activity, .idle)
        XCTAssertTrue(store.unreadIdle.contains(tab),
                      "a codex turn ending away from the user must mark the tab unread")
    }

    /// `turn/completed` maps to `.activity(.idle)` *then* `.turnEnded`, so the second event
    /// lands on a tab that is already idle. It must not re-mark or re-notify.
    func testTheIdleReportAndTheTurnEndAgreeRatherThanFireTwice() async throws {
        let store = makeStore()
        let spy = SpyNotifier()
        store.notifier = spy
        let (tab, runtime) = try await makeCodexTab(in: store)

        runtime.emit(.activity(.busy), for: thread)
        runtime.emit(.activity(.idle), for: thread)
        store.selectSession(tab)                // the user looks at it; the mark clears
        runtime.emit(.turnEnded, for: thread)   // …and the trailing half of turn/completed lands

        XCTAssertFalse(store.unreadIdle.contains(tab),
                       "idle → idle is not an edge; the trailing turn end must not re-mark")
        XCTAssertTrue(spy.notified.isEmpty)
    }

    /// A blocked codex thread has to raise the same banner a blocked claude does.
    ///
    /// Note: no codex source produces `.waiting` any more. Codex writes nothing when it
    /// starts waiting on approval, so a codex tab reads busy through a prompt. This test
    /// covers the store's policy for the event, which claude still produces.
    func testWaitingNotifiesThroughTheSamePolicy() async throws {
        let store = makeStore()
        let spy = SpyNotifier()
        store.notifier = spy
        let (tab, runtime) = try await makeCodexTab(in: store)

        runtime.emit(.activity(.busy), for: thread)
        runtime.emit(.activity(.waiting), for: thread)

        XCTAssertEqual(spy.notified, [tab])

        runtime.emit(.activity(.busy), for: thread)
        XCTAssertEqual(spy.withdrawn, [tab], "the banner is stale once the prompt is gone")
    }

    /// The regression this file is really about. `applyRegistry` rebuilds `statuses` from
    /// pid anchors a codex tab will never have, so a tick that rebuilt blindly would erase
    /// codex's status and hand `applyReadState` a fabricated `busy → gone` edge.
    func testAClaudeRegistryTickLeavesACodexStatusAlone() async throws {
        let store = makeStore()
        let (codexTab, runtime) = try await makeCodexTab(in: store)
        let claudeTab = store.newSession(in: tmp)
        runtime.emit(.activity(.busy), for: thread)

        store.applyRegistry([1: entry(claudeTab.pinnedConversationID, .busy)])

        XCTAssertEqual(store.status(for: codexTab)?.activity, .busy,
                       "a claude scan can neither confirm nor refute a codex thread")
        XCTAssertEqual(store.status(for: claudeTab.id)?.activity, .busy)
        XCTAssertTrue(store.unreadIdle.isEmpty, "no edge happened; nothing may be marked")
    }

    /// The other direction: a codex report must not disturb the claude tabs sharing the map.
    func testACodexReportLeavesClaudeStatusesAlone() async throws {
        let store = makeStore()
        let (_, runtime) = try await makeCodexTab(in: store)
        let claudeTab = store.newSession(in: tmp)
        store.applyRegistry([1: entry(claudeTab.pinnedConversationID, .waiting)])

        runtime.emit(.activity(.busy), for: thread)

        XCTAssertEqual(store.status(for: claudeTab.id)?.activity, .waiting)
    }

    /// **The other loop over the same list, which was never gated (audit §4.7).**
    ///
    /// `applyRegistry` walks `repos` twice: once to reconcile each tab's `ConversationPin`
    /// against the scan, and once sixty lines later to rebuild `statuses`. The second loop
    /// has always refused a tab with no status registry behind it — that is
    /// `testAClaudeRegistryTickLeavesACodexStatusAlone` above. The first refused nothing, and
    /// was safe only because the match is `sessionID == pinnedConversationID` and a claude
    /// conversation UUID colliding with a codex thread UUID is not a thing. Safe by
    /// improbability rather than by a guard, next to a loop that has one, is how the two come
    /// apart.
    ///
    /// This forces the collision the improbability was standing in for: a claude row naming
    /// the codex tab's own thread id, reporting a directory that is not the tab's. Without
    /// the guard the tab is retargeted — a codex tab's transcript watcher moved onto a path
    /// `claude` reported — and `repin` would hand a codex rollout to `ConversationTitle`, a
    /// claude JSONL parser.
    func testAClaudeRowNamingACodexThreadRetargetsNothing() async throws {
        let store = makeStore()
        let (codexTab, _) = try await makeCodexTab(in: store)
        let elsewhere = projectsRoot.appendingPathComponent("elsewhere", isDirectory: true).path

        store.applyRegistry([7: .init(
            pid: 7, sessionID: thread, activity: .busy, waitingFor: nil,
            startedAt: 1, cwd: elsewhere, procStart: "start-a"
        )])

        XCTAssertEqual(
            store.repos.flatMap(\.sessions).first { $0.id == codexTab }?.transcriptDirectory,
            tmp.path,
            "a scan of `claude` processes may not move a codex tab's transcript"
        )
    }

    /// Closing a codex tab drops its status the same way a claude tab's is dropped, and a
    /// later registry tick must not resurrect it from the carry-forward.
    func testClosingACodexTabDropsItsStatus() async throws {
        let store = makeStore()
        let (tab, runtime) = try await makeCodexTab(in: store)
        runtime.emit(.activity(.busy), for: thread)

        store.closeSession(tab)
        store.applyRegistry([:])

        XCTAssertNil(store.status(for: tab))
    }
}
