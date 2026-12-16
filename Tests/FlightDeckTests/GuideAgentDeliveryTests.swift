import GuideKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// What the store gives a guided project's OpenCode, grok and agy tabs, and that a developer's tab
/// on the same account gets none of it. Codex has its own file (`GuideCodexTests`).
@MainActor
final class GuideAgentDeliveryTests: XCTestCase {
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

    private final class RecordingProvider: SurfaceProvider {
        var configs: [Ghostty.SurfaceConfiguration] = []
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? {
            configs.append(config)
            return nil
        }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }

    private struct SilentReporter: AgentLaunchFailureReporting {
        func report(_ error: AgentLaunchError) {}
    }

    /// The copies the store asked for. Locked: they run off the main actor.
    private final class Copies: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [String] = []
        var all: [String] { lock.withLock { made } }
        func add(_ agent: AgentID, _ home: URL) { lock.withLock { made.append("\(agent.rawValue) \(home.path)") } }
    }

    private var temp: URL!
    private let provider = RecordingProvider()
    private let preferences = PreferencesStore(persistence: MemoryPreferences())
    private let http = ScriptedOpenCodeHTTP()
    private let copies = Copies()
    private var pack: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("guide delivery \(UUID().uuidString)")
        for project in ["guided", "guided two", "plain"] {
            try FileManager.default.createDirectory(at: temp.appendingPathComponent(project), withIntermediateDirectories: true)
        }
        pack = try XCTUnwrap(GuidePluginLocation.directory(bundle: Bundle(for: Self.self)))
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: temp) }

    private func project(_ name: String) -> String { temp.appendingPathComponent(name).path }

    private func makeStore(persistence: SessionPersisting? = nil) -> SessionStore {
        let store = SessionStore(provider: provider, persistence: persistence, preferences: preferences)
        store.transcriptsRootOverride = temp
        store.launchFailureReporter = SilentReporter()
        store.guidePack = { [pack] in pack }
        store.guideBinary = { URL(fileURLWithPath: "/Fake App.app/Contents/MacOS/fd-guide") }
        store.installHomeGuideSkills = { [copies] in copies.add($0, $1); return true }
        for name in ["guided", "guided two"] {
            preferences.setProjectSettings(project(name), ProjectSettings(guided: true))
        }
        return store
    }

    private func restoring(_ agent: AgentID, _ projects: [String]) -> FakePersistence {
        let persistence = FakePersistence()
        persistence.stored = SessionSnapshot(
            sessions: projects.map {
                .init(id: UUID(), title: "t", workingDirectory: project($0), pinnedConversationID: UUID(),
                      agent: agent, transcriptPath: agent == .opencode ? "/m/ses_old.jsonl" : nil)
            },
            selectedSessionID: nil, sessionCounter: projects.count)
        return persistence
    }

    // MARK: OpenCode

    private func useScriptedServer(_ store: SessionStore) {
        var adapter = OpenCodeAdapter(server: FakeOpenCodeServer(databaseURL: URL(fileURLWithPath: "/tmp/x/opencode/opencode.db")))
        adapter.mirrorRoot = temp.appendingPathComponent("mirror")
        adapter.transport = { [http] _ in http }
        let account = preferences.resolvedAccountID(for: .opencode, in: nil)
        store.overrideAdapter(adapter, for: .opencode, account: account)
        store.overrideRuntime(FakeAgentRuntime(), for: .opencode, account: account)
        http.on("POST", "/session", json: ["id": "ses_new", "title": "t"])
        http.on("POST", "/session/ses_new/message", json: ["info": ["role": "user"]])
    }

    private func injected() -> [String] {
        http.requests.filter { $0.path.hasSuffix("/message") }
            .flatMap { http.body(of: $0)?["parts"] as? [[String: Any]] ?? [] }
            .compactMap { $0["text"] as? String }
    }

    /// The tab's variables never reach an OpenCode command, so the text has to end with a command
    /// that works without them. Run for real here: a stand-in prints what it was given.
    func testAGuidedOpenCodeSessionIsToldACommandThatCarriesItsOwnVariables() async throws {
        let binary = temp.appendingPathComponent("it's a tool/fd-guide")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\necho \"$FD_GUIDED $FD_GUIDE_ROLE $FD_GUIDE_EXPLAIN $FD_GUIDE_ROOT $FD_GUIDE_OFF $*\"\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        let store = makeStore()
        store.guideBinary = { binary }
        let off = GuideOffMarker(folder: temp.appendingPathComponent("it's a state/guide-off"))
        store.guideOff = off
        useScriptedServer(store)

        _ = try await store.createSession(agent: .opencode, in: project("guided")).get()
        let text = try XCTUnwrap(injected().first)
        XCTAssertTrue(text.hasPrefix(try XCTUnwrap(GuideLaunch.orientationText(guidePack: pack))), text)
        XCTAssertTrue(text.hasSuffix(" brief status`"), text)
        let command = try XCTUnwrap(text.dropLast().components(separatedBy: "`").last)
        XCTAssertTrue(command.hasPrefix("FD_GUIDED=1 "), command)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.environment = ["PATH": "/usr/bin:/bin"]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                       "1 guide normal \(project("guided")) \(off.file(for: project("guided")).path) brief status\n",
                       "both paths have spaces in them")

        _ = try await store.createSession(agent: .opencode, in: project("plain")).get()
        XCTAssertEqual(injected().count, 1, "a developer's session on the same server is sent nothing")
    }

    func testASwarmWorkersOpenCodeSessionIsToldItIsAWorker() async throws {
        let store = makeStore()
        useScriptedServer(store)
        _ = try await store.createSession(agent: .opencode, in: project("guided"), swarmAgent: true).get()
        let text = try XCTUnwrap(injected().first)
        XCTAssertTrue(text.contains("FD_GUIDE_ROLE=worker"), text)
        assertIsForAWorker(text)
    }

    /// A server that was running before the project was guided does not list the guide skills, so the
    /// text names their files. A pack that moved its skills would leave those paths dangling.
    func testTheOpenCodeOrientationNamesEachGuideSkillsFile() throws {
        let environment = GuideLaunch.environment(
            guided: true, explainMore: false, worker: false, guideBinary: URL(fileURLWithPath: "/b/fd-guide"))
        let text = try XCTUnwrap(GuideLaunch.openCodeOrientation(guidePack: pack, environment: environment))
        for skill in CodexBundledSkill.guideSet {
            let file = GuidePluginLocation.skillFile(skill.name, in: pack)
            XCTAssertTrue(file.path.hasPrefix("/"))
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), file.path)
            XCTAssertTrue(text.contains("`\(file.path)`"), text)
        }
        XCTAssertTrue(text.contains("not in your skill list"), text)
        XCTAssertTrue(text.hasSuffix(" brief status`"), text)
    }

    /// With no binary there is no command to spell out, and one naming nothing would only fail.
    func testWithoutTheBinaryTheOrientationNamesNoCommand() throws {
        let environment = GuideLaunch.environment(guided: true, explainMore: false, worker: false, guideBinary: nil)
        let text = try XCTUnwrap(GuideLaunch.openCodeOrientation(guidePack: pack, environment: environment))
        XCTAssertTrue(text.hasPrefix(try XCTUnwrap(GuideLaunch.orientationText(guidePack: pack))))
        XCTAssertFalse(text.contains("FD_GUIDED=1"), text)
        XCTAssertNil(GuideLaunch.openCodeOrientation(guidePack: nil, environment: environment))
    }

    /// The real stack behind a fake server: the creation fails against a dead endpoint, after the
    /// server was started, which is when the real one reads the pack.
    func testTheServerStartsWithTheGuideSkillsOnlyForAGuidedTab() async {
        for (name, expected) in [("plain", nil), ("guided", pack)] as [(String, URL?)] {
            let server = FakeOpenCodeServer(running: false)
            let store = makeStore()
            store.openCodeServerFactory = { _ in server }
            _ = await store.createSession(agent: .opencode, in: project(name))
            XCTAssertEqual(server.packs, [expected], name)
        }
    }

    func testARestoredGuidedTabCountsWhenTheServerStarts() async {
        for (projects, expected) in [(["plain"], nil), (["plain", "guided"], pack)] as [([String], URL?)] {
            let server = FakeOpenCodeServer(running: false)
            let store = makeStore(persistence: restoring(.opencode, projects))
            store.openCodeServerFactory = { _ in server }
            XCTAssertTrue(store.restore(directoryExists: { _ in true }))
            await store.codexRestoreTask?.value
            XCTAssertEqual(server.packs.first, expected, "\(projects)")
        }
    }

    // MARK: grok and agy

    private func commands() -> [String] { provider.configs.compactMap(\.initialInput) }

    func testOnlyAGuidedGrokTabIsStartedWithTheGuide() async throws {
        let store = makeStore()
        let guide = pack.appendingPathComponent("context/guided-start.md").path
        _ = try await store.createSession(agent: .grok, in: project("guided")).get()
        _ = try await store.createSession(agent: .grok, in: project("plain")).get()
        XCTAssertEqual(commands().map { $0.contains(guide) }, [true, false], "\(commands())")
    }

    func testAGrokWorkerIsStartedWithTheWorkersOrientation() async throws {
        let store = makeStore()
        _ = try await store.createSession(agent: .grok, in: project("guided"), swarmAgent: true).get()
        let command = try XCTUnwrap(commands().first), worker = pack.appendingPathComponent("context/guided-worker.md")
        XCTAssertTrue(command.contains(worker.path), command)
        XCTAssertFalse(command.contains("guided-start.md"), command)
        XCTAssertFalse(command.contains("SKILL.md"), command)
        assertIsForAWorker(try String(contentsOf: worker, encoding: .utf8))
    }

    /// The skills a person deleted from the account's home stay deleted, so a later guided tab is told
    /// where to read them instead.
    func testAGuidedGrokTabIsToldWhereTheSkillsAre() async throws {
        let store = makeStore()
        _ = try await store.createSession(agent: .grok, in: project("guided")).get()
        let command = try XCTUnwrap(commands().first)
        XCTAssertTrue(command.contains(GuidePluginLocation.skillFile("NAME", in: pack).path), command)
        for skill in CodexBundledSkill.guideSet {
            XCTAssertTrue(command.contains("`\(skill.name)`"), command)
            XCTAssertTrue(FileManager.default.fileExists(atPath: GuidePluginLocation.skillFile(skill.name, in: pack).path))
        }
    }

    /// What the store's copy puts in each home: one whole folder per guide skill, the same bytes the pack
    /// ships. A skill the orientation names and a home lacks is one its agent cannot run.
    func testEveryGuideSkillReachesTheHomesOfCodexGrokAndAgy() async throws {
        let bundle = Bundle(for: Self.self), names = ["new-project", "guide-start", "guide-explain"]
        XCTAssertEqual(CodexBundledSkill.guideSet.map(\.name), names)
        let codex = temp.appendingPathComponent("codex home"), grok = temp.appendingPathComponent("grok home")
        let agy = temp.appendingPathComponent("agy home")
        let installed = await CodexBundledSkill.installOffMainActor(
            skills: CodexBundledSkill.guideSet, codexHome: codex, bundle: bundle, debugBuild: false)
        XCTAssertTrue(installed)
        for (agent, home) in [(AgentID.grok, grok), (.gemini, agy)] {
            let copied = await AgentOrientation.installGuideSkills(agent: agent, home: home, bundle: bundle, debugBuild: false)
            XCTAssertTrue(copied, "\(agent)")
        }
        for folder in [codex.appendingPathComponent("skills"), grok.appendingPathComponent("skills"), agy.appendingPathComponent("config/skills")] {
            for name in names {
                let copy = folder.appendingPathComponent("flightdeck-\(name)/SKILL.md")
                XCTAssertEqual(try? Data(contentsOf: copy), try Data(contentsOf: GuidePluginLocation.skillFile(name, in: pack)), copy.path)
            }
        }
    }

    /// The account's home is shared by every project on it, so a developer's tab must not be what
    /// puts the skills there, and one copy a run serves them all.
    func testGuideSkillsAreCopiedOncePerAccountAndOnlyForAGuidedTab() async throws {
        for agent in [AgentID.grok, .gemini] {
            let store = makeStore(), before = copies.all.count
            _ = try await store.createSession(agent: agent, in: project("plain")).get()
            XCTAssertEqual(copies.all.count, before, "\(agent)")
            _ = try await store.createSession(agent: agent, in: project("guided")).get()
            XCTAssertEqual(copies.all.last, "\(agent.rawValue) \(agent.builtInHome.path)")
            _ = try await store.createSession(agent: agent, in: project("guided two")).get()
            XCTAssertEqual(copies.all.count, before + 1, "\(agent)")
        }
    }

    /// A copy that failed or timed out, on a home whose volume was slow to wake say, must not leave
    /// the account without the skills until the app restarts.
    func testAFailedCopyIsTriedAgainAndASuccessIsNot() async throws {
        final class Volume: @unchecked Sendable {
            private let lock = NSLock()
            private var ready = false, results: [Bool] = []
            var all: [Bool] { lock.withLock { results } }
            func mount() { lock.withLock { ready = true } }
            func copy() -> Bool { lock.withLock { results.append(ready); return ready } }
        }
        let volume = Volume(), store = makeStore()
        store.installHomeGuideSkills = { _, _ in volume.copy() }
        _ = try await store.createSession(agent: .grok, in: project("guided")).get()
        XCTAssertEqual(volume.all.first, false)

        volume.mount()
        _ = try await store.createSession(agent: .grok, in: project("guided two")).get()
        for _ in 0..<500 where volume.all.last != true { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(volume.all.filter { $0 }.count, 1, "\(volume.all)")
        _ = try await store.createSession(agent: .grok, in: project("guided")).get()
        XCTAssertEqual(volume.all.filter { $0 }.count, 1, "\(volume.all)")
    }

    /// A project can become guided after its tab was made. The resumed tab is told to run
    /// a guide skill, so the skill has to be there.
    func testARestoredGuidedGrokTabGetsTheSkillsAndTheGuide() async throws {
        let store = makeStore(persistence: restoring(.grok, ["plain", "guided"]))
        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        for _ in 0..<500 where copies.all.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(copies.all, ["grok \(AgentID.grok.builtInHome.path)"])
        XCTAssertEqual(commands().map { $0.contains("guided-start.md") }, [false, true])
    }
}
