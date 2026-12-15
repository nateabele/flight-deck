import IntakeKit
import XCTest
@testable import FlightDeck

@MainActor
final class ControlLaunchEnvironmentTests: XCTestCase {
    private final class MemoryPersistence: PreferencesPersisting {
        var stored: Preferences?
        func load() -> Preferences? { stored }
        func save(_ preferences: Preferences) { stored = preferences }
    }

    /// A store with a live `PreferencesStore`, built the way `FleetTestHarness` builds one's
    /// preferences: `SessionStore.preferences` is a `let` handed in at init, so a bare store has
    /// no Shell pane at all and the override below would silently test nothing.
    private func makeStore() -> SessionStore {
        SessionStore(
            provider: nil, persistence: nil,
            preferences: PreferencesStore(persistence: MemoryPersistence())
        )
    }

    func testALaunchedTabCarriesItsControlIdentityAndTheShellPaneCannotOverrideIt() {
        let store = makeStore()
        let secret = Data(repeating: 3, count: 32)
        store.controlSocket = URL(fileURLWithPath: "/s/control.sock")
        store.controlSecret = secret
        let session = store.newSession(in: URL(fileURLWithPath: "/w/alpha"))
        // A hand-typed value in the Shell pane must not repoint a tab at another app instance.
        store.preferences?.preferences.shell.environment["FLIGHT_DECK_CONTROL_SOCKET"] = "/elsewhere"
        let env = store.launchEnvironment(for: session, adapter: ClaudeAdapter(), orphaned: false)
        XCTAssertEqual(env["FLIGHT_DECK_SESSION_ID"], session.id.uuidString)
        XCTAssertEqual(env["FLIGHT_DECK_CONTROL_SOCKET"], "/s/control.sock")
        XCTAssertEqual(ControlEnvironment.session(forToken: env["FLIGHT_DECK_CALLER"] ?? "", secret: secret),
                       session.id)
    }

    func testNoControlVariablesWhenTheSocketIsOff() {
        let store = makeStore()
        let session = store.newSession(in: URL(fileURLWithPath: "/w/alpha"))
        let env = store.launchEnvironment(for: session, adapter: ClaudeAdapter(), orphaned: false)
        XCTAssertNil(env["FLIGHT_DECK_CONTROL_SOCKET"])
    }

