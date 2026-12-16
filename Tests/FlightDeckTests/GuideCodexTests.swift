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

    /// No daemon exists, so retiring a moved tab's agent has nothing real to stop.
    private final class NoDaemons: DaemonControlling {
        func isLive(_ id: UUID) -> Bool { false }
        func isLive(socketPath: String) -> Bool { false }
        func daemonPID(_ id: UUID) -> pid_t? { nil }
        func daemonPID(socketPath: String) -> pid_t? { nil }
        func terminate(_ id: UUID) {}
        func terminate(socketPath: String) {}
        func peerPID(socketPath: String) -> pid_t? { nil }
        func terminate(pid: pid_t, socketPath: String) {}
        func stop(_ id: UUID) {}
        func cont(_ id: UUID) {}
    }

    private struct SilentReporter: AgentLaunchFailureReporting {
        func report(_ error: AgentLaunchError) {}
    }

    private var temp: URL!
    private let bundle = Bundle(for: GuideCodexTests.self)

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("guide codex \(UUID().uuidString)")
        for project in ["guided", "guided two", "plain"] {
            try FileManager.default.createDirectory(
                at: temp.appendingPathComponent(project), withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: temp) }

    // MARK: The pure half

    func testGuideSkillsResolveFromTheGuidePack() throws {
        for (skill, name) in [(CodexBundledSkill.newProject, "new-project"), (.guideStart, "guide-start"), (.guideExplain, "guide-explain")] {
            let source = try XCTUnwrap(skill.bundledSource(bundle: bundle))
            XCTAssertTrue(source.path.hasSuffix("GuidePlugin/skills/\(name)"), source.path)
            XCTAssertEqual(skill.directoryName, "flightdeck-\(name)")
        }
        XCTAssertEqual(CodexBundledSkill.guideSet, [.newProject, .guideStart, .guideExplain])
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
    /// The codex homes that hold a guide skill on disk, and every time the store looked.
    private var homesWithSkills: Set<URL> = []
    private var lookups: [URL] = []

    private func project(_ name: String) -> String { temp.appendingPathComponent(name).path }

    private var account: UUID? { preferences.resolvedAccountID(for: .codex, in: nil) }

    private var accountHome: URL { account.flatMap { preferences.account(id: $0)?.home } ?? AgentID.codex.builtInHome }

    /// All a thread outside guided mode is ever sent: enough to overrule a daemon that a guided
    /// tab's shell started, and nothing about guided mode itself.
    private static let standDown = ["FD_GUIDED": "0"]

    private static let guideEnvironment = GuideLaunch.environment(
        guided: true, explainMore: false, worker: false, guideBinary: URL(fileURLWithPath: "/Fake.app/fd-guide"))

    /// The same, for a tab of `name`: each project's thread is told its own folder.
    private func guideEnvironment(_ name: String) -> [String: String] {
        Self.guideEnvironment.merging([GuideLaunch.rootKey: project(name)]) { $1 }
    }

    /// What the last `method` request set in the thread's shell environment.
    private func sentEnvironment(_ method: String) -> [String: String]? {
        let config = transport.lastParams[method]?["config"] as? [String: Any]
        return (config?["shell_environment_policy"] as? [String: Any])?["set"] as? [String: String]
    }

    /// One codex tab per project named, as a previous run saved them.
    private func restoring(_ projects: [String] = ["guided"]) -> FakePersistence {
        let persistence = FakePersistence()
        persistence.stored = SessionSnapshot(
            sessions: projects.map {
                .init(id: UUID(), title: "t", workingDirectory: project($0), pinnedConversationID: UUID(),
                      agent: .codex, transcriptPath: "/r/old.jsonl")
            },
            selectedSessionID: nil, sessionCounter: projects.count)
        return persistence
    }

    /// The texts of the last `thread/inject_items`, in order.
    private func injected() -> [String] {
        (transport.lastParams["thread/inject_items"]?["items"] as? [[String: Any]] ?? [])
            .compactMap { ($0["content"] as? [[String: Any]])?.first?["text"] as? String }
    }

    /// A store whose `guided` project is guided and whose `plain` one is not, on one codex account.
    private func makeStore(persistence: SessionPersisting? = nil) -> SessionStore {
        let store = SessionStore(provider: nil, persistence: persistence, preferences: preferences,
                                 daemonControl: NoDaemons())
        store.transcriptsRootOverride = temp
        // Never the user's real `~/.codex/session_index.jsonl`: these tests create codex tabs.
        store.codexIndexURLOverride = temp.appendingPathComponent("session_index.jsonl")
        store.launchFailureReporter = SilentReporter()
        store.guidePack = { [bundle] in GuidePluginLocation.directory(bundle: bundle) }
        store.guideBinary = { URL(fileURLWithPath: "/Fake.app/fd-guide") }
        store.installCodexGuideSkills = { [weak self] in self?.installs.append($0) }
        store.codexHomeHoldsGuideSkills = { [weak self] home in
            self?.lookups.append(home)
            return self?.homesWithSkills.contains(home) ?? false
        }
        store.overrideAdapter(adapter(over: transport), for: .codex, account: account)
        for name in ["guided", "guided two"] {
            preferences.setProjectSettings(project(name), ProjectSettings(guided: true))
        }
        return store
    }

    /// An account's adapter as `startCodex` leaves it on a current codex.
    private func adapter(over transport: CodexTransport) -> CodexAdapter {
        var adapter = CodexAdapter(rpc: CodexRPC(transport: transport), rolloutExists: { _ in true })
        adapter.orientation = "normal"
        adapter.sharedSocketPath = "/tmp/codex.sock"
        adapter.approvalsReviewerSupported = true
        return adapter
    }

    /// One account's adapter serves both projects, so the second thread proves that nothing the
    /// guided one was given stayed on it.
    func testOnlyTheGuidedProjectsThreadGetsTheGuide() async throws {
        let store = makeStore()
        let guided = project("guided"), plain = project("plain")

        _ = try await store.createSession(agent: .codex, in: guided).get()
        XCTAssertEqual(injected(), ["normal", try XCTUnwrap(GuideLaunch.orientation(guidePack: store.guidePack(), worker: false))])
        XCTAssertEqual(transport.lastParams["thread/start"]?["approvalPolicy"] as? String, "on-request")
        XCTAssertEqual(transport.lastParams["thread/start"]?["approvalsReviewer"] as? String, "auto_review")
        XCTAssertNil(transport.lastParams["thread/start"]?["sandbox"])
        XCTAssertEqual(sentEnvironment("thread/start"), guideEnvironment("guided"))
        XCTAssertEqual(installs, [accountHome])
        // The running daemon is told about the new skills before the thread that needs them starts.
        XCTAssertEqual(transport.lastParams["skills/list"]?["cwds"] as? [String], [guided])
        XCTAssertLessThan(try XCTUnwrap(transport.methods.firstIndex(of: "skills/list")),
                          try XCTUnwrap(transport.methods.firstIndex(of: "thread/start")))

        _ = try await store.createSession(agent: .codex, in: plain).get()
        XCTAssertEqual(transport.lastParams["thread/start"]?["cwd"] as? String, plain)
        XCTAssertEqual(injected(), ["normal"])
        // The home now holds the guide skills, so this thread is told it is not guided, and no more.
        XCTAssertEqual(Set(try XCTUnwrap(transport.lastParams["thread/start"]).keys), ["cwd", "config"])
        XCTAssertEqual(Set(try XCTUnwrap(transport.lastParams["thread/start"]?["config"] as? [String: Any]).keys),
                       ["shell_environment_policy"])
        XCTAssertEqual(sentEnvironment("thread/start"), Self.standDown)
        XCTAssertEqual(lookups, [], "the store installed them itself, so it does not go and look")
        XCTAssertEqual(installs.count, 1)
        XCTAssertEqual(transport.methods.filter { $0 == "skills/list" }.count, 1)
    }

    /// The skills a person deleted from the account's home stay deleted, so a later guided thread is
    /// told where to read them instead.
    func testAGuidedThreadIsToldWhereTheSkillsAre() async throws {
        let store = makeStore(), pack = try XCTUnwrap(store.guidePack())
        _ = try await store.createSession(agent: .codex, in: project("guided")).get()
        for skill in CodexBundledSkill.guideSet {
            XCTAssertTrue(try XCTUnwrap(injected().last).contains("`\(GuidePluginLocation.skillFile(skill.name, in: pack).path)`"))
        }
    }

    func testEachThreadIsToldItsOwnProjectsFolder() async throws {
        let store = makeStore()
        for name in ["guided", "guided two"] {
            _ = try await store.createSession(agent: .codex, in: project(name)).get()
            XCTAssertEqual(sentEnvironment("thread/start")?["FD_GUIDE_ROOT"], project(name))
        }
    }

    // MARK: Threads that are not guided

    /// A developer who never used guided mode: start, swarm worker and resume are what they were
    /// before guided mode existed.
    func testADeveloperWithoutTheGuideSkillsIsSentNothing() async throws {
        let store = makeStore(persistence: restoring(["plain"]))
        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        await store.codexRestoreTask?.value
        XCTAssertEqual(Set(try XCTUnwrap(transport.lastParams["thread/resume"]).keys), ["threadId", "excludeTurns"])
        for worker in [false, true] {
            _ = try await store.createSession(agent: .codex, in: project("plain"), swarmAgent: worker).get()
            XCTAssertEqual(Set(try XCTUnwrap(transport.lastParams["thread/start"]).keys), ["cwd"])
        }
        XCTAssertEqual(installs, [])
    }

    /// A daemon that a guided tab's shell started runs every thread's commands with `FD_GUIDED=1`,
    /// and it outlives the app, so the skills an earlier run left in the home are enough to need this.
    func testAPlainThreadOnAnAccountHoldingTheSkillsIsToldItIsNotGuided() async throws {
        homesWithSkills = [accountHome]
        let store = makeStore()
        for worker in [false, true] {
            _ = try await store.createSession(agent: .codex, in: project("plain"), swarmAgent: worker).get()
            XCTAssertEqual(sentEnvironment("thread/start"), Self.standDown)
        }
        XCTAssertEqual(lookups, [accountHome], "a home that holds them is not asked again")
        XCTAssertEqual(installs, [])
        XCTAssertFalse(transport.methods.contains("skills/list"))
    }

    /// Looked up once for the account, however many tabs wait on the restore.
    func testARestoredPlainThreadIsToldItIsNotGuided() async throws {
        homesWithSkills = [accountHome]
        let store = makeStore(persistence: restoring(["plain", "plain", "plain"]))
        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        await store.codexRestoreTask?.value
        XCTAssertEqual(sentEnvironment("thread/resume"), Self.standDown)
        XCTAssertEqual(lookups, [accountHome])
    }

    /// This restore is what puts the skills in the home, so the plain tab cannot rely on an earlier run.
    func testAPlainTabRestoredBesideAGuidedOneIsToldItIsNotGuided() async throws {
        let store = makeStore(persistence: restoring(["guided", "plain"]))
        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        await store.codexRestoreTask?.value
        XCTAssertEqual(sentEnvironment("thread/resume"), Self.standDown)
    }

    /// Each account's home is its own answer.
    func testAPlainTabMovedToAnAccountHoldingTheSkillsIsToldItIsNotGuided() async throws {
        let (store, there, second) = try await movingToASecondAccount(project: "plain") { self.homesWithSkills = [$0] }
        XCTAssertEqual(Set(try XCTUnwrap(transport.lastParams["thread/start"]).keys), ["cwd"])
        let policy = (there.lastParams["thread/resume"]?["config"] as? [String: Any])?["shell_environment_policy"] as? [String: Any]
        XCTAssertEqual(policy?["set"] as? [String: String], Self.standDown)
        XCTAssertEqual(lookups.last, second)
        XCTAssertEqual(installs, [])
        withExtendedLifetime(store) {}
    }

    /// A restored guided tab gets the skills before its pin is settled, and a thread that has to be
    /// replaced because the old one is gone starts out guided like any other.
    func testARestoredGuidedTabIsGuidedToo() async throws {
        transport.threadMissing = true
        let store = makeStore(persistence: restoring())

        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        await store.codexRestoreTask?.value

        XCTAssertEqual(installs.count, 1)
        XCTAssertEqual(injected(), ["normal", try XCTUnwrap(GuideLaunch.orientation(guidePack: store.guidePack(), worker: false))])
        XCTAssertEqual(transport.lastParams["thread/start"]?["approvalsReviewer"] as? String, "auto_review")
        XCTAssertEqual(sentEnvironment("thread/start"), guideEnvironment("guided"))
        XCTAssertLessThan(try XCTUnwrap(transport.methods.firstIndex(of: "skills/list")),
                          try XCTUnwrap(transport.methods.firstIndex(of: "thread/read")))
    }

    /// Every tab waits for this before it is typed at, guided or not, so its cost must not grow
    /// with the number of guided tabs.
    func testARestoreInstallsOncePerAccountAndNamesEveryGuidedFolder() async throws {
        let store = makeStore(persistence: restoring(["guided", "plain", "guided two", "guided"]))
        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        await store.codexRestoreTask?.value
        XCTAssertEqual(installs.count, 1)
        XCTAssertEqual(transport.methods.filter { $0 == "skills/list" }.count, 1)
        XCTAssertEqual(transport.lastParams["skills/list"]?["cwds"] as? [String], [project("guided"), project("guided two")])
    }

    func testARestoreWithNoGuidedTabInstallsNothing() async {
        let store = makeStore(persistence: restoring(["plain"]))
        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        await store.codexRestoreTask?.value
        XCTAssertEqual(installs, [])
        XCTAssertFalse(transport.methods.contains("skills/list"))
    }

    /// The new account's home may never have held the skills, and its server never saw the thread.
    func testAGuidedTabMovedToAnotherAccountIsGuidedThere() async throws {
        let (store, there, second) = try await movingToASecondAccount(project: "guided")
        XCTAssertEqual(installs.map(\.path), [temp.appendingPathComponent("first").path, second.path])
        XCTAssertEqual(there.lastParams["skills/list"]?["cwds"] as? [String], [project("guided")])
        let resume = try XCTUnwrap(there.lastParams["thread/resume"])
        XCTAssertEqual(resume["approvalsReviewer"] as? String, "auto_review")
        let policy = (resume["config"] as? [String: Any])?["shell_environment_policy"] as? [String: Any]
        XCTAssertEqual(policy?["set"] as? [String: String], guideEnvironment("guided"))
        withExtendedLifetime(store) {}
    }

    /// Opens a codex tab in `name` on one account and moves it to another. Answers the second
    /// account's transport and home; `arrange` is given that home before the store exists.
    private func movingToASecondAccount(
        project name: String, arrange: (URL) -> Void = { _ in }
    ) async throws -> (SessionStore, CodexResumeTests.ScriptedTransport, URL) {
        let first = AgentAccount(agent: .codex, displayName: "First", home: temp.appendingPathComponent("first"))
        let second = AgentAccount(agent: .codex, displayName: "Second", home: temp.appendingPathComponent("second"))
        for account in [first, second] {
            try FileManager.default.createDirectory(at: account.home, withIntermediateDirectories: true)
        }
        preferences.preferences.accountList = AccountList(entries: [.account(first), .account(second)])
        arrange(second.home)
        let store = makeStore()
        store.accountResolver = AccountResolver(preferences: preferences, ledger: CapacityLedger(now: Date.init))
        (store.accountSwitchDelay, store.accountSwitchGrace, store.accountSwitchWindDownLimit) = (.zero, .zero, .zero)
        let there = CodexResumeTests.ScriptedTransport()
        store.overrideAdapter(adapter(over: transport), for: .codex, account: first.id)
        store.overrideAdapter(adapter(over: there), for: .codex, account: second.id)
        let tab = try await store.createSession(agent: .codex, in: project(name), account: first.id).get()

        let answer = store.requestAccountSwitch(tab, target: "Second")
        XCTAssertTrue(answer.ok, answer.message)
        for _ in 0..<2000 where store.rollingOver.contains(tab) { try await Task.sleep(nanoseconds: 1_000_000) }

        XCTAssertEqual(store.session(for: tab)?.accountID, second.id)
        return (store, there, second.home)
    }

    /// Below the floor codex may not know the reviewer. Asking on request without one would put
    /// the approvals in front of a person, so neither half is sent; a person's own choice still is.
    func testAnOlderCodexGetsNoGuidedPermissionProfile() {
        var adapter = adapter(over: transport)
        let session = Session(title: "t", workingDirectory: "/p", agent: .codex)
        let guided = AgentOptions.codex(GuideLaunch.codexOptions(.init(model: "m"), guided: true))
        let own = AgentOptions.codex(CodexThreadOptions(approvalPolicy: "on-request"))
        XCTAssertEqual(adapter.sessionParams(guided, cwd: "/p")["approvalsReviewer"] as? String, "auto_review")

        adapter.approvalsReviewerSupported = false
        XCTAssertEqual(Set(adapter.sessionParams(guided, cwd: "/p").keys), ["cwd", "model"])
        XCTAssertEqual(adapter.sessionParams(own, cwd: "/p")["approvalPolicy"] as? String, "on-request")
        adapter.sharedSocketPath = nil
        let command = adapter.launchCommand(adapter.binding(for: session), session, guided)
        XCTAssertTrue(command.hasSuffix(" --model 'm'\n"), command)

        for (version, supported) in [("0.142.4", false), ("0.146.9", false), ("0.147.0", true), ("0.177.4", true)] {
            XCTAssertEqual(CodexVersionProbe.supportsApprovalsReviewer(version), supported, version)
        }
    }

    /// The daemon's own environment names whichever tab started it, so a restored thread needs the
    /// variables on `thread/resume` as much as a new one does on `thread/start`.
    func testAResumedGuidedThreadIsSentTheVariables() async throws {
        let store = makeStore(persistence: restoring())
        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        await store.codexRestoreTask?.value
        XCTAssertEqual(sentEnvironment("thread/resume"), guideEnvironment("guided"))
        XCTAssertFalse(transport.methods.contains("thread/start"))
    }

    /// A worker has nobody to answer it. Sent the `guide` role, its thread would be gated.
    func testASwarmWorkersThreadIsToldItIsAWorker() async throws {
        let store = makeStore()
        _ = try await store.createSession(agent: .codex, in: project("guided"), swarmAgent: true).get()
        XCTAssertEqual(sentEnvironment("thread/start")?[GuideLaunch.roleKey], "worker")
        assertIsForAWorker(try XCTUnwrap(injected().last))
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

    // MARK: Hooks

    private static let hooks = CodexGuideHooks.resolve(environment: guideEnvironment, debugBuild: false)

    /// The variables are written into the command because the hook runs in the app-server, whose
    /// environment is whichever tab started it. How much to explain is left out: the hooks do not read
    /// it, and two guided threads whose commands differed would undo each other's trust.
    func testTheGuideHooksNameTheirVariablesAndTheBinary() throws {
        let hooks = try XCTUnwrap(Self.hooks)
        let guarded = "test ! -x '/Fake.app/fd-guide' || FD_GUIDED=1 FD_GUIDE_ROLE=guide FD_GUIDE_ROOT=. '/Fake.app/fd-guide'"
        XCTAssertEqual(hooks.askCommand, "\(guarded) hook ask-gate --agent codex")
        XCTAssertEqual(hooks.stopCommand, "\(guarded) hook stop-gate --agent codex")
        let more = GuideLaunch.environment(guided: true, explainMore: true, worker: false, guideBinary: URL(fileURLWithPath: "/Fake.app/fd-guide"))
        XCTAssertEqual(CodexGuideHooks.resolve(environment: more, debugBuild: false), hooks)
    }

    /// One command for every project, or two guided threads would undo each other's trust: the hook
    /// is given the folder of markers and finds its own.
    func testEveryProjectsHookNamesTheSameOffMarkers() throws {
        func hooks(_ marker: String) throws -> CodexGuideHooks {
            try XCTUnwrap(CodexGuideHooks.resolve(environment: GuideLaunch.environment(
                guided: true, explainMore: false, worker: false, guideBinary: URL(fileURLWithPath: "/Fake.app/fd-guide"),
                offMarker: URL(fileURLWithPath: marker)), debugBuild: false))
        }
        let one = try hooks("/Flight Deck/guide-off/aa")
        XCTAssertTrue(one.stopCommand.contains(" FD_GUIDE_OFF='/Flight Deck/guide-off' "), one.stopCommand)
        XCTAssertEqual(one, try hooks("/Flight Deck/guide-off/bb"))
    }

    /// codex's own default is 600 s, and a turn would wait that long on a hook that hung.
    func testEachGuideHookHasATimeout() throws {
        let groups = try XCTUnwrap(Self.hooks).config
        XCTAssertEqual(Set(groups.keys), ["PreToolUse", "Stop"])
        for (event, group) in groups {
            XCTAssertEqual((group.first?["hooks"] as? [[String: Any]])?.map { $0["timeout"] as? Int }, [10], event)
        }
    }

    /// The app-server outlives the app, so a thread can still hold the command after the app was
    /// moved, swapped or deleted. It must then say nothing, not fail at the end of every turn. Codex
    /// runs it in the user's own shell, so it has to parse in each of them.
    func testTheGuideHookCommandsAreSilentOnceTheBinaryIsGone() throws {
        let binary = temp.appendingPathComponent("fd-guide"), shells = ["/bin/sh", "/bin/zsh", "/opt/homebrew/bin/fish"]
        let hooks = try XCTUnwrap(CodexGuideHooks.resolve(
            environment: GuideLaunch.environment(guided: true, explainMore: false, worker: false, guideBinary: binary), debugBuild: false))
        func output(_ command: String, _ shell: String) throws -> String {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: shell)
            process.arguments = ["-c", command]
            process.environment = ["PATH": "/usr/bin:/bin", "HOME": temp.path]
            (process.standardOutput, process.standardError, process.standardInput) = (pipe, pipe, FileHandle.nullDevice)
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return "\(process.terminationStatus) " + String(decoding: data, as: UTF8.self)
        }
        for shell in shells where FileManager.default.isExecutableFile(atPath: shell) {
            for command in [hooks.askCommand, hooks.stopCommand] { XCTAssertEqual(try output(command, shell), "0 ", shell) }
        }
        try Data("#!/bin/sh\necho \"$FD_GUIDED $FD_GUIDE_ROLE $*\"\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        for shell in shells where FileManager.default.isExecutableFile(atPath: shell) {
            XCTAssertEqual(try output(hooks.stopCommand, shell), "0 1 guide hook stop-gate --agent codex\n", shell)
        }
    }

    /// The app-server can have been started by a tab of another guided project. Left in, that tab's
    /// folder would be the one each of this thread's hooks looks in.
    func testAGuideHookDoesNotInheritAnotherTabsProject() throws {
        let hooks = try XCTUnwrap(CodexGuideHooks.resolve(
            environment: Self.guideEnvironment.merging([GuideLaunch.binKey: "/usr/bin/env"]) { $1 }, debugBuild: false))
        for shell in ["/bin/sh", "/bin/zsh", "/opt/homebrew/bin/fish"] where FileManager.default.isExecutableFile(atPath: shell) {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: shell)
            // `env` prints the variables it was given once the hook's own arguments are gone.
            process.arguments = ["-c", hooks.stopCommand.replacingOccurrences(of: " hook stop-gate --agent codex", with: "")]
            process.environment = ["PATH": "/usr/bin:/bin", "HOME": temp.path, "FD_GUIDE_ROOT": "/another/project"]
            process.standardOutput = pipe
            try process.run()
            let printed = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            XCTAssertTrue(printed.contains("FD_GUIDE_ROLE=guide"), shell)
            XCTAssertTrue(printed.contains("FD_GUIDE_ROOT=.\n"), shell)
        }
    }

    func testAWorkerADeveloperADebugBuildAndAMissingBinaryGetNoHooks() {
        let binary = URL(fileURLWithPath: "/Fake.app/fd-guide")
        let worker = GuideLaunch.environment(guided: true, explainMore: false, worker: true, guideBinary: binary)
        let noBinary = GuideLaunch.environment(guided: true, explainMore: false, worker: false, guideBinary: nil)
        for environment in [worker, noBinary, [:]] {
            XCTAssertNil(CodexGuideHooks.resolve(environment: environment, debugBuild: false), "\(environment)")
        }
        XCTAssertNil(CodexGuideHooks.resolve(environment: Self.guideEnvironment, debugBuild: true))
    }

    /// The `hooks` table of the last `method` request, as event -> (matcher, command).
    private func sentHooks(_ method: String) -> [String: [String?]]? {
        let config = transport.lastParams[method]?["config"] as? [String: Any]
        return (config?["hooks"] as? [String: [[String: Any]]])?.mapValues { groups in
            groups.flatMap { [$0["matcher"] as? String, ($0["hooks"] as? [[String: Any]])?.first?["command"] as? String] }
        }
    }

    /// The empty first group keeps the place of the pre-edit hook; see `CodexAdapter.hooksTable`.
    private var expectedHooks: [String: [String?]]? {
        Self.hooks.map { ["PreToolUse": [nil, nil, "request_user_input|request_user_input_async", $0.askCommand], "Stop": [nil, $0.stopCommand]] }
    }

    /// The store, with the hooks a Release build would give. The tests run in a Debug one.
    private func makeHookedStore(persistence: SessionPersisting? = nil) -> SessionStore {
        let store = makeStore(persistence: persistence)
        store.codexGuideHooks = { CodexGuideHooks.resolve(environment: $0, debugBuild: false) }
        return store
    }

    func testGuidedCodexThreadConfigCarriesTheGuideHooks() async throws {
        let store = makeHookedStore()
        _ = try await store.createSession(agent: .codex, in: project("guided")).get()
        XCTAssertNotNil(expectedHooks)
        XCTAssertEqual(sentHooks("thread/start"), expectedHooks)

        _ = try await store.createSession(agent: .codex, in: project("plain")).get()
        XCTAssertNil(sentHooks("thread/start"), "a project that is not guided is not gated")

        _ = try await store.createSession(agent: .codex, in: project("guided"), swarmAgent: true).get()
        XCTAssertNil(sentHooks("thread/start"), "a worker is not gated")
    }

    func testAResumedGuidedThreadCarriesTheGuideHooks() async {
        let store = makeHookedStore(persistence: restoring())
        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        await store.codexRestoreTask?.value
        XCTAssertNotNil(expectedHooks)
        XCTAssertEqual(sentHooks("thread/resume"), expectedHooks)
    }

    private static let switchHook = CodexSwitchAccountHook(
        script: URL(fileURLWithPath: "/p/prompt-hook.sh"), cli: URL(fileURLWithPath: "/a/flightdeck"), socket: nil)

    /// Beside the `/switch-account` hook, not in its place, and only on the shared daemon like it.
    func testTheGuideHooksJoinTheSwitchAccountHookOnTheSharedDaemon() throws {
        var adapter = adapter(over: transport)
        adapter.switchAccountHook = Self.switchHook
        adapter.guideHooks = try XCTUnwrap(Self.hooks)
        func events() -> Set<String>? {
            let config = adapter.sessionParams(.codex(CodexThreadOptions()), cwd: "/p")["config"] as? [String: Any]
            return (config?["hooks"] as? [String: Any]).map { Set($0.keys) }
        }
        XCTAssertEqual(events(), ["UserPromptSubmit", "PreToolUse", "Stop"])
        adapter.sharedSocketPath = nil
        XCTAssertNil(events())
    }

    /// A `/switch-account` hook with its scripts on disk, so it has a pre-edit hook beside it.
    private func installedSwitchHook() throws -> CodexSwitchAccountHook {
        for name in ["prompt-hook.sh", "lock-edit.sh"] {
            let script = temp.appendingPathComponent(name)
            try Data("#!/bin/sh\n".utf8).write(to: script)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        }
        return CodexSwitchAccountHook(script: temp.appendingPathComponent("prompt-hook.sh"), cli: Self.switchHook.cli, socket: nil)
    }

    /// Codex keeps trust by event and position, for every thread on the account. At the same position,
    /// starting a guided thread would stop a running Flight Control thread's edit hook, and the reverse.
    func testThePreEditHookAndTheGuidesQuestionHookNeverShareAPosition() throws {
        let hook = try installedSwitchHook(), edit = try XCTUnwrap(hook.editCommand), guide = try XCTUnwrap(Self.hooks)
        func preToolUse(guided: Bool, editHook: Bool) -> [String?]? {
            var adapter = adapter(over: transport)
            adapter.switchAccountHook = hook
            adapter.guideHooks = guided ? guide : nil
            let config = adapter.sessionParams(.codex(CodexThreadOptions()), cwd: "/p", editHook: editHook)["config"] as? [String: Any]
            let groups = (config?["hooks"] as? [String: Any])?["PreToolUse"] as? [[String: Any]]
            return groups?.map { ($0["hooks"] as? [[String: Any]])?.first?["command"] as? String }
        }
        XCTAssertEqual(preToolUse(guided: true, editHook: true), [edit, guide.askCommand])
        XCTAssertEqual(preToolUse(guided: true, editHook: false), [nil, guide.askCommand])
        XCTAssertEqual(preToolUse(guided: false, editHook: true), [edit])
        XCTAssertNil(preToolUse(guided: false, editHook: false))
    }

    /// Both are `preToolUse` hooks, so trusting by event alone would leave one for the person to review.
    func testAGuidedFlightControlThreadHasBothItsPreToolUseHooksTrusted() async throws {
        let hook = try installedSwitchHook(), guide = try XCTUnwrap(Self.hooks)
        let transport = HookListingTransport([
            ("userPromptSubmit", hook.command), ("preToolUse", try XCTUnwrap(hook.editCommand)),
            ("preToolUse", guide.askCommand), ("preToolUse", "/usr/local/bin/theirs"), ("stop", guide.stopCommand),
        ])
        var adapter = adapter(over: transport)
        adapter.switchAccountHook = hook
        adapter.guideHooks = guide
        _ = try await adapter.prepare(for: Session(title: "t", workingDirectory: "/p"), options: .codex(CodexThreadOptions()))
        XCTAssertEqual(transport.writes.map { $0.compactMap { $0["keyPath"] as? String } },
                       [[0, 1, 2, 4].map { "hooks.state.\"/<session-flags>/config.toml:\(transport.hooks[$0]["eventName"] ?? ""):\($0):0\".trusted_hash" }])
    }

    /// Lists every hook the thread was started with as untrusted, and one of the user's own.
    private final class HookListingTransport: CodexTransport {
        var onLine: ((String) -> Void)?
        private(set) var writes: [[[String: Any]]] = []
        let hooks: [[String: Any]]
        init(_ commands: [(event: String, command: String)]) {
            hooks = commands.enumerated().map { index, hook in
                ["key": "/<session-flags>/config.toml:\(hook.event):\(index):0", "eventName": hook.event, "handlerType": "command",
                 "command": hook.command, "source": "sessionFlags", "trustStatus": "untrusted", "currentHash": "sha256:\(hook.event)"]
            }
        }
        func send(_ line: String) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let method = object["method"] as? String, let id = object["id"] as? Int else { return }
            var result: [String: Any] = [:]
            switch method {
            case "thread/start": result = ["thread": ["id": "01a01705-bd49-7b70-a0a1-4514d4bda5dd", "path": "/r/t.jsonl"]]
            case "hooks/list": result = ["data": [["cwd": "/p", "hooks": hooks]]]
            case "config/batchWrite": writes.append((object["params"] as? [String: Any])?["edits"] as? [[String: Any]] ?? [])
            default: break
            }
            let reply = (try? JSONSerialization.data(withJSONObject: ["id": id, "result": result])) ?? Data()
            onLine?(String(decoding: reply, as: UTF8.self))
        }
    }

    /// An untrusted hook makes codex ask the person to review it, so each of ours is trusted, in one
    /// write, and nobody else's is. Without the `/switch-account` hook the guide's are still trusted.
    func testTheGuideHooksAreTrustedAndNoOtherHookIs() async throws {
        let guide = try XCTUnwrap(Self.hooks)
        for switchHook in [Self.switchHook, nil] {
            let transport = HookListingTransport([
                ("userPromptSubmit", Self.switchHook.command), ("preToolUse", guide.askCommand), ("stop", guide.stopCommand),
                ("postToolUse", guide.stopCommand), ("sessionStart", "/usr/local/bin/theirs"),
            ])
            var adapter = adapter(over: transport)
            adapter.switchAccountHook = switchHook
            adapter.guideHooks = guide
            _ = try await adapter.prepare(for: Session(title: "t", workingDirectory: "/p"), options: .codex(CodexThreadOptions()))
            XCTAssertEqual(transport.writes.count, 1)
            XCTAssertEqual(Set(transport.writes.first?.compactMap { $0["value"] as? String } ?? []),
                           Set(["sha256:preToolUse", "sha256:stop"] + (switchHook == nil ? [] : ["sha256:userPromptSubmit"])))
        }
    }

    /// `PATH` is not sent to the daemon, so an agent there finds the command only by this variable.
    private static let fallback = #"If `fd-guide` is not found, run `"$\#(GuideLaunch.binKey)"` in its place"#

    func testTheOrientationSaysHowToRunTheCommandWhenItIsNotOnPath() throws {
        let text = try XCTUnwrap(GuideLaunch.orientationText(guidePack: GuidePluginLocation.directory(bundle: bundle)))
        XCTAssertTrue(text.contains(Self.fallback))
    }

    /// The skills stay in a codex home that other projects share, where nothing but their own text
    /// keeps them out of an ordinary question such as "why did you choose this?".
    func testEveryGuideSkillStopsOutsideAGuidedProject() throws {
        for skill in CodexBundledSkill.guideSet {
            let folder = try XCTUnwrap(skill.bundledSource(bundle: bundle))
            let lines = try String(contentsOf: folder.appendingPathComponent("SKILL.md"), encoding: .utf8)
                .components(separatedBy: "\n")
            let description = try XCTUnwrap(lines.first { $0.hasPrefix("description: ") })
            XCTAssertTrue(description.contains("guided Flight Deck project"), skill.name)
            let first = try XCTUnwrap(lines.first { $0.hasPrefix("1. ") }), second = try XCTUnwrap(lines.first { $0.hasPrefix("2. ") })
            XCTAssertTrue(first.hasPrefix("1. Run `fd-guide brief status`."), skill.name)
            XCTAssertTrue(first.contains(Self.fallback), skill.name)
            XCTAssertTrue(second.hasPrefix("2. Continue only if it returns `guided: true`."), skill.name)
            XCTAssertTrue(second.contains("neither command runs"), skill.name)
        }
    }

    /// A TUI with its own app-server reads its settings from the command line alone.
    func testTheFlagPathCarriesTheProfileToo() {
        let options = GuideLaunch.codexOptions(.init(), guided: true)
        XCTAssertEqual(options.launchArguments,
                       ["--config", #"'approval_policy="on-request"'"#, "--config", #"'approvals_reviewer="auto_review"'"#])
    }
}
