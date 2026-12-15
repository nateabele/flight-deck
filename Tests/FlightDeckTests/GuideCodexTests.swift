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

    /// Codex asks, and its own reviewer answers, so nothing waits on a person and nothing the
    /// sandbox blocks is a dead end. No sandbox is named: naming one drops the control-socket grant.
    func testGuidedCodexIsReviewedByCodexItself() {
        let options = GuideLaunch.codexOptions(.init(model: "m"), guided: true)
        XCTAssertEqual(options, CodexThreadOptions(model: "m", approvalPolicy: "on-request", approvalsReviewer: "auto_review"))
        let socket = URL(fileURLWithPath: "/s/control.sock")
        XCTAssertFalse(CodexControlAccess.configOverrides(socket: socket, options: options).isEmpty)
        XCTAssertFalse(CodexControlAccess.launchFlags(socket: socket, options: options).isEmpty)
    }

    /// One permission choice of theirs keeps all three as they are: a half-mixed profile is nobody's.
    func testAPersonsCodexChoiceIsKept() {
        for chosen in [CodexThreadOptions(approvalPolicy: "never"), CodexThreadOptions(sandbox: "read-only"),
                       CodexThreadOptions(approvalsReviewer: "user")] {
            XCTAssertEqual(GuideLaunch.codexOptions(chosen, guided: true), chosen)
        }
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

    private static let guideEnvironment = GuideLaunch.environment(
        guided: true, explainMore: false, worker: false, guideBinary: URL(fileURLWithPath: "/Fake.app/fd-guide"))

    /// What the last `method` request set in the thread's shell environment.
    private func sentEnvironment(_ method: String) -> [String: String]? {
        let config = transport.lastParams[method]?["config"] as? [String: Any]
        return (config?["shell_environment_policy"] as? [String: Any])?["set"] as? [String: String]
    }

    /// One codex tab of the guided project, as a previous run saved it.
    private func restoring() -> FakePersistence {
        let tab = UUID(), persistence = FakePersistence()
        persistence.stored = SessionSnapshot(
            sessions: [.init(id: tab, title: "t", workingDirectory: project("guided"), pinnedConversationID: UUID(),
                             agent: .codex, transcriptPath: "/r/old.jsonl")],
            selectedSessionID: tab, sessionCounter: 1)
        return persistence
    }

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
        store.guideBinary = { URL(fileURLWithPath: "/Fake.app/fd-guide") }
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
        XCTAssertEqual(transport.lastParams["thread/start"]?["approvalPolicy"] as? String, "on-request")
        XCTAssertEqual(transport.lastParams["thread/start"]?["approvalsReviewer"] as? String, "auto_review")
        XCTAssertNil(transport.lastParams["thread/start"]?["sandbox"])
        XCTAssertEqual(sentEnvironment("thread/start"), Self.guideEnvironment)
        XCTAssertEqual(installs, [account.flatMap { preferences.account(id: $0)?.home } ?? AgentID.codex.builtInHome])
        // The running daemon is told about the new skills before the thread that needs them starts.
        XCTAssertEqual(transport.lastParams["skills/list"]?["cwds"] as? [String], [guided])
        XCTAssertLessThan(try XCTUnwrap(transport.methods.firstIndex(of: "skills/list")),
                          try XCTUnwrap(transport.methods.firstIndex(of: "thread/start")))

        _ = try await store.createSession(agent: .codex, in: plain).get()
        XCTAssertEqual(transport.lastParams["thread/start"]?["cwd"] as? String, plain)
        XCTAssertEqual(injected(), ["normal"])
        XCTAssertEqual(Set(try XCTUnwrap(transport.lastParams["thread/start"]).keys), ["cwd"], "a developer's thread is untouched")
        XCTAssertEqual(installs.count, 1)
        XCTAssertEqual(transport.methods.filter { $0 == "skills/list" }.count, 1)
    }

    /// A restored guided tab gets the skills before its pin is settled, and a thread that has to be
    /// replaced because the old one is gone starts out guided like any other.
    func testARestoredGuidedTabIsGuidedToo() async throws {
        transport.threadMissing = true
        let store = makeStore(persistence: restoring())

        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        await store.codexRestoreTask?.value

        XCTAssertEqual(installs.count, 1)
        XCTAssertEqual(injected(), ["normal", try XCTUnwrap(GuideLaunch.orientationText(guidePack: store.guidePack()))])
        XCTAssertEqual(transport.lastParams["thread/start"]?["approvalsReviewer"] as? String, "auto_review")
        XCTAssertEqual(sentEnvironment("thread/start"), Self.guideEnvironment)
        XCTAssertLessThan(try XCTUnwrap(transport.methods.firstIndex(of: "skills/list")),
                          try XCTUnwrap(transport.methods.firstIndex(of: "thread/read")))
    }

    /// The daemon's own environment names whichever tab started it, so a restored thread needs the
    /// variables on `thread/resume` as much as a new one does on `thread/start`.
    func testAResumedGuidedThreadIsSentTheVariables() async throws {
        let store = makeStore(persistence: restoring())
        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        await store.codexRestoreTask?.value
        XCTAssertEqual(sentEnvironment("thread/resume"), Self.guideEnvironment)
        XCTAssertFalse(transport.methods.contains("thread/start"))
    }

    /// A worker has nobody to answer it. Sent the `guide` role, its thread would be gated.
    func testASwarmWorkersThreadIsToldItIsAWorker() async throws {
        let store = makeStore()
        _ = try await store.createSession(agent: .codex, in: project("guided"), openedBySwarm: true).get()
        XCTAssertEqual(sentEnvironment("thread/start")?[GuideLaunch.roleKey], "worker")
    }

    /// Merged beside the grant and the user's own settings, and only on the shared daemon: a TUI
    /// with its own app-server already runs commands in the tab's environment.
    func testTheVariablesJoinTheOtherConfigAndOnlyOnTheSharedDaemon() throws {
        var adapter = CodexAdapter(rpc: CodexRPC(transport: transport))
        adapter.guideEnvironment = Self.guideEnvironment
        adapter.controlSocket = URL(fileURLWithPath: "/s/control.sock")
        adapter.controlAccessSupported = true
        let options = AgentOptions.codex(CodexThreadOptions(reasoningEffort: "high"))
        XCTAssertNil((adapter.sessionParams(options, cwd: "/p")["config"] as? [String: Any])?["shell_environment_policy"])
        adapter.sharedSocketPath = "/tmp/codex.sock"
        let config = try XCTUnwrap(adapter.sessionParams(options, cwd: "/p")["config"] as? [String: Any])
        XCTAssertEqual((config["shell_environment_policy"] as? [String: Any])?["set"] as? [String: String], Self.guideEnvironment)
        XCTAssertEqual(config["model_reasoning_effort"] as? String, "high")
        XCTAssertEqual(config["default_permissions"] as? String, "flightdeck")
    }

    /// `PATH` is not sent to the daemon, so an agent there finds the command only by this variable.
    func testTheGuideSaysHowToRunTheCommandWhenItIsNotOnPath() throws {
        let pack = try XCTUnwrap(GuidePluginLocation.directory(bundle: bundle))
        for file in ["context/guided-start.md", "skills/guide-start/SKILL.md"] {
            let text = try String(contentsOf: pack.appendingPathComponent(file), encoding: .utf8)
            XCTAssertTrue(text.contains(#""$\#(GuideLaunch.binKey)""#), file)
        }
    }

    /// A TUI with its own app-server reads its settings from the command line alone.
    func testTheFlagPathCarriesTheProfileToo() {
        let options = GuideLaunch.codexOptions(.init(), guided: true)
        XCTAssertEqual(options.launchArguments,
                       ["--config", #"'approval_policy="on-request"'"#, "--config", #"'approvals_reviewer="auto_review"'"#])
    }
}
