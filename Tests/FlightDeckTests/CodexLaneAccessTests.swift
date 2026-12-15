import IntakeKit
import XCTest
@testable import FlightDeck

/// What a codex tab in a lane may write outside its checkout. Codex's workspace-write sandbox stops
/// at the checkout, and a lane's task store and its branch are in the main one. Real git, because
/// git alone decides where a worktree's own files are.
@MainActor
final class CodexLaneAccessTests: XCTestCase {
    private var root: URL!
    private var project: String { root.path + "/my app" }
    private var lane: LaneRef { LaneRef(branch: "fc/a-1a2b3c4d", worktree: project + ".fc/a-1a2b3c4d", index: 1) }
    private var folders: [String] {
        ["/.beads", "/.git/worktrees/a-1a2b3c4d", "/.git/objects", "/.git/refs/heads/fc", "/.git/logs/refs/heads/fc"].map { project + $0 }
    }

    override func setUpWithError() throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("codex-lane-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary.appendingPathComponent("home"), withIntermediateDirectories: true)
        let real = try XCTUnwrap(realpath(temporary.path, nil))
        defer { free(real) }
        root = URL(fileURLWithPath: String(cString: real), isDirectory: true)
        try FileManager.default.createDirectory(atPath: project + "/.beads", withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main")
        try git("commit", "-q", "--allow-empty", "-m", "one")
        try git("worktree", "add", "-q", "-b", lane.branch, lane.worktree)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func git(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-c", "user.name=t", "-c", "user.email=t@t"] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: project)
        process.environment = ["HOME": root.path + "/home", "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1"]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, arguments.joined(separator: " "))
    }

    private func session(inALane: Bool = true) -> Session {
        var session = Session(title: "t", workingDirectory: project, transcriptDirectory: inALane ? lane.worktree : nil, agent: .codex)
        session.lane = inALane ? lane : nil
        return session
    }

    // MARK: Which folders

    /// Each was needed to claim a task and to commit, with `codex sandbox`, and no other was. The
    /// git folder itself would not do: codex keeps a worktree's own part of it read-only unless named.
    func testALaneMayWriteTheTaskStoreAndWhatACommitNeeds() {
        XCTAssertEqual(CodexLaneAccess.folders(for: lane, project: project), folders)
    }

    /// Codex refuses to run any command at all when a writable folder's path goes through a link.
    func testALinkedProjectIsNamedByItsRealPath() throws {
        let link = root.path + "/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: project)
        XCTAssertEqual(CodexLaneAccess.folders(for: lane, project: link), folders)
    }

    /// The worktree's `.git` file says where its own part is, and an agent may have written that file.
    func testAWorktreeOfAnotherRepositoryGetsNoGitFolder() throws {
        let file = URL(fileURLWithPath: lane.worktree + "/.git")
        for pointer in ["gitdir: \(root.path)/home", "gitdir: \(project)/.git", "gitdir: \(project)/.git/worktrees/../hooks", "nonsense"] {
            try pointer.write(to: file, atomically: true, encoding: .utf8)
            XCTAssertEqual(CodexLaneAccess.folders(for: lane, project: project), [project + "/.beads"], pointer)
        }
    }

    /// Its folder would be every branch's, main included.
    func testABranchWithNoFolderOfItsOwnGetsNoGitFolder() {
        for branch in ["main", "../fc/a", "fc/../a", "/a"] {
            var odd = lane
            odd.branch = branch
            XCTAssertEqual(CodexLaneAccess.folders(for: odd, project: project), [project + "/.beads"], branch)
        }
    }

    // MARK: Which tabs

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

    func testALaneTabsThreadAndItsCommandLineCarryTheFolders() throws {
        let mine = try writable(CodexThreadOptions(sandbox: "workspace-write", addDirs: ["/mine"]), session())
        XCTAssertEqual(mine.roots, ["/mine"] + folders)
        XCTAssertTrue(mine.command.contains("sandbox_workspace_write.writable_roots=[\"/mine\",\"\(folders[0])\""), mine.command)
        XCTAssertEqual(try writable(CodexThreadOptions(), session()).roots, folders)
    }

    /// The grant for Flight Deck's socket is a permission profile, and codex then ignores `writable_roots`.
    func testTheControlGrantCarriesTheFoldersToo() throws {
        let granted = try writable(CodexThreadOptions(), session(), grant: true)
        XCTAssertEqual(granted.profile, Dictionary(uniqueKeysWithValues: folders.map { ($0, "write") }))
        XCTAssertTrue(granted.command.contains("permissions.flightdeck.filesystem={\"\(folders[0])\"=\"write\","), granted.command)
        XCTAssertNil(try writable(CodexThreadOptions(addDirs: ["/mine"]), session(inALane: false), grant: true).profile)
    }

    func testATabThatIsNoLaneGetsNothing() throws {
        for sandbox in [nil, "workspace-write"] {
            let main = try writable(CodexThreadOptions(sandbox: sandbox), session(inALane: false), grant: true)
            XCTAssertEqual(main.roots, [])
            XCTAssertNil(main.profile)
            XCTAssertFalse(main.command.contains(".beads"), main.command)
        }
    }

    /// Set here or in the account's own config.toml, the choice stands.
    func testAReadOnlyOrAFullAccessSettingIsLeftAlone() throws {
        func check(_ options: CodexThreadOptions, config: String = "", _ message: String) throws {
            for grant in [true, false] {
                let tab = try writable(options, session(), config: config, grant: grant)
                XCTAssertEqual(tab.roots, [], message)
                XCTAssertNil(tab.profile, message)
                XCTAssertFalse(tab.command.contains(".beads"), message)
            }
        }
        for sandbox in ["read-only", "danger-full-access"] {
            try check(CodexThreadOptions(sandbox: sandbox), sandbox)
            try check(CodexThreadOptions(), config: "model = \"m\"\nsandbox_mode = \"\(sandbox)\" # mine\n", "config.toml: \(sandbox)")
        }
        try check(CodexThreadOptions(), config: "default_permissions = \":read-only\"\n", "a permission profile")
        let allowed = try writable(CodexThreadOptions(), session(),
                                   config: "sandbox_mode = \"workspace-write\"\n[a]\nsandbox_mode = \"read-only\"\n")
        XCTAssertEqual(allowed.roots, folders)
    }

    private final class Silent: CodexTransport {
        var onLine: ((String) -> Void)?
        func send(_ line: String) {}
    }
}
