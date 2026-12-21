import IntakeKit
import XCTest
@testable import FlightDeck

/// Where a lane tab's agent starts again, and that it finds its conversation there. An agent may have
/// gone anywhere since (`cd`), and the tab follows it, so the folder it was last in says nothing about
/// where it belongs.
@MainActor
final class LaneTabStartTests: XCTestCase {
    private final class RecordingProvider: SurfaceProvider {
        var configs: [Ghostty.SurfaceConfiguration] = []
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? { configs.append(config); return nil }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }

    private final class Memory: SessionPersisting {
        var stored: SessionSnapshot?
        func load() -> SessionSnapshot? { stored }
        func save(_ snapshot: SessionSnapshot) { stored = snapshot }
    }

    private final class Reporter: AgentLaunchFailureReporting {
        var errors: [AgentLaunchError] = []
        func report(_ error: AgentLaunchError) { errors.append(error) }
    }

    private struct Display: DisplayInspecting { var isDrawable = true }

    private var root: URL!
    private let provider = RecordingProvider()
    private let reporter = Reporter()
    private let memory = Memory()
    private var main: String { root.path + "/app" }
    private var lane: LaneRef { LaneRef(branch: "fc/a-1a2b3c4d", worktree: main + ".fc/a-1a2b3c4d", index: 1) }
    private var projects: URL { root.appendingPathComponent("projects", isDirectory: true) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("lane-start-\(UUID().uuidString)", isDirectory: true)
        for folder in [main, lane.worktree + "/sub", main + ".fc/a-1a2b3c4d-more", projects.path] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try FileManager.default.createSymbolicLink(atPath: lane.worktree + "/way-out", withDestinationPath: main)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func store(_ entries: [SessionSnapshot.Entry] = [], preferences: PreferencesStore? = nil) -> SessionStore {
        memory.stored = SessionSnapshot(sessions: entries, selectedSessionID: nil, sessionCounter: entries.count)
        let store = SessionStore(provider: provider, persistence: memory, preferences: preferences)
        store.display = Display()
        store.launchFailureReporter = reporter
        store.transcriptsRootOverride = projects
        store.statusRootOverride = root.appendingPathComponent("status")
        store.hookEventDirectoryOverride = root.appendingPathComponent("hooks")
        store.codexIndexURLOverride = root.appendingPathComponent("session_index.jsonl")
        store.titleResolver = { _, _, done in done(nil) }
        return store
    }

    private func entry(_ agent: AgentID = .claude, at folder: String, account: UUID? = nil) -> SessionSnapshot.Entry {
        .init(id: UUID(), title: "a", workingDirectory: main, transcriptDirectory: folder, agent: agent, accountID: account,
              swarmAgent: true, lane: lane)
    }

    private func transcript(_ id: UUID, in folder: String) -> URL {
        ClaudeSession.transcriptURL(sessionID: id, workingDirectory: folder, projectsRoot: projects)
    }

    private func write(_ text: String, _ id: UUID, in folder: String) throws {
        let url = transcript(id, in: folder)
        let beside = url.deletingPathExtension().appendingPathComponent("subagents")
        try FileManager.default.createDirectory(at: beside, withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try text.write(to: beside.appendingPathComponent("one"), atomically: true, encoding: .utf8)
    }

    /// The conversation is where claude looks for it from the folder the tab starts in, and nowhere else.
    private func assertResumed(_ id: UUID, conversation: UUID? = nil, at folder: String, was: String, _ config: Ghostty.SurfaceConfiguration?,
                               in store: SessionStore, line: UInt = #line) {
        let conversation = conversation ?? id
        XCTAssertEqual(config?.workingDirectory, folder, line: line)
        XCTAssertEqual(store.session(for: id)?.transcriptDirectory, folder, line: line)
        XCTAssertEqual(store.session(for: id)?.workingDirectory, main, "filed under its project", line: line)
        XCTAssertTrue(config?.initialInput?.hasPrefix("claude --resume \(conversation.uuidString.lowercased())") == true,
                      config?.initialInput ?? "nothing typed", line: line)
        let here = transcript(conversation, in: folder)
        XCTAssertEqual(try? String(contentsOf: here, encoding: .utf8), "history", line: line)
        XCTAssertEqual(try? String(contentsOf: here.deletingPathExtension().appendingPathComponent("subagents/one"), encoding: .utf8),
                       "history", "its subagents' folder goes along", line: line)
        if was != folder { XCTAssertFalse(FileManager.default.fileExists(atPath: transcript(conversation, in: was).path), "one copy", line: line) }
    }

    // MARK: I1, where it starts

    func testARestoredLaneTabStartsInItsWorktreeWhereverItsAgentWent() throws {
        let folders: [(was: String, starts: String)] = [
            (main, lane.worktree),
            (lane.worktree, lane.worktree),
            (lane.worktree + "/sub", lane.worktree + "/sub"),
            (lane.worktree + "/gone", lane.worktree),
            (lane.worktree + "/../../app", lane.worktree),
            (lane.worktree + "/way-out", lane.worktree),
            (main + ".fc/a-1a2b3c4d-more", lane.worktree),
        ]
        let entries = folders.map { entry(at: $0.was) }
        for (tab, folder) in zip(entries, folders) { try write("history", tab.id, in: folder.was) }
        let store = store(entries)
        XCTAssertTrue(store.restore())
        XCTAssertEqual(provider.configs.count, folders.count)
        for (index, folder) in folders.enumerated() {
            assertResumed(entries[index].id, at: folder.starts, was: folder.was, provider.configs[index], in: store)
        }
        XCTAssertEqual(reporter.errors, [])
    }

    /// The conversations of current claudes stay in the folder they began in, whatever `cd` did since.
    /// What is in the right place is never replaced.
    func testATranscriptInTheWorktreesPlaceIsLeftAlone() throws {
        let tab = entry(at: main)
        try write("history", tab.id, in: lane.worktree)
        try write("another", tab.id, in: main)
        let store = store([tab])
        XCTAssertTrue(store.restore())
        XCTAssertEqual(try String(contentsOf: transcript(tab.id, in: lane.worktree), encoding: .utf8), "history")
        XCTAssertEqual(try String(contentsOf: transcript(tab.id, in: main), encoding: .utf8), "another", "and nothing is deleted")
        XCTAssertEqual(provider.configs.map(\.workingDirectory), [lane.worktree])
    }

    /// claude would start an empty conversation under the same id, and nobody would be told.
    func testATranscriptThatCannotBeMovedStopsTheStart() throws {
        let tab = entry(at: main)
        try write("history", tab.id, in: main)
        let blocked = transcript(tab.id, in: lane.worktree).deletingLastPathComponent()
        try Data().write(to: blocked)
        let store = store([tab])
        XCTAssertTrue(store.restore())
        XCTAssertEqual(provider.configs.count, 0)
        XCTAssertEqual(store.notStarted[tab.id], "its conversation could not be moved to its worktree")
        XCTAssertEqual(reporter.errors.count, 1)
        XCTAssertEqual(try String(contentsOf: transcript(tab.id, in: main), encoding: .utf8), "history")

        try FileManager.default.removeItem(at: blocked)
        _ = store.respawnSurface(for: tab.id)
        assertResumed(tab.id, at: lane.worktree, was: main, provider.configs.last, in: store)
        XCTAssertNil(store.notStarted[tab.id])
    }

    func testALaneTabWithNoConversationYetStarts() {
        let store = store([entry(at: main)])
        XCTAssertTrue(store.restore())
        XCTAssertEqual(provider.configs.map(\.workingDirectory), [lane.worktree])
        XCTAssertEqual(reporter.errors, [])
    }

    /// A tab that runs, with its agent gone to main: claude's registry says so, and the tab follows.
    private func wandered(_ store: SessionStore, conversation: UUID? = nil) async throws -> UUID {
        let id = try await store.createSession(agent: .claude, in: main, selecting: false, swarmAgent: true, lane: lane).get()
        // No such process: a reopen ends the ones that still have the conversation.
        let pid: pid_t = 99_999_999
        func row(_ conversation: UUID, _ folder: String) -> ClaudeStatusFile.Entry {
            .init(pid: pid, sessionID: conversation, activity: .idle, waitingFor: nil, startedAt: 1, cwd: folder, procStart: "now")
        }
        store.applyRegistry([pid: row(id, lane.worktree)])
        store.applyRegistry([pid: row(conversation ?? id, main)])
        XCTAssertEqual(store.session(for: id)?.transcriptDirectory, main, "precondition")
        XCTAssertEqual(store.session(for: id)?.pinnedConversationID, conversation ?? id, "precondition")
        try write("history", conversation ?? id, in: main)
        return id
    }

    func testAReopenedLaneTabStartsInItsWorktree() async throws {
        let store = store()
        let id = try await wandered(store)
        store.closeSession(id)
        store.applyRegistry([:])
        store.reopenLastClosed()
        await store.settleTeardownsForTesting()
        assertResumed(id, at: lane.worktree, was: main, provider.configs.last, in: store)
    }

    func testRestartTerminalStartsALaneTabInItsWorktree() async throws {
        let store = store()
        let id = try await wandered(store)
        _ = store.respawnSurface(for: id)
        assertResumed(id, at: lane.worktree, was: main, provider.configs.last, in: store)
    }

    /// `/branch` in claude: the same tab, another conversation.
    func testAForkInALaneStartsAgainInItsWorktree() async throws {
        let store = store(), fork = UUID()
        let id = try await wandered(store, conversation: fork)
        _ = store.respawnSurface(for: id)
        assertResumed(id, conversation: fork, at: lane.worktree, was: main, provider.configs.last, in: store)
    }

    // MARK: I2, Restart Terminal is a reopen

    private func login(_ email: String, at home: URL) throws {
        try Data(FakeLogins.claudeJSON(email: email).utf8).write(to: home.appendingPathComponent(".claude.json"))
    }

    func testALaneTabOnAnotherLoginIsNotResumedByRestartTerminal() throws {
        let home = root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try login("a@x.com", at: home)
        let identity = AccountIdentity(email: "a@x.com")
        let account = AgentAccount(agent: .claude, displayName: "Work", home: home, cachedIdentity: identity, pinnedIdentity: identity)
        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.accounts = [account]
        let tab = entry(at: main, account: account.id), orphan = entry(at: main, account: UUID())
        try write("history", tab.id, in: main)
        let store = store([tab, orphan], preferences: preferences)
        store.laneWorktreeExists = { _ in false }
        XCTAssertTrue(store.restore(directoryExists: { $0 == self.main }))
        XCTAssertEqual(provider.configs.count, 0)

        store.laneWorktreeExists = { FileManager.default.fileExists(atPath: $0) }
        try login("b@y.com", at: home)
        _ = store.respawnSurface(for: tab.id)
        XCTAssertEqual(provider.configs.last?.initialInput, "", "nothing runs as somebody else")
        XCTAssertEqual(provider.configs.last?.workingDirectory, lane.worktree)
        XCTAssertEqual(store.accountGuardRequest?.context, .resumeRefused)
        XCTAssertTrue(FileManager.default.fileExists(atPath: transcript(tab.id, in: main).path), "nothing is moved for it either")

        _ = store.respawnSurface(for: orphan.id)
        XCTAssertEqual(provider.configs.count, 2)
        XCTAssertEqual(provider.configs.last?.initialInput, "", "its login is deleted")
    }

    /// The server is started and the thread settled before anything is typed, and a thread with no
    /// rollout is not resumed by name.
    func testRestartTerminalSettlesACodexLaneTab() async throws {
        for hasRollout in [true, false] {
            var tab = entry(.codex, at: lane.worktree)
            let thread = UUID()
            tab.pinnedConversationID = thread
            tab.transcriptPath = "/r/x.jsonl"
            let store = store([tab])
            let transport = CodexResumeTests.ScriptedTransport(), typed = SpyInjector()
            store.injectorOverride = typed
            store.overrideAdapter(CodexAdapter(rpc: CodexRPC(transport: transport), rolloutExists: { _ in hasRollout }),
                                  for: .codex, account: nil)
            store.laneWorktreeExists = { _ in false }
            XCTAssertTrue(store.restore(directoryExists: { $0 == self.main }))
            XCTAssertEqual(transport.methods, [])

            store.laneWorktreeExists = { FileManager.default.fileExists(atPath: $0) }
            _ = store.respawnSurface(for: tab.id)
            XCTAssertEqual(provider.configs.last?.initialInput, "", "not before its thread is known")
            await store.codexRestoreTask?.value
            XCTAssertEqual(store.codexServerRequestsForTesting, 1)
            XCTAssertTrue(transport.methods.contains("thread/read"), "\(transport.methods)")
            XCTAssertEqual(typed.events.first, .text(hasRollout ? "codex resume \(thread.uuidString.lowercased())" : "codex"))
        }
    }

    // MARK: A lane that the saved tabs do not name

    /// An older build was installed for a while: it saved the tabs without their lanes. Started in the main
    /// checkout, the agent would work among those of main.
    func testALostLaneComesBackFromTheSwarm() throws {
        var kept = entry(at: main), removed = entry(at: main), own = entry(at: main)
        kept.lane = nil; removed.lane = nil
        own.swarmAgent = nil; own.lane = nil
        for tab in [kept, removed, own] { try write("history", tab.id, in: main) }
        func swarm(_ session: UUID, made: Bool?) -> SwarmRecord {
            var record = SwarmRecord(id: UUID(), project: main, cap: 1, poolCaps: [:], filter: .intake(id: UUID(), tasks: ["t"]), state: .stopped,
                                     agents: [SwarmAgentRecord(session: session, agentName: "BlueLake", block: SwarmFixtures.block(), lease: nil,
                                                               task: "t", state: .done, stateSince: Date())], createdAt: Date())
            record.lane = .branch(name: lane.branch, worktree: lane.worktree)
            record.laneMade = made
            return record
        }
        let store = store([kept, removed, own])
        SwarmStore(root: store.resolvedSwarmsRoot).save([swarm(kept.id, made: nil), swarm(removed.id, made: false)])
        defer { try? FileManager.default.removeItem(at: store.resolvedSwarmsRoot) }
        XCTAssertTrue(store.restore())
        XCTAssertEqual([kept, removed, own].map { store.session(for: $0.id)?.lane }, [lane, nil, nil])
        XCTAssertEqual(provider.configs.map(\.workingDirectory), [lane.worktree, main, main])
    }

    // MARK: M4, from search

    func testAConversationOfALiveLaneOpensInTheLane() throws {
        let conversation = UUID()
        try write("history", conversation, in: lane.worktree)
        let store = store()
        var asked: [String] = []
        func open() -> UUID? {
            store.openConversation(.resume(conversationID: conversation.uuidString, projectPath: main, title: "t", agent: .claude,
                                           workingDirectory: lane.worktree, transcriptPath: transcript(conversation, in: lane.worktree).path))
        }
        let plain = try XCTUnwrap(open())
        XCTAssertNil(store.session(for: plain)?.lane, "nobody knows the live lanes yet")
        store.closeSession(plain)

        store.liveLane = { [lane] in asked.append($1); XCTAssertEqual($0, conversation); return lane }
        let opened = try XCTUnwrap(open())
        XCTAssertEqual(asked, [lane.worktree])
        XCTAssertEqual(store.session(for: opened)?.lane, lane)
        XCTAssertEqual(store.session(for: opened)?.transcriptDirectory, lane.worktree)
    }
}