    /// The status-line wrapper draws the user's own status line from this variable; without it
    /// every claude tab's status line goes blank. A project's settings outrank the account's, so
    /// this pins the variable without depending on the developer's own ~/.claude.
    func testAClaudeTabCarriesTheUsersStatusLineCommand() throws {
        let project = FileManager.default.temporaryDirectory.appendingPathComponent("fd-sl-\(UUID().uuidString)")
        let settings = project.appendingPathComponent(".claude/settings.local.json")
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: project) }
        try Data(#"{"statusLine":{"type":"command","command":"printf project-line"}}"#.utf8).write(to: settings)
        let store = makeStore()
        let session = store.newSession(in: project)
        // A value typed into the Shell pane must not outlive the user's real settings.
        store.preferences?.preferences.shell.environment[ClaudeStatusLine.userCommandVariable] = "stale"
        let env = store.launchEnvironment(for: session, adapter: ClaudeAdapter(), orphaned: false)
        XCTAssertEqual(env[ClaudeStatusLine.userCommandVariable], "printf project-line")
    }

    /// The marker makes the commit check fail closed, so it must be in a swarm's tabs, whatever
    /// relaunches them, and nowhere else.
    func testOnlyASwarmTabIsMarked() async throws {
        final class Memory: SessionPersisting {
            var stored: SessionSnapshot?
            func load() -> SessionSnapshot? { stored }
            func save(_ snapshot: SessionSnapshot) { stored = snapshot }
        }
        let project = FileManager.default.temporaryDirectory.appendingPathComponent("fd-swarm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: project) }
        let saved = Memory(), preferences = PreferencesStore(persistence: MemoryPersistence())
        // Preferences' own account, not nil: an override nothing finds would start the real codex.
        let account = try XCTUnwrap(preferences.account(for: .codex, project: project.path)?.id)
        // Typed into the Shell pane, it would mark every tab.
        preferences.preferences.shell.environment["FLIGHT_DECK_SWARM"] = "1"
        func store() -> SessionStore {
            let store = SessionStore(provider: nil, persistence: saved, preferences: preferences)
            store.transcriptsRootOverride = project
            store.codexIndexURLOverride = project.appendingPathComponent("session_index.jsonl")
            var codex = CodexAdapter(rpc: CodexRPC(transport: OneThread()), rolloutExists: { _ in true })
            codex.sharedSocketPath = "/tmp/codex.sock"
            for key in [account, nil] { store.overrideAdapter(codex, for: .codex, account: key) }
            return store
        }
        func marker(_ id: UUID, in store: SessionStore) throws -> String? {
            let session = try XCTUnwrap(store.session(for: id))
            return store.launchEnvironment(for: session, adapter: ClaudeAdapter(), orphaned: false)["FLIGHT_DECK_SWARM"]
        }
        let first = store()
        let claude = try await first.createSession(agent: .claude, in: project.path, selecting: false, swarmAgent: true).get()
        let codex = try await first.createSession(agent: .codex, in: project.path, selecting: false, swarmAgent: true).get()
        preferences.setProjectSettings(project.path, ProjectSettings(flywheelEnabled: true))
        let agent = await StoreSwarmSpawner.live(store: first).createAgent(
            task: TaskRef(id: "fx-1", project: project), block: SwarmFixtures.block(model: "opus", agent: .claude), lease: nil)
        let spawned = try agent.get().id
        preferences.setProjectSettings(project.path, ProjectSettings())
        let mine = try await first.createSession(agent: .claude, in: project.path, selecting: false).get()
        let hand = first.newSession(in: project).id
        for id in [claude, codex, spawned] { XCTAssertEqual(try marker(id, in: first), "1") }
        for id in [mine, hand] { XCTAssertNil(try marker(id, in: first)) }

        let second = store()
        XCTAssertTrue(second.restore())
        for id in [claude, codex, spawned] { XCTAssertEqual(try marker(id, in: second), "1", "after a relaunch") }
        for id in [mine, hand] { XCTAssertNil(try marker(id, in: second)) }
        XCTAssertEqual(saved.stored?.sessions.map(\.swarmAgent), [true, true, true, nil, nil], "written only where it is true")

        second.closeSession(claude)
        second.reopenLastClosed()
        XCTAssertEqual(try marker(claude, in: second), "1", "after a reopen")
    }

    /// A lane's tab has the main checkout's task store and the lane's number, whatever relaunches it.
    func testALaneTabUsesTheMainTaskStore() async throws {
        final class Memory: SessionPersisting {
            var stored: SessionSnapshot?
            func load() -> SessionSnapshot? { stored }
            func save(_ snapshot: SessionSnapshot) { stored = snapshot }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fd-lane-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("app", isDirectory: true)
        let lane = LaneRef(branch: "fc/a-1a2b3c4d", worktree: root.path + "/app.fc/a-1a2b3c4d", index: 2)
        for path in [project.path + "/.beads", lane.worktree] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        let saved = Memory(), preferences = PreferencesStore(persistence: MemoryPersistence())
        let account = try XCTUnwrap(preferences.account(for: .codex, project: project.path)?.id)
        preferences.preferences.shell.environment["FLIGHT_DECK_LANE_INDEX"] = "9"
        let transport = OneThread()
        func store() -> SessionStore {
            let store = SessionStore(provider: nil, persistence: saved, preferences: preferences)
            store.transcriptsRootOverride = root
            store.codexIndexURLOverride = root.appendingPathComponent("session_index.jsonl")
            var codex = CodexAdapter(rpc: CodexRPC(transport: transport), rolloutExists: { _ in true })
            codex.sharedSocketPath = "/tmp/codex.sock"
            for key in [account, nil] { store.overrideAdapter(codex, for: .codex, account: key) }
            return store
        }
        func check(_ id: UUID, in store: SessionStore, _ when: String, line: UInt = #line) throws {
            let session = try XCTUnwrap(store.session(for: id))
            let env = store.launchEnvironment(for: session, adapter: ClaudeAdapter(), orphaned: false)
            XCTAssertEqual(env["BEADS_DB"], project.path + "/.beads/beads.db", when, line: line)
            XCTAssertEqual(env["FLIGHT_DECK_LANE_INDEX"], "2", when, line: line)
            XCTAssertEqual(session.lane, lane, when, line: line)
            XCTAssertEqual(session.transcriptDirectory, lane.worktree, when, line: line)
        }
        let first = store()
        let ids = [try await first.createSession(agent: .claude, in: project.path, selecting: false, swarmAgent: true, lane: lane).get(),
                   try await first.createSession(agent: .codex, in: project.path, selecting: false, swarmAgent: true, lane: lane).get()]
        XCTAssertEqual(transport.starts.map { $0["cwd"] as? String }, [lane.worktree])
        let fresh = try XCTUnwrap(first.session(for: ids[0]))
        XCTAssertNil(first.launchEnvironment(for: fresh, adapter: ClaudeAdapter(), orphaned: false)["BEADS_DB"],
                     "br makes its store in the project; a name for a file that is not there would be in the way")
        try Data().write(to: project.appendingPathComponent(".beads/beads.db"))
        for id in ids { try check(id, in: first, "at birth") }
        let main = try await first.createSession(agent: .claude, in: project.path, selecting: false, swarmAgent: true).get()

        let second = store()
        XCTAssertTrue(second.restore())
        for id in ids { try check(id, in: second, "after a relaunch") }
        let mainEnv = second.launchEnvironment(for: try XCTUnwrap(second.session(for: main)), adapter: ClaudeAdapter(), orphaned: false)
        XCTAssertNil(mainEnv["BEADS_DB"])
        XCTAssertNil(mainEnv["FLIGHT_DECK_LANE_INDEX"], "typed into the Shell pane, it would mark every tab")
        XCTAssertEqual(saved.stored?.sessions.map(\.lane), [lane, lane, nil])

        second.closeSession(ids[0])
        second.reopenLastClosed()
        try check(ids[0], in: second, "after a reopen")
    }

    private final class OneThread: CodexTransport {
        var onLine: ((String) -> Void)?
        private(set) var starts: [[String: Any]] = []
        func send(_ line: String) {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any], let id = object["id"] as? Int else { return }
            if object["method"] as? String == "thread/start", let params = object["params"] as? [String: Any] { starts.append(params) }
            let thread = object["method"] as? String == "thread/start" ? #""thread":{"id":"\#(UUID().uuidString)","path":"/r/t.jsonl"}"# : ""
            onLine?(#"{"id":\#(id),"result":{\#(thread)}}"#)
        }
    }
}
