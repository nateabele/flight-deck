import FleetKit
import GuideKit
import XCTest
@testable import FlightDeck

/// How a new guided conversation starts: claude opens with `/fd:new-project`, once, and nobody else's command
/// line has a character more than before.
@MainActor
final class GuideOpeningTests: XCTestCase {
    private final class RecordingProvider: SurfaceProvider {
        var configs: [Ghostty.SurfaceConfiguration] = []
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? { configs.append(config); return nil }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }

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

    private final class Saved: SessionPersisting {
        var stored: SessionSnapshot?
        func load() -> SessionSnapshot? { stored }
        func save(_ snapshot: SessionSnapshot) { stored = snapshot }
    }

    private let provider = RecordingProvider(), saved = Saved()
    private let preferences = PreferencesStore(persistence: nil)
    private var temp: URL!
    private var shop: URL { temp.appendingPathComponent("shop", isDirectory: true) }

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("opening \(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        for name in ["shop", "home"] { try FileManager.default.createDirectory(at: temp.appendingPathComponent(name), withIntermediateDirectories: true) }
        preferences.guideMode = .guided
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: temp) }

    private func makeStore() -> SessionStore {
        let store = SessionStore(provider: provider, persistence: saved, preferences: preferences, daemonControl: NoDaemons())
        store.transcriptsRootOverride = temp.appendingPathComponent("transcripts")
        store.guideBinary = { nil }
        store.guidePack = { nil }
        store.titleResolver = { _, _, done in done(nil) }
        store.homeFolder = temp.appendingPathComponent("home")
        store.installHomeGuideSkills = { _, _ in true }
        store.injectionSettle = { $0() }
        return store
    }

    private var typed: String { provider.configs.last?.initialInput ?? "" }
    private func openings(_ text: String) -> Int { text.components(separatedBy: GuideLaunch.openingCommand).count - 1 }

    private func use(_ flags: FlagSet) { preferences.preferences.agents = [AgentSettings(id: .claude, options: .claude(flags))] }

    private func writeBrief(confirmed: Bool = false) throws {
        let project = GuideProject(root: shop)
        try FileManager.default.createDirectory(at: project.guideDirectory, withIntermediateDirectories: true)
        try Data("# Bread\n".utf8).write(to: project.briefURL)
        if confirmed { try Brief.confirm(in: project, via: "test", now: Date()) }
    }

    // MARK: Where it is

    func testANewTabOpensWithTheSkillAfterEveryFlag() throws {
        use(FlagSet(values: ["--add-dir": .list(["/one dir", "/two"])], passthrough: ["--unknown-flag"]))
        makeStore().newSession(in: shop)
        let words = try ClaudeFlagQuoting.tokenize(typed).map(\.text)
        XCTAssertEqual(Array(words.suffix(2)), ["--", GuideLaunch.openingCommand], "a list flag takes every word up to the next flag: \(typed)")
        XCTAssertTrue(words.contains("/one dir"))
        XCTAssertTrue(typed.hasPrefix("clear; claude "), "the command itself is nothing for this person to read")
        XCTAssertTrue(typed.hasSuffix("\n") && !typed.dropLast().contains("\n"), "one command, and it is run")
    }

    /// The shell that runs the line gives claude exactly these words.
    func testTheShellHandsClaudeThePrompt() throws {
        use(FlagSet(values: ["--add-dir": .list(["/one dir"])]))
        makeStore().newSession(in: shop)
        for shell in ["/bin/sh", "/bin/zsh", "/bin/bash"] {
            let process = Process(), output = Pipe()
            (process.executableURL, process.standardOutput) = (URL(fileURLWithPath: shell), output)
            process.arguments = ["-c", #"claude() { printf '%s\n' "$@"; }; "# + typed]
            process.environment = ["PATH": "/usr/bin:/bin"]
            try process.run()
            let words = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").map(String.init)
            process.waitUntilExit()
            XCTAssertEqual(Array(words.suffix(2)), ["--", "/fd:new-project"], shell)
            XCTAssertTrue(words.contains("/one dir"), shell)
        }
    }

    func testTheFirstTabOpensWithIt() throws {
        preferences.preferences.guide = nil
        let store = makeStore()
        store.seedInitialSession(homeURL: temp.appendingPathComponent("home"))
        XCTAssertEqual(openings(typed), 0, "nobody has said whether they write code")
        FirstRun.answer(.guidedExplain, in: preferences, for: store)
        XCTAssertEqual(provider.configs.count, 2)
        XCTAssertEqual(openings(typed), 1)
    }

    // MARK: What its tab is called

    private func title(_ store: SessionStore, _ id: UUID) -> String? { store.session(for: id)?.title }

    func testTheTabIsCalledNewProjectAndThenThePlansName() throws {
        let store = makeStore(), tab = store.newSession(in: shop).id
        XCTAssertEqual(title(store, tab), "New project")
        XCTAssertTrue(typed.contains("--name 'New project'"), typed)
        store.planIsNamed("Saturday Bread", in: tab)
        XCTAssertEqual(title(store, tab), "Saturday Bread")
        // claude writes the name it was started with into its transcript again and again, with a word after
        // it when another claude has that name.
        for old in ["New project", "New project-valiant-quilt"] {
            store.applyExternalTitle(tab, old)
            XCTAssertEqual(title(store, tab), "Saturday Bread", old)
        }
        store.planIsNamed("Sunday Bread", in: tab)
        XCTAssertEqual(title(store, tab), "Sunday Bread")
    }

    func testANameThePersonGaveStays() throws {
        let store = makeStore()
        for rename in [{ store.applyExternalTitle($0, "Mum's shop") }, { _ = store.rename($0, to: "Mum's shop") }] as [(UUID) -> Void] {
            let tab = store.newSession(in: shop).id
            store.planIsNamed("Saturday Bread", in: tab)
            rename(tab)
            store.planIsNamed("Sunday Bread", in: tab)
            XCTAssertEqual(title(store, tab), "Mum's shop")
        }
    }

    /// The name is still Flight Deck's own after a restart, so it goes on following the plan.
    func testARestoredTabStillFollowsThePlan() throws {
        let tab = makeStore().newSession(in: shop).id
        XCTAssertEqual(saved.stored?.sessions.first?.ownTitle, "New project")
        let store = makeStore()
        XCTAssertTrue(store.restore())
        store.applyExternalTitle(tab, "New project")
        store.planIsNamed("Saturday Bread", in: tab)
        XCTAssertEqual(title(store, tab), "Saturday Bread")
    }

    func testNoOtherTabIsNamedOrRenamed() throws {
        let store = makeStore()
        try writeBrief()
        let begun = store.newSession(in: shop).id
        preferences.guideMode = .developer
        let coder = store.newSession(in: temp.appendingPathComponent("home")).id
        for tab in [begun, coder] {
            let before = try XCTUnwrap(title(store, tab))
            XCTAssertTrue(before.hasPrefix("session "), before)
            store.planIsNamed("Saturday Bread", in: tab)
            XCTAssertEqual(title(store, tab), before)
            store.applyExternalTitle(tab, "New project")
            XCTAssertEqual(title(store, tab), "New project", "a name like any other")
        }
    }

    // MARK: Where it is not

    func testAProjectWithABriefHasItsStart() throws {
        let store = makeStore()
        for confirmed in [false, true] {
            try writeBrief(confirmed: confirmed)
            store.newSession(in: shop)
            XCTAssertEqual(openings(typed), 0)
        }
    }

    func testARestoredAReopenedAndAResumedTabGoOnWithoutIt() async throws {
        let store = makeStore(), tab = store.newSession(in: shop)
        store.newSession(in: shop)
        XCTAssertEqual(openings(provider.configs.compactMap(\.initialInput).joined()), 2)
        provider.configs = []

        let relaunched = makeStore()
        XCTAssertTrue(relaunched.restore())
        XCTAssertEqual(provider.configs.count, 2)
        relaunched.closeSession(tab.id)
        relaunched.reopenLastClosed()
        // Launched once the closed tab's process is gone.
        for _ in 0..<1000 where provider.configs.count < 3 { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(provider.configs.count, 3)
        relaunched.openConversation(.resume(conversationID: UUID().uuidString, projectPath: shop.path, title: "Old", agent: .claude,
                                            workingDirectory: shop.path, transcriptPath: ""))
        XCTAssertEqual(provider.configs.count, 4)
        for config in provider.configs {
            let input = try XCTUnwrap(config.initialInput)
            XCTAssertTrue(input.contains("--resume"), input)
            XCTAssertEqual(openings(input), 0, "not even in what runs when the resume fails: \(input)")
        }
        XCTAssertEqual(relaunched.promptQueue, [:])
    }

    /// `/branch` and `/resume` move the tab to another conversation in the same process, so no command is typed.
    /// The next launch resumes that conversation.
    func testATabThatForkedItsConversationGoesOnWithoutIt() throws {
        let store = makeStore(), tab = store.newSession(in: shop), fork = UUID()
        func row(_ conversation: UUID) -> ClaudeStatusFile.Entry {
            .init(pid: 1, sessionID: conversation, activity: .idle, waitingFor: nil, startedAt: 1, cwd: shop.path, procStart: "a")
        }
        store.applyRegistry([1: row(tab.pinnedConversationID)])
        store.applyRegistry([1: row(fork)])
        XCTAssertEqual(store.session(for: tab.id)?.pinnedConversationID, fork)
        provider.configs = []
        XCTAssertTrue(makeStore().restore())
        XCTAssertTrue(typed.contains("--resume \(fork.uuidString.lowercased())"), typed)
        XCTAssertEqual(openings(typed), 0)
    }

    func testAWorkerAndACoderGetNothing() throws {
        let store = makeStore()
        store.newSession(in: shop, swarmAgent: true)
        XCTAssertEqual(openings(typed), 0, "a worker's first message is its task")
        preferences.guideMode = .developer
        preferences.setProjectSettings(shop.path, ProjectSettings(guided: true))
        store.newSession(in: shop)
        XCTAssertTrue(typed.contains("--permission-mode"), "guided all the same")
        XCTAssertEqual(openings(typed), 0)
        preferences.guideMode = .guided
        preferences.setProjectSettings(shop.path, ProjectSettings(guided: false))
        store.newSession(in: shop)
        XCTAssertEqual(openings(typed), 0)
    }

    /// The whole line and every variable, against what the parts that know nothing of the stage give.
    func testACodersTabIsByteForByteWhatItWas() throws {
        preferences.guideMode = .developer
        let flags = FlagSet(values: ["--add-dir": .list(["/one dir"])])
        use(flags)
        let store = makeStore(), tab = store.newSession(in: shop)
        XCTAssertEqual(typed, ClaudeSession.launchCommand(sessionID: tab.id, title: tab.title, flags: flags))
        let environment = provider.configs.last?.environmentVariables ?? [:]
        XCTAssertFalse(environment.keys.contains { $0.hasPrefix("FD_GUIDE") || $0.contains("PROMPT_SUGGESTION") || $0.contains("ALTERNATE_SCREEN") }, "\(environment.keys)")
        XCTAssertEqual(store.promptQueue, [:])
    }

    // MARK: Claude's own suggestions

    /// Claude writes a guess at the next message into the empty prompt. The stage would take it for the
    /// person's own words and dim every key.
    func testClaudeMakesNoSuggestionsBesideAStage() throws {
        let store = makeStore()
        store.newSession(in: shop)
        XCTAssertEqual(provider.configs.last?.environmentVariables["CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION"], "false")
        store.newSession(in: shop, swarmAgent: true)
        XCTAssertNil(provider.configs.last?.environmentVariables["CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION"])
    }

    // MARK: Other agents

    func testAnotherAgentIsAskedInWordsOnce() async throws {
        let store = makeStore()
        let tab = store.newSession(in: shop, agent: .grok)
        XCTAssertEqual(openings(typed), 0)
        XCTAssertEqual(store.promptQueue[tab.id]?.map(\.text), [GuideLaunch.openingWords])
        XCTAssertNotNil(PromptText(GuideLaunch.openingWords))
        try writeBrief()
        XCTAssertNil(store.promptQueue[store.newSession(in: shop, agent: .grok).id])
        let relaunched = makeStore()
        XCTAssertTrue(relaunched.restore())
        XCTAssertEqual(relaunched.promptQueue, [:])
    }
}
