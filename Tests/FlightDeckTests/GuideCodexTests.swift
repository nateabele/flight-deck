import IntakeKit
import XCTest
@testable import FlightDeck

/// What a guided project's codex thread is started with, and that no other project's is.
@MainActor
final class GuideCodexTests: XCTestCase {
    private final class MemoryPreferences: PreferencesPersisting {
        var stored: Preferences?
        func load() -> Preferences? { stored }
        func save(_ preferences: Preferences) { stored = preferences }
    }

    private final class FakePersistence: SessionPersisting {
        var stored: SessionSnapshot?
        func load() -> SessionSnapshot? { stored }
        func save(_ snapshot: SessionSnapshot) { stored = snapshot }
    }

    private struct SilentReporter: AgentLaunchFailureReporting {
        func report(_ error: AgentLaunchError) {}
    }

    private var temp: URL!
    private let bundle = Bundle(for: GuideCodexTests.self)

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("guide codex \(UUID().uuidString)")
        for project in ["guided", "plain"] {
            try FileManager.default.createDirectory(
                at: temp.appendingPathComponent(project), withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: temp) }

    // MARK: The pure half

    func testGuideSkillsResolveFromTheGuidePack() throws {
        for (skill, name) in [(CodexBundledSkill.guideStart, "guide-start"), (.guideExplain, "guide-explain")] {
            let source = try XCTUnwrap(skill.bundledSource(bundle: bundle))
            XCTAssertTrue(source.path.hasSuffix("GuidePlugin/skills/\(name)"), source.path)
            XCTAssertEqual(skill.directoryName, "flightdeck-\(name)")
        }
        XCTAssertEqual(CodexBundledSkill.guideSet, [.guideStart, .guideExplain])
    }

    func testGuidedCodexRunsWithoutApprovals() {
        let options = GuideLaunch.codexOptions(.init(), guided: true)
        XCTAssertEqual(options, CodexThreadOptions(sandbox: "workspace-write", approvalPolicy: "never"))
    }

    func testAPersonsCodexChoiceIsKept() {
        let asks = GuideLaunch.codexOptions(.init(model: "m", approvalPolicy: "on-request"), guided: true)
        XCTAssertEqual(asks, CodexThreadOptions(model: "m", sandbox: "workspace-write", approvalPolicy: "on-request"))
        let reads = GuideLaunch.codexOptions(.init(sandbox: "read-only"), guided: true)
        XCTAssertEqual(reads, CodexThreadOptions(sandbox: "read-only", approvalPolicy: "never"))
    }

    func testNotGuidedIsUnchanged() {
        for options in [CodexThreadOptions(), CodexThreadOptions(model: "m", sandbox: "read-only")] {
            XCTAssertEqual(GuideLaunch.codexOptions(options, guided: false), options)
        }
    }

