import IntakeKit
import XCTest
@testable import FlightDeck

/// What a codex tab in a lane may write outside its checkout: the main checkout's task store, and
/// nothing else. Codex's workspace-write sandbox stops at the checkout, so without it the agent could
/// not claim its task.
@MainActor
final class CodexLaneAccessTests: XCTestCase {
    private var root: URL!
    private var project: String { root.path + "/my app" }
    private var lane: LaneRef { LaneRef(branch: "fc/a-1a2b3c4d", worktree: project + ".fc/a-1a2b3c4d", index: 1) }
    private var tasks: String { project + "/.beads" }

    override func setUpWithError() throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("codex-lane-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary.appendingPathComponent("home"), withIntermediateDirectories: true)
        let real = try XCTUnwrap(realpath(temporary.path, nil))
        defer { free(real) }
        root = URL(fileURLWithPath: String(cString: real), isDirectory: true)
        // As git lays out a worktree, so that its git folders could be found.
        let own = project + "/.git/worktrees/a-1a2b3c4d"
        for folder in [tasks, own, project + "/.git/objects", project + "/.git/refs/heads/fc", project + "/.codex", lane.worktree + "/.codex"] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try "gitdir: \(own)\n".write(toFile: lane.worktree + "/.git", atomically: true, encoding: .utf8)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func session(inALane: Bool = true, project: String? = nil) -> Session {
        var session = Session(title: "t", workingDirectory: project ?? self.project,
                              transcriptDirectory: inALane ? lane.worktree : nil, agent: .codex)
        session.lane = inALane ? lane : nil
        return session
    }

    private struct Writable { var roots: [String]; var profile: [String: String]?; var command: String }

    private func writable(_ options: CodexThreadOptions, _ session: Session, config: String = "", grant: Bool = false) throws -> Writable {
        var adapter = CodexAdapter(rpc: CodexRPC(transport: Silent()))
        adapter.sharedSocketPath = "/tmp/codex.sock"
        if grant {
            adapter.controlSocket = URL(fileURLWithPath: "/s/control.sock")
            adapter.controlAccessSupported = true
        }
        let home = root.appendingPathComponent("home")
        try config.write(to: home.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        adapter.configDirectory = home
        let params = adapter.sessionParams(.codex(options), for: session)["config"] as? [String: Any]
        let profile = (params?["permissions"] as? [String: Any])?["flightdeck"] as? [String: Any]
        adapter.sharedSocketPath = nil
        return Writable(roots: (params?["sandbox_workspace_write"] as? [String: Any])?["writable_roots"] as? [String] ?? [],
                        profile: profile?["filesystem"] as? [String: String],
                        command: adapter.launchCommand(adapter.binding(for: session), session, .codex(options)))
    }

    private func assertNothing(_ options: CodexThreadOptions, _ session: Session, config: String = "", _ message: String,
                               line: UInt = #line) throws {
        for grant in [true, false] {
            let tab = try writable(options, session, config: config, grant: grant)
            XCTAssertEqual(tab.roots, [], message, line: line)
            XCTAssertNil(tab.profile, message, line: line)
            XCTAssertFalse(tab.command.contains(".beads"), message, line: line)
        }
    }

    /// A commit needs folders of the main checkout's git folder, and codex protects one of them on
    /// purpose. So codex asks before it commits, in a lane as on main.
    func testALaneTabMayWriteTheTaskStoreAndNoGitFolder() throws {
        let mine = try writable(CodexThreadOptions(sandbox: "workspace-write", addDirs: ["/mine"]), session())
        XCTAssertEqual(mine.roots, ["/mine", tasks])
        XCTAssertTrue(mine.command.contains("sandbox_workspace_write.writable_roots=[\"/mine\",\"\(tasks)\"]"), mine.command)
        XCTAssertEqual(try writable(CodexThreadOptions(), session()).roots, [tasks])
    }

    /// The grant for Flight Deck's socket is a permission profile, and codex then ignores `writable_roots`.
    func testTheControlGrantCarriesTheTaskStoreToo() throws {
        let granted = try writable(CodexThreadOptions(), session(), grant: true)
        XCTAssertEqual(granted.profile, [tasks: "write"])
        XCTAssertTrue(granted.command.contains("permissions.flightdeck.filesystem={\"\(tasks)\"=\"write\"}"), granted.command)
        XCTAssertNil(try writable(CodexThreadOptions(addDirs: ["/mine"]), session(inALane: false), grant: true).profile)
    }

    /// Codex refuses to run any command at all when a writable folder's path goes through a link.
    func testALinkedProjectIsNamedByItsRealPath() throws {
        let link = root.path + "/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: project)
        XCTAssertEqual(try writable(CodexThreadOptions(), session(project: link)).roots, [tasks])
    }

    /// An agent in the main checkout can make that link, and would so make any folder writable.
    func testALinkedTaskStoreIsNotWritable() throws {
        for target in [root.path + "/home", project + "/.git", "../my app/.git"] {
            try FileManager.default.removeItem(atPath: tasks)
            try FileManager.default.createSymbolicLink(atPath: tasks, withDestinationPath: target)
            try assertNothing(CodexThreadOptions(), session(), target)
            try assertNothing(CodexThreadOptions(sandbox: "workspace-write"), session(), target)
        }
        try FileManager.default.removeItem(atPath: tasks)
        try assertNothing(CodexThreadOptions(), session(), "no task store")
    }

    func testATabThatIsNoLaneGetsNothing() throws {
        for sandbox in [nil, "workspace-write"] {
            try assertNothing(CodexThreadOptions(sandbox: sandbox), session(inALane: false), sandbox ?? "none")
        }
    }

    /// Set here or in the account's own config.toml, the choice stands.
    func testAReadOnlyOrAFullAccessSettingIsLeftAlone() throws {
        for sandbox in ["read-only", "danger-full-access"] {
            try assertNothing(CodexThreadOptions(sandbox: sandbox), session(), sandbox)
            try assertNothing(CodexThreadOptions(), session(), config: "model = \"m\"\nsandbox_mode = \"\(sandbox)\" # mine\n", sandbox)
        }
        try assertNothing(CodexThreadOptions(), session(), config: "default_permissions = \":read-only\"\n", "a permission profile")
        try assertNothing(CodexThreadOptions(), session(), config: "profile = \"careful\"\n[profiles.careful]\nsandbox_mode = \"read-only\"\n",
                          "a profile may choose one")
        let allowed = try writable(CodexThreadOptions(), session(),
                                   config: "sandbox_mode = \"workspace-write\"\n[a]\nsandbox_mode = \"read-only\"\n")
        XCTAssertEqual(allowed.roots, [tasks])
    }

    /// The project's own config counts too, in the main checkout and as the lane has it.
    func testAChoiceInTheProjectsOwnConfigIsLeftAlone() throws {
        for folder in [project, lane.worktree] {
            let file = URL(fileURLWithPath: folder + "/.codex/config.toml")
            try "sandbox_mode = \"read-only\"\n".write(to: file, atomically: true, encoding: .utf8)
            try assertNothing(CodexThreadOptions(), session(), folder)
            XCTAssertEqual(try writable(CodexThreadOptions(sandbox: "workspace-write"), session()).roots, [tasks],
                           "what the user chose in Flight Deck wins over it, as it does for codex")
            try "model = \"m\"\n".write(to: file, atomically: true, encoding: .utf8)
            XCTAssertEqual(try writable(CodexThreadOptions(), session()).roots, [tasks])
        }
    }

    private final class Silent: CodexTransport {
        var onLine: ((String) -> Void)?
        func send(_ line: String) {}
    }
}