    func testTheOrientationIsThePacksOwnTextTrimmed() throws {
        let text = try XCTUnwrap(GuideLaunch.orientationText(guidePack: GuidePluginLocation.directory(bundle: bundle)))
        XCTAssertTrue(text.hasPrefix("This project is guided."), text)
        XCTAssertEqual(text, text.trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertNil(GuideLaunch.orientationText(guidePack: nil))
        XCTAssertNil(GuideLaunch.orientationText(guidePack: temp))
    }

    // MARK: Through the store

    private let transport = CodexResumeTests.ScriptedTransport()
    private let preferences = PreferencesStore(persistence: MemoryPreferences())
    private var installs: [URL] = []

    private func project(_ name: String) -> String { temp.appendingPathComponent(name).path }

    private var account: UUID? { preferences.resolvedAccountID(for: .codex, in: nil) }

    /// The texts of the last `thread/inject_items`, in order.
    private func injected() -> [String] {
        (transport.lastParams["thread/inject_items"]?["items"] as? [[String: Any]] ?? [])
            .compactMap { ($0["content"] as? [[String: Any]])?.first?["text"] as? String }
    }

    /// A store whose `guided` project is guided and whose `plain` one is not, on one codex account.
    private func makeStore(persistence: SessionPersisting? = nil) -> SessionStore {
        let store = SessionStore(provider: nil, persistence: persistence, preferences: preferences)
        store.transcriptsRootOverride = temp
        // Never the user's real `~/.codex/session_index.jsonl`: these tests create codex tabs.
        store.codexIndexURLOverride = temp.appendingPathComponent("session_index.jsonl")
        store.launchFailureReporter = SilentReporter()
        store.guidePack = { [bundle] in GuidePluginLocation.directory(bundle: bundle) }
        store.installCodexGuideSkills = { [weak self] in self?.installs.append($0) }
        var adapter = CodexAdapter(rpc: CodexRPC(transport: transport), rolloutExists: { _ in true })
        adapter.orientation = "normal"
        adapter.sharedSocketPath = "/tmp/codex.sock"
        store.overrideAdapter(adapter, for: .codex, account: account)
        preferences.setProjectSettings(project("guided"), ProjectSettings(guided: true))
        return store
    }

    /// One account's adapter serves both projects, so the second thread proves that nothing the
    /// guided one was given stayed on it.
    func testOnlyTheGuidedProjectsThreadGetsTheGuide() async throws {
        let store = makeStore()
        let guided = project("guided"), plain = project("plain")

        _ = try await store.createSession(agent: .codex, in: guided).get()
        XCTAssertEqual(injected(), ["normal", try XCTUnwrap(GuideLaunch.orientationText(guidePack: store.guidePack()))])
        XCTAssertEqual(transport.lastParams["thread/start"]?["approvalPolicy"] as? String, "never")
        XCTAssertEqual(transport.lastParams["thread/start"]?["sandbox"] as? String, "workspace-write")
        XCTAssertEqual(installs, [account.flatMap { preferences.account(id: $0)?.home } ?? AgentID.codex.builtInHome])
        // The running daemon is told about the new skills before the thread that needs them starts.
        XCTAssertEqual(transport.lastParams["skills/list"]?["cwds"] as? [String], [guided])
        XCTAssertLessThan(try XCTUnwrap(transport.methods.firstIndex(of: "skills/list")),
                          try XCTUnwrap(transport.methods.firstIndex(of: "thread/start")))

        _ = try await store.createSession(agent: .codex, in: plain).get()
        XCTAssertEqual(transport.lastParams["thread/start"]?["cwd"] as? String, plain)
        XCTAssertEqual(injected(), ["normal"])
        XCTAssertNil(transport.lastParams["thread/start"]?["approvalPolicy"])
        XCTAssertNil(transport.lastParams["thread/start"]?["sandbox"])
        XCTAssertEqual(installs.count, 1)
        XCTAssertEqual(transport.methods.filter { $0 == "skills/list" }.count, 1)
    }

    /// A restored guided tab gets the skills before its pin is settled, and a thread that has to be
    /// replaced because the old one is gone starts out guided like any other.
    func testARestoredGuidedTabIsGuidedToo() async throws {
        let tab = UUID()
        let persistence = FakePersistence()
        persistence.stored = SessionSnapshot(
            sessions: [.init(id: tab, title: "t", workingDirectory: project("guided"), pinnedConversationID: UUID(),
                             agent: .codex, transcriptPath: "/r/old.jsonl")],
            selectedSessionID: tab, sessionCounter: 1)
        transport.threadMissing = true
        let store = makeStore(persistence: persistence)

        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        await store.codexRestoreTask?.value

        XCTAssertEqual(installs.count, 1)
        XCTAssertEqual(injected(), ["normal", try XCTUnwrap(GuideLaunch.orientationText(guidePack: store.guidePack()))])
        XCTAssertEqual(transport.lastParams["thread/start"]?["approvalPolicy"] as? String, "never")
        XCTAssertLessThan(try XCTUnwrap(transport.methods.firstIndex(of: "skills/list")),
                          try XCTUnwrap(transport.methods.firstIndex(of: "thread/read")))
    }

    /// A TUI with its own app-server reads its settings from the command line alone.
    func testTheFlagPathCarriesTheProfileToo() {
        let options = GuideLaunch.codexOptions(.init(), guided: true)
        XCTAssertEqual(options.launchArguments,
                       ["--sandbox", "'workspace-write'", "--config", #"'approval_policy="never"'"#])
    }
}
