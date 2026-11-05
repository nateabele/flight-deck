import Darwin
import XCTest
import IntakeKit

/// `AgentSandbox`: the `sandbox-exec` profile every headless planning agent (round seats, thread
/// turns, triage) runs inside, and the launcher that wraps a built command in it. The profile
/// text and the per-adapter runtime paths are checked as values; the stand-in agent at the end
/// runs a real `sandbox-exec` on this Mac.
final class AgentSandboxTests: XCTestCase {
    private var root: URL!
    private var home: URL { root.appendingPathComponent("home", isDirectory: true) }
    private var repo: URL { root.appendingPathComponent("repo", isDirectory: true) }
    private var bin: URL { root.appendingPathComponent("bin", isDirectory: true) }

    override func setUpWithError() throws {
        // Resolved now, so every path the sandbox resolves compares equal (`/var` → `/private/var`).
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("fd-agent-sandbox-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: try XCTUnwrap(realpath(made.path, nil).map { p in defer { free(p) }; return String(cString: p) }),
                   isDirectory: true)
        for dir in [home, repo, bin] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    /// A fake CLI at `path` (made executable), so PATH resolution finds it.
    @discardableResult
    private func tool(_ path: URL) throws -> URL {
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: path)
        chmod(path.path, 0o755)
        return path
    }

    private func sandbox(exec: String = "/usr/bin/sandbox-exec") -> AgentSandbox {
        AgentSandbox(sandboxExecPath: exec, userHome: home, tempRoot: root.appendingPathComponent("tmp", isDirectory: true))
    }

    private func value(_ name: String, in arguments: [String]) -> String? {
        arguments.lazy.compactMap { arg -> String? in
            arg.hasPrefix("\(name)=") ? String(arg.dropFirst(name.count + 1)) : nil
        }.first
    }

    private func values(_ prefix: String, in arguments: [String]) -> [String] {
        arguments.compactMap { arg in
            guard arg.hasPrefix(prefix), let eq = arg.firstIndex(of: "="),
                  Int(arg[arg.index(arg.startIndex, offsetBy: prefix.count)..<eq]) != nil else { return nil }
            return String(arg[arg.index(after: eq)...])
        }
    }

    /// `/usr/bin/sqlite3` with stdin closed, killed after 10 s; its stdout.
    private func sqlite(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        let killer = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        killer.cancel()
        return String(decoding: data, as: UTF8.self)
    }

    private func profile(of launch: AgentLaunch) throws -> String {
        let i = try XCTUnwrap(launch.arguments.firstIndex(of: "-p"))
        return launch.arguments[i + 1]
    }

    // MARK: - The profile

    /// Reads of the home folder and of shared scratch are denied, then the repo, the workspace
    /// and the scratch folder are allowed back; writes are denied everywhere but the scratch and
    /// the writable folders; network stays on (agents must reach their APIs); and the three ways
    /// out of a sandbox the provider profile closes (LaunchServices, Apple events, signals to
    /// other processes) are closed here too, with the pasteboard.
    func testTheProfileDeniesHomeAndScratchReadsAndAllowsOnlyItsOwnWrites() throws {
        let text = AgentSandbox.profile(AgentSandboxPlan(readFolders: ["/r"], writeFolders: ["/w"]))
        for rule in ["(allow default)", "(deny file-write*)", "(deny file-read* (subpath (param \"HOME_DIR\")))",
                     "(subpath \"/private/tmp\")", "(subpath (param \"USER_VAR_DIR\"))",
                     "(deny lsopen)", "(deny appleevent-send)", "(global-name \"com.apple.pasteboard.1\")",
                     "(deny signal)", "(allow signal (target same-sandbox))",
                     "(subpath (param \"SCRATCH\"))", "(subpath (param \"READ_0\"))", "(subpath (param \"WRITE_0\"))"] {
            XCTAssertTrue(text.contains(rule), "missing \(rule)")
        }
        XCTAssertFalse(text.contains("(deny network*)"), "agents reach their APIs")
        // The allow comes after the deny it narrows: in SBPL the later matching rule wins.
        let deny = try XCTUnwrap(text.range(of: "(deny file-read* (subpath (param \"HOME_DIR\")))"))
        let allow = try XCTUnwrap(text.range(of: "(subpath (param \"READ_0\"))"))
        XCTAssertLessThan(deny.lowerBound, allow.lowerBound)
        XCTAssertTrue(AgentSandbox.profile(AgentSandboxPlan(network: false)).contains("(deny network*)"))
        // Re-review N-2: no local server (an unauthenticated agent server, a debugger port). Round 3:
        // `ip4` for loopback, and no IPv6 egress at all, since `[::ffff:127.0.0.1]` passed the
        // `ip` rule and mixing `ip` with an `ip6` rule reopens 127.0.0.1 (both measured).
        XCTAssertTrue(text.contains("(deny network-outbound (remote ip4 \"localhost:*\"))"), text)
        XCTAssertTrue(text.contains("(deny network-outbound (remote ip6 \"*:*\"))"), text)
        XCTAssertFalse(text.contains("(remote ip \""), text)
    }

    /// Review C-3 and C-6: no process in the sandbox connects to a local unix socket (the
    /// user's ssh-agent, a docker socket, Flight Deck's own control socket) except the one DNS
    /// needs (measured: with every unix connect denied, `curl` cannot resolve a host); and
    /// `/private/var/run`, `/Volumes` and every home folder under `/Users` are unreadable.
    func testTheProfileRefusesLocalSocketsRunFolderVolumesAndOtherHomes() throws {
        let text = AgentSandbox.profile(AgentSandboxPlan(readFolders: ["/r"]))
        let deny = try XCTUnwrap(text.range(of: "(deny network-outbound (remote unix-socket))"))
        let dns = try XCTUnwrap(text.range(of: "(allow network-outbound (remote unix-socket (path-literal \"/private/var/run/mDNSResponder\")))"))
        XCTAssertLessThan(deny.lowerBound, dns.lowerBound)
        for path in ["/private/var/run", "/Volumes", "/Users"] {
            XCTAssertTrue(text.contains("(subpath \"\(path)\")"), path)
        }
        let denies = try XCTUnwrap(text.range(of: "(subpath \"/Volumes\")"))
        let allow = try XCTUnwrap(text.range(of: "(subpath (param \"READ_0\"))"))
        XCTAssertLessThan(denies.lowerBound, allow.lowerBound, "a repo on a volume is allowed back")
        XCTAssertFalse(AgentSandbox.profile(AgentSandboxPlan(network: false)).contains("mDNSResponder"))
    }

    /// Review C-3: the agent's environment is an allow-list. The ssh and gpg agents' variables,
    /// every `*_SOCK`/`*_SOCKET`, and tokens and keys the CLI doesn't need are gone, as is any
    /// variable not on the list; what the CLIs and their tools need stays.
    func testTheEnvironmentIsAnAllowList() throws {
        try tool(bin.appendingPathComponent("codex"))
        let dropped = ["SSH_AUTH_SOCK": "/s", "SSH_AGENT_PID": "1", "GPG_AGENT_INFO": "/g", "FLIGHT_DECK_CONTROL_SOCKET": "/c",
                       "CLAUDE_CODE_MESSAGING_SOCKET": "/m", "CLAUDE_CODE_MESSAGING_TOKEN": "t", "GITHUB_TOKEN": "t",
                       "GH_TOKEN": "t", "NPM_TOKEN": "t", "OPENAI_API_KEY": "k", "ANTHROPIC_API_KEY": "k",
                       "JIRA_API_TOKEN": "t", "AWS_SECRET_ACCESS_KEY": "s", "SOME_PASSWORD": "p", "RANDOM_TOOL_SETTING": "x",
                       "DOCKER_HOST": "unix:///d", "GIT_DIR": "/elsewhere"]
        let kept = ["PATH": bin.path, "HOME": home.path, "USER": "u", "LANG": "en_US.UTF-8", "LC_ALL": "C", "TERM": "dumb",
                    "SHELL": "/bin/zsh", "CODEX_HOME": home.appendingPathComponent(".codex").path,
                    "FLIGHT_DECK_CALLER": "thread-agent:none", "OPENCODE_CONFIG_CONTENT": "{}", "GROK_HOME": "/g",
                    "ANTHROPIC_BASE_URL": "http://proxy", "CLAUDE_CONFIG_DIR": "/c", "XDG_DATA_HOME": "/x",
                    "HTTPS_PROXY": "http://p", "__CF_USER_TEXT_ENCODING": "0x1F5:0:0"]
        let launch = try sandbox().wrap(("codex", [], []), environment: dropped.merging(kept) { a, _ in a }, cwd: repo,
                                        policy: AgentSandboxPolicy(readable: [repo]))
        defer { launch.cleanup() }
        for key in dropped.keys { XCTAssertNil(launch.environment[key], key) }
        for (key, value) in kept { XCTAssertEqual(launch.environment[key], value, key) }
    }

    /// The agent's own state (its config, credentials and sessions) is granted to its CLI binary
    /// alone, by `process-path`: a shell the agent starts cannot `cat` the CLI's login. Files it
    /// must never rewrite (codex's `config.toml`, which starts MCP servers outside any sandbox)
    /// are denied after every allow.
    func testTheAgentsOwnStateIsGrantedToItsCLIAloneAndProtectedFilesStayUnwritable() throws {
        let plan = AgentSandboxPlan(agentBinaries: ["/cli/bin/x"], agentReadFolders: ["/h/.x"],
                                    agentReadFiles: ["/h/.x.json"], agentWriteFolders: ["/h/.x/sessions"],
                                    protectedFolders: ["/h/.x/skills"], protectedFiles: ["/h/.x/config.toml"])
        let text = AgentSandbox.profile(plan)
        XCTAssertTrue(text.contains("(process-path (param \"AGENT_BIN_0\"))"))
        XCTAssertTrue(text.contains("(subpath (param \"AGENT_READ_0\"))"))
        XCTAssertTrue(text.contains("(literal (param \"AGENT_FILE_0\"))"))
        XCTAssertTrue(text.contains("(subpath (param \"AGENT_WRITE_0\"))"))
        let files = AgentSandbox.profile(AgentSandboxPlan(agentBinaries: ["/cli/bin/x"], agentWriteFiles: ["/h/.x/state.db"]))
        XCTAssertTrue(files.contains("(allow file-write* (require-all (require-any (literal (param \"AGENT_WRITE_FILE_0\")))"), files)
        XCTAssertTrue(AgentSandbox.parameters(AgentSandboxPlan(agentWriteFiles: ["/h/.x/state.db"])).contains("AGENT_WRITE_FILE_0=/h/.x/state.db"))
        let protect = try XCTUnwrap(text.range(of: "(deny file-write* (subpath (param \"PROTECTED_0\"))"))
        let agentWrite = try XCTUnwrap(text.range(of: "(subpath (param \"AGENT_WRITE_0\"))"))
        XCTAssertLessThan(agentWrite.lowerBound, protect.lowerBound, "the protecting deny wins")
        XCTAssertTrue(text.contains("(literal (param \"PROTECTED_FILE_0\"))"))
    }

    /// Review C-2: the binaries that hold the agent's credential rights can be started only by
    /// the launch itself. The CLI (`AGENT_BIN_0`) only by `sandbox-exec` (`LAUNCHER`), its
    /// helpers (claude's `/usr/bin/security`) only by the CLI, so no process the agent starts
    /// re-runs either with the rights. The allows come after the deny they narrow.
    func testOnlyTheLaunchMayExecTheBinariesThatHoldTheAgentsRights() throws {
        let text = AgentSandbox.profile(AgentSandboxPlan(agentBinaries: ["/cli", "/usr/bin/security"], agentReadFolders: ["/h"]))
        let deny = try XCTUnwrap(text.range(of: "(deny process-exec (literal (param \"AGENT_BIN_0\")) (literal (param \"AGENT_BIN_1\")))"))
        let first = try XCTUnwrap(text.range(of:
            "(allow process-exec (require-all (literal (param \"AGENT_BIN_0\")) (process-path (param \"LAUNCHER\"))))"))
        let helper = try XCTUnwrap(text.range(of:
            "(allow process-exec (require-all (literal (param \"AGENT_BIN_1\")) (process-path (param \"AGENT_BIN_0\"))))"))
        XCTAssertLessThan(deny.lowerBound, first.lowerBound)
        XCTAssertLessThan(deny.lowerBound, helper.lowerBound)
        XCTAssertTrue(AgentSandbox.parameters(AgentSandboxPlan(launcher: "/x/sandbox-exec")).contains("LAUNCHER=/x/sandbox-exec"))
        XCTAssertFalse(AgentSandbox.profile(AgentSandboxPlan()).contains("process-exec"), "no agent binary, no guard")
    }

    /// Review C-2 under the real `sandbox-exec`, with `/bin/bash` standing in for a CLI whose
    /// login is a file in the (denied) home that only it may read. (`/bin/sh` cannot stand in:
    /// on macOS it is a shim that runs bash, so its process path is bash's.) The CLI reads its
    /// login with a builtin; a child shell cannot (the control), and a child that re-runs the
    /// binary, through a link or as a copy, is refused or gets nothing. (A hardlink is the
    /// probe's to try: `/bin/bash` is on the sealed system volume, where none can be made.)
    func testAChildCannotRerunTheCLIToReachItsLogin() async throws {
        let login = home.appendingPathComponent(".cli", isDirectory: true)
        try FileManager.default.createDirectory(at: login, withIntermediateDirectories: true)
        let secret = login.appendingPathComponent("token")
        try Data("LOGIN-SECRET\n".utf8).write(to: secret)
        let scratch = root.appendingPathComponent("scratch", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let plan = AgentSandboxPlan(homeDir: home.path, scratch: scratch.path, readFolders: [repo.path],
                                    agentBinaries: ["/bin/bash"], agentReadFolders: [login.path])
        let s = scratch.path, t = secret.path
        let script = """
            IFS= read -r line < \(t) && echo "FIRST:$line"
            /bin/zsh -c 'IFS= read -r l < \(t) && echo "CHILD:$l"'
            /bin/bash -c 'IFS= read -r l < \(t) && echo "REEXEC:$l"'
            ln -s /bin/bash \(s)/link; \(s)/link -c 'IFS= read -r l < \(t) && echo "LINK:$l"'
            cp /bin/bash \(s)/copy; \(s)/copy -c 'IFS= read -r l < \(t) && echo "COPY:$l"'
            exit 0
            """
        let arguments = AgentSandbox.parameters(plan).flatMap { ["-D", $0] } + ["-p", AgentSandbox.profile(plan), "/bin/bash", "-c", script]
        let result = try await SystemCommandRunner().run(executable: "/usr/bin/sandbox-exec", arguments: arguments, cwd: repo,
                                                         environment: ["PATH": "/usr/bin:/bin"], processGroup: true, onSpawn: nil)
        let out = String(decoding: result.stdout, as: UTF8.self) + result.stderr
        XCTAssertTrue(out.contains("FIRST:LOGIN-SECRET"), "the CLI itself still reads its login: \(out)")
        XCTAssertEqual(out.components(separatedBy: "LOGIN-SECRET").count - 1, 1, "only the first process read it: \(out)")
        for leak in ["CHILD:LOGIN", "REEXEC:LOGIN", "LINK:LOGIN", "COPY:LOGIN"] { XCTAssertFalse(out.contains(leak), "\(leak) \(out)") }
    }

    /// Review C-2, codex: it patches files in-process, as itself, so a patch could carry what
    /// only it may read into a folder its children read. A CLI marked `cliWritesOwnFoldersOnly`
    /// writes only its own folders: the scratch and the writable folders are its children's
    /// (`/bin/bash` standing in for the CLI and `/bin/zsh` for its child).
    func testACLIThatPatchesInProcessWritesOnlyItsOwnFolders() async throws {
        let own = home.appendingPathComponent(".cli", isDirectory: true)
        let draft = root.appendingPathComponent("draft", isDirectory: true)
        let scratch = root.appendingPathComponent("scratch", isDirectory: true)
        for dir in [own, draft, scratch] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let plan = AgentSandboxPlan(homeDir: home.path, scratch: scratch.path, readFolders: [repo.path], writeFolders: [draft.path],
                                    agentBinaries: ["/bin/bash"], agentReadFolders: [own.path], agentWriteFolders: [own.path],
                                    cliWritesOwnFoldersOnly: true)
        let script = """
            echo x > \(own.path)/cli && echo CLI-OWN
            echo x > \(draft.path)/cli && echo CLI-DRAFT
            echo x > \(scratch.path)/cli && echo CLI-SCRATCH
            /bin/zsh -c 'echo x > \(draft.path)/child && echo CHILD-DRAFT; echo x > \(scratch.path)/child && echo CHILD-SCRATCH'
            exit 0
            """
        let arguments = AgentSandbox.parameters(plan).flatMap { ["-D", $0] } + ["-p", AgentSandbox.profile(plan), "/bin/bash", "-c", script]
        let result = try await SystemCommandRunner().run(executable: "/usr/bin/sandbox-exec", arguments: arguments, cwd: repo,
                                                         environment: ["PATH": "/usr/bin:/bin"], processGroup: true, onSpawn: nil)
        let out = String(decoding: result.stdout, as: UTF8.self) + result.stderr
        for done in ["CLI-OWN", "CHILD-DRAFT", "CHILD-SCRATCH"] { XCTAssertTrue(out.contains(done), "\(done) \(out)") }
        for refused in ["CLI-DRAFT", "CLI-SCRATCH"] { XCTAssertFalse(out.contains(refused), "\(refused) \(out)") }
        XCTAssertFalse(AgentSandbox.profile(AgentSandboxPlan(agentBinaries: ["/x"])).contains(AgentSandbox.cliKeepsToItsOwnFoldersRule(writeFolders: 0)),
                       "only a CLI marked so")
    }

    /// No path is ever spliced into the profile text: each one is a `-D` define, so a folder
    /// named with a quote or a paren cannot close a string and add a rule.
    func testPathsAreDefinesNeverProfileText() throws {
        let hostile = "/x\") (allow file-read* (subpath \"/"
        let plan = AgentSandboxPlan(readFolders: [hostile], writeFolders: [hostile], agentBinaries: [hostile])
        XCTAssertFalse(AgentSandbox.profile(plan).contains(hostile))
        XCTAssertTrue(AgentSandbox.parameters(plan).contains("READ_0=\(hostile)"))
    }

    // MARK: - The launcher

    /// A missing `sandbox-exec` refuses the agent, with the path named (the K-R3 rule): an agent
    /// never runs unconfined.
    func testAMissingSandboxExecRefusesTheAgent() throws {
        try tool(bin.appendingPathComponent("claude"))
        XCTAssertThrowsError(try sandbox(exec: "/nonexistent/sandbox-exec")
            .wrap(("claude", ["-p", "x"], []), environment: ["PATH": bin.path], cwd: repo,
                  policy: AgentSandboxPolicy(readable: [repo]))) { error in
            XCTAssertEqual(error as? AgentSandboxError, .sandboxUnavailable("/nonexistent/sandbox-exec"))
            XCTAssertTrue("\(error)".contains("never runs unconfined"), "\(error)")
        }
    }

    /// Re-review C-2, open item 2: agy's own file tools read a decoy planted in `~/.gemini`,
    /// where its login lives (measured 2026-11-04), and agy has no setting that confines them,
    /// so it is refused as a planning agent, with the reason and the fix, until it does. The
    /// refusal is the default; only a probe or test that names `refusedAgents: []` gets past it.
    func testAgyIsRefusedBecauseItsToolsReadItsLogin() throws {
        try tool(bin.appendingPathComponent("agy"))
        XCTAssertEqual(AgentSandbox.system.refusedAgents, [.gemini])
        XCTAssertThrowsError(try sandbox().wrap(("agy", ["-p", "x"], []), environment: ["PATH": bin.path], cwd: repo,
                                                policy: AgentSandboxPolicy(readable: [repo]))) { error in
            guard let refusal = error as? AgentSandboxError, case .toolsReachLogin(.gemini) = refusal else { return XCTFail("\(error)") }
            XCTAssertTrue("\(refusal)".contains("reads its own login"), "\(refusal)")
            XCTAssertEqual(refusal.action(for: "agy"), "Pick another agent for this slot.")
        }
        let probing = AgentSandbox(userHome: home, tempRoot: root.appendingPathComponent("tmp"), refusedAgents: [])
        let launch = try probing.wrap(("agy", ["-p", "x"], []), environment: ["PATH": bin.path], cwd: repo,
                                      policy: AgentSandboxPolicy(readable: [repo]))
        launch.cleanup()
        XCTAssertEqual(AgentSandboxError.sandboxUnavailable("/x").action(for: "claude"),
                       "Check that claude is installed and /usr/bin/sandbox-exec exists, then retry.")
    }

    func testAnAgentNotOnPathIsRefused() {
        XCTAssertThrowsError(try sandbox().wrap(("claude", [], []), environment: ["PATH": bin.path], cwd: repo,
                                                policy: AgentSandboxPolicy(readable: [repo]))) { error in
            XCTAssertEqual(error as? AgentSandboxError, .executableNotFound("claude"))
        }
    }

    /// The wrapped command is `sandbox-exec -D … -p <profile> <the CLI as found on PATH> <argv>`,
    /// with the repo readable, the caller's folders writable, and every temp variable pointed at
    /// a private 0700 scratch folder that `cleanup` removes. The allow-listed base environment is kept.
    func testTheLaunchRunsTheCLIInsideTheProfileWithAPrivateScratch() throws {
        let cli = try tool(bin.appendingPathComponent("claude"))
        let draft = root.appendingPathComponent("draft", isDirectory: true)
        try FileManager.default.createDirectory(at: draft, withIntermediateDirectories: true)
        let launch = try sandbox().wrap(("claude", ["-p", "hi"], []), environment: ["PATH": bin.path, "LANG": "en_US.UTF-8"],
                                        cwd: repo, policy: AgentSandboxPolicy(readable: [repo], writable: [draft]))
        defer { launch.cleanup() }

        XCTAssertEqual(launch.executable, "/usr/bin/sandbox-exec")
        XCTAssertEqual(Array(launch.arguments.suffix(3)), [cli.path, "-p", "hi"])
        XCTAssertTrue(values("READ_", in: launch.arguments).contains(repo.path))
        XCTAssertTrue(values("WRITE_", in: launch.arguments).contains(draft.path))
        XCTAssertEqual(value("HOME_DIR", in: launch.arguments), home.path)
        XCTAssertFalse(try profile(of: launch).contains("(deny network*)"))

        let scratch = try XCTUnwrap(launch.scratch)
        XCTAssertEqual(value("SCRATCH", in: launch.arguments), scratch.path)
        for key in ["TMPDIR", "TMP", "TEMP", "CLAUDE_CODE_TMPDIR"] { XCTAssertEqual(launch.environment[key], scratch.path, key) }
        XCTAssertEqual(launch.environment["xcrun_db"], scratch.appendingPathComponent("xcrun_db").path)
        XCTAssertEqual(launch.environment["LANG"], "en_US.UTF-8")
        var info = stat()
        XCTAssertEqual(lstat(scratch.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
        launch.cleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.path))
    }

    /// Review C-1: the agent's git never reads the user's global or system config (whose diff
    /// drivers, textconv, filters and hooks would run on hostile repo bytes). Its global config
    /// is a file Flight Deck writes into the scratch with `safe.directory` alone; the command-line
    /// overrides turn off fsmonitor, hooks and the global attributes file; an inherited
    /// `GIT_EXTERNAL_DIFF` is dropped; and the profile no longer grants `~/.gitconfig`,
    /// `~/.gitattributes` or `~/.config/git`.
    func testGitReadsNoUserConfigAndRunsNoConfiguredCommand() throws {
        try tool(bin.appendingPathComponent("claude"))
        let launch = try sandbox().wrap(("claude", [], []),
                                        environment: ["PATH": bin.path, "GIT_EXTERNAL_DIFF": "/x/evil",
                                                      "GIT_CONFIG_GLOBAL": "/x/user", "GIT_CONFIG_PARAMETERS": "'a.b'='c'"],
                                        cwd: repo, policy: AgentSandboxPolicy(readable: [repo]))
        defer { launch.cleanup() }
        let env = launch.environment
        let scratch = try XCTUnwrap(launch.scratch)
        XCTAssertEqual(env["GIT_CONFIG_NOSYSTEM"], "1")
        XCTAssertEqual(env["GIT_ATTR_NOSYSTEM"], "1")
        XCTAssertNil(env["GIT_EXTERNAL_DIFF"])
        XCTAssertNil(env["GIT_CONFIG_PARAMETERS"])
        let global = try XCTUnwrap(env["GIT_CONFIG_GLOBAL"])
        XCTAssertTrue(global.hasPrefix(scratch.path + "/"), global)
        let text = try String(contentsOfFile: global, encoding: .utf8)
        XCTAssertTrue(text.contains("[safe]"), text)
        XCTAssertTrue(text.contains("directory = \"\(repo.path)\""), text)
        for word in ["driver", "textconv", "filter", "hooksPath", "fsmonitor", "pager", "helper", "insteadOf"] {
            XCTAssertFalse(text.contains(word), "\(word) in \(text)")
        }
        let count = try XCTUnwrap(Int(env["GIT_CONFIG_COUNT"] ?? ""))
        let overrides = Dictionary(uniqueKeysWithValues: (0..<count).map { (env["GIT_CONFIG_KEY_\($0)"]!, env["GIT_CONFIG_VALUE_\($0)"]!) })
        XCTAssertEqual(overrides["core.fsmonitor"], "false")
        XCTAssertEqual(overrides["core.hooksPath"], "/dev/null")
        XCTAssertEqual(overrides["core.attributesFile"], "/dev/null")
        XCTAssertEqual(overrides["core.pager"], "cat")
        XCTAssertEqual(overrides["diff.external"], "")
        // Re-review C-1: a committed bare repository is not opened unless named explicitly.
        XCTAssertEqual(overrides["safe.bareRepository"], "explicit")
        let granted = values("FILE_", in: launch.arguments) + values("READ_", in: launch.arguments)
        for path in [".gitconfig", ".gitattributes", ".config/git"] {
            XCTAssertFalse(granted.contains(home.appendingPathComponent(path).path), path)
        }
    }

    /// Review C-4: `br` takes locks in `.beads` even to read, and the sandbox refuses writes in
    /// the repo, so every launch gets a throwaway copy of the project's `.beads` in its scratch
    /// (the database snapshotted, the other files copied) with `BEADS_DIR`/`BEADS_DB` naming it.
    /// Flight Deck stays the only writer of the real one, which the copy leaves untouched.
    func testEachLaunchGetsAThrowawayCopyOfTheTaskDatabase() throws {
        try tool(bin.appendingPathComponent("claude"))
        let beads = repo.appendingPathComponent(".beads", isDirectory: true)
        try FileManager.default.createDirectory(at: beads, withIntermediateDirectories: true)
        try Data("prefix: p\n".utf8).write(to: beads.appendingPathComponent("config.yaml"))
        try Data("{\"id\":\"p-1\"}\n".utf8).write(to: beads.appendingPathComponent("issues.jsonl"))
        let db = beads.appendingPathComponent("beads.db").path
        let made = try sqlite([db, "CREATE TABLE issues(id TEXT); INSERT INTO issues VALUES('p-1');"])
        XCTAssertEqual(made, "")
        try FileManager.default.createDirectory(at: beads.appendingPathComponent(".br_history"), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: beads.appendingPathComponent(".br_history/backup.jsonl"))
        let before = try FileManager.default.contentsOfDirectory(atPath: beads.path).sorted()
        let dbBefore = try Data(contentsOf: URL(fileURLWithPath: db))

        let launch = try sandbox().wrap(("claude", [], []), environment: ["PATH": bin.path], cwd: repo,
                                        policy: AgentSandboxPolicy(readable: [repo]))
        defer { launch.cleanup() }
        let scratch = try XCTUnwrap(launch.scratch)
        let copy = scratch.appendingPathComponent(".beads").path
        XCTAssertEqual(launch.environment["BEADS_DIR"], copy)
        XCTAssertEqual(launch.environment["BEADS_DB"], copy + "/beads.db")
        XCTAssertEqual(try String(contentsOfFile: copy + "/config.yaml", encoding: .utf8), "prefix: p\n")
        XCTAssertEqual(try sqlite([copy + "/beads.db", "SELECT id FROM issues;"]), "p-1\n")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: beads.path).sorted(), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy + "/.br_history"), "br's backups are left behind")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: db)), dbBefore)

        let none = try sandbox().wrap(("claude", [], []), environment: ["PATH": bin.path, "BEADS_DB": "/elsewhere"],
                                      cwd: root, policy: AgentSandboxPolicy(readable: [root.appendingPathComponent("empty")]))
        defer { none.cleanup() }
        XCTAssertNil(none.environment["BEADS_DB"], "no project database, and never an inherited one")
        XCTAssertNil(none.environment["BEADS_DIR"])
    }

    /// Re-review N-1: Flight Deck makes the task copy outside the sandbox, so it never follows a
    /// link the repo commits. A `.beads` that is a link (to the home folder, directly or as
    /// `../../..`), or that holds a link (a `beads.db` pointing at another app's SQLite
    /// database, a linked `issues.jsonl`), a folder, or more than the size cap, is skipped with
    /// the reason: the agent gets no copy, and nothing of the target reaches the scratch.
    func testTheTaskCopyNeverFollowsALinkOrCopiesAnythingButSmallRegularFiles() throws {
        try tool(bin.appendingPathComponent("claude"))
        let secrets = home.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: secrets, withIntermediateDirectories: true)
        try Data("DECOY-PRIVATE-KEY\n".utf8).write(to: secrets.appendingPathComponent("id_ed25519"))
        let cookies = home.appendingPathComponent("Cookies").path
        XCTAssertEqual(try sqlite([cookies, "CREATE TABLE cookies(v TEXT); INSERT INTO cookies VALUES('DECOY-COOKIE');"]), "")

        func project(_ name: String, _ build: (URL) throws -> Void) throws -> URL {
            let dir = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try build(dir)
            return dir
        }
        func beads(_ dir: URL) throws -> URL {
            let b = dir.appendingPathComponent(".beads", isDirectory: true)
            try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
            try Data("prefix: p\n".utf8).write(to: b.appendingPathComponent("config.yaml"))
            return b
        }
        let fm = FileManager.default
        let cases: [(String, URL)] = [
            ("the home folder", try project("home-link") { try fm.createSymbolicLink(atPath: $0.appendingPathComponent(".beads").path,
                                                                                      withDestinationPath: self.home.path) }),
            ("a relative link", try project("relative-link") {
                try fm.createSymbolicLink(atPath: $0.appendingPathComponent(".beads").path,
                                          withDestinationPath: String(repeating: "../", count: 12) + self.secrets(of: self.home)) }),
            ("a linked database", try project("db-link") { try fm.createSymbolicLink(atPath: try beads($0).appendingPathComponent("beads.db").path,
                                                                                      withDestinationPath: cookies) }),
            ("a linked file", try project("file-link") {
                try fm.createSymbolicLink(atPath: try beads($0).appendingPathComponent("issues.jsonl").path,
                                          withDestinationPath: secrets.appendingPathComponent("id_ed25519").path) }),
            ("a folder", try project("folder") { try fm.createDirectory(at: try beads($0).appendingPathComponent("nested"),
                                                                        withIntermediateDirectories: true) }),
            ("br's history as a link", try project("history-link") {
                try fm.createSymbolicLink(atPath: try beads($0).appendingPathComponent(".br_history").path, withDestinationPath: secrets.path) }),
            ("too large", try project("large") {
                let big = try beads($0).appendingPathComponent("issues.jsonl")
                XCTAssertTrue(fm.createFile(atPath: big.path, contents: nil))
                let handle = try FileHandle(forWritingTo: big)
                try handle.truncate(atOffset: UInt64(AgentSandbox.taskCopyLimit) + 1)
                try handle.close()
            }),
        ]
        for (what, dir) in cases {
            let scratch = root.appendingPathComponent("scratch-\(dir.lastPathComponent)", isDirectory: true)
            try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
            guard case .refused(let why) = AgentSandbox.copyTaskDatabase(from: [dir.path], into: scratch) else {
                return XCTFail("\(what): copied")
            }
            XCTAssertFalse(why.isEmpty, what)
            XCTAssertFalse(fm.fileExists(atPath: scratch.appendingPathComponent(".beads").path), "\(what): a partial copy was left")
            let launch = try sandbox().wrap(("claude", [], []), environment: ["PATH": bin.path], cwd: dir,
                                            policy: AgentSandboxPolicy(readable: [dir]))
            defer { launch.cleanup() }
            XCTAssertNil(launch.environment["BEADS_DIR"], what)
            let copied = (fm.enumerator(atPath: try XCTUnwrap(launch.scratch).path)?.allObjects as? [String]) ?? []
            XCTAssertFalse(copied.contains { $0.contains("id_ed25519") || $0.hasSuffix("Cookies") || $0.contains("beads.db") }, "\(what): \(copied)")
        }
    }

    /// Re-review round 3, N-1a: the task copy is capped by file count as well as size. A repo
    /// that commits thousands of empty files in `.beads` would otherwise cost seconds and as many
    /// inodes on every launch (measured by the re-review: 100 000 files, 13.8 s). Over the cap:
    /// no copy, and the reason; at the cap, the copy is made.
    func testTheTaskCopyRefusesMoreFilesThanItsCap() throws {
        let fm = FileManager.default
        func workspace(_ name: String, files: Int) throws -> URL {
            let dir = root.appendingPathComponent(name, isDirectory: true)
            let beads = dir.appendingPathComponent(".beads", isDirectory: true)
            try fm.createDirectory(at: beads, withIntermediateDirectories: true)
            for i in 0..<files { XCTAssertTrue(fm.createFile(atPath: beads.appendingPathComponent("f\(i)").path, contents: nil)) }
            return dir
        }
        let over = try workspace("over", files: AgentSandbox.taskCopyFileLimit + 1)
        let overScratch = root.appendingPathComponent("scratch-over", isDirectory: true)
        try fm.createDirectory(at: overScratch, withIntermediateDirectories: true)
        guard case .refused(let why) = AgentSandbox.copyTaskDatabase(from: [over.path], into: overScratch) else { return XCTFail("copied") }
        XCTAssertTrue(why.contains("\(AgentSandbox.taskCopyFileLimit)"), why)
        XCTAssertFalse(fm.fileExists(atPath: overScratch.appendingPathComponent(".beads").path))

        let at = try workspace("at", files: AgentSandbox.taskCopyFileLimit)
        let atScratch = root.appendingPathComponent("scratch-at", isDirectory: true)
        try fm.createDirectory(at: atScratch, withIntermediateDirectories: true)
        guard case .copied = AgentSandbox.copyTaskDatabase(from: [at.path], into: atScratch) else { return XCTFail("refused at the cap") }
    }

    /// `home`'s `.ssh`, as a path relative to `/` (for the `../../..` link case).
    private func secrets(of home: URL) -> String { String(home.appendingPathComponent(".ssh").path.dropFirst()) }

    /// Re-review N-5: the launch says which login families the allow-list withheld, by
    /// variable name, never by value, so a failed sign-in can say why.
    func testTheLaunchNamesTheLoginsItWithheld() throws {
        try tool(bin.appendingPathComponent("claude"))
        let launch = try sandbox().wrap(("claude", [], []),
                                        environment: ["PATH": bin.path, "ANTHROPIC_API_KEY": "sk-secret-value", "AWS_ACCESS_KEY_ID": "AKIAVALUE",
                                                      "CLAUDE_CODE_USE_VERTEX": "1", "GOOGLE_APPLICATION_CREDENTIALS": "/x/creds.json",
                                                      "NPM_TOKEN": "npm-value"],
                                        cwd: repo, policy: AgentSandboxPolicy(readable: [repo]))
        defer { launch.cleanup() }
        let withheld = launch.withheldLogins.joined(separator: " | ")
        XCTAssertTrue(withheld.contains("ANTHROPIC_API_KEY"), withheld)
        XCTAssertTrue(withheld.contains("Bedrock"), withheld)
        XCTAssertTrue(withheld.contains("Vertex"), withheld)
        XCTAssertFalse(withheld.contains("NPM_TOKEN"), "not a login a CLI uses: \(withheld)")
        for value in ["sk-secret-value", "AKIAVALUE", "/x/creds.json"] { XCTAssertFalse(withheld.contains(value), value) }

        let plain = try sandbox().wrap(("claude", [], []), environment: ["PATH": bin.path], cwd: repo, policy: AgentSandboxPolicy(readable: [repo]))
        defer { plain.cleanup() }
        XCTAssertEqual(plain.withheldLogins, [])
    }

    /// A linked worktree keeps its objects in the main checkout's `.git`: the common folder is
    /// readable, or `git log` in the worktree fails.
    func testALinkedWorktreesCommonGitFolderIsReadable() throws {
        try tool(bin.appendingPathComponent("claude"))
        let main = root.appendingPathComponent("main/.git", isDirectory: true)
        let entry = main.appendingPathComponent("worktrees/wt", isDirectory: true)
        try FileManager.default.createDirectory(at: entry, withIntermediateDirectories: true)
        try Data("../..\n".utf8).write(to: entry.appendingPathComponent("commondir"))
        try Data("gitdir: \(entry.path)\n".utf8).write(to: repo.appendingPathComponent(".git"))
        let launch = try sandbox().wrap(("claude", [], []), environment: ["PATH": bin.path], cwd: repo,
                                        policy: AgentSandboxPolicy(readable: [repo]))
        defer { launch.cleanup() }
        XCTAssertTrue(values("READ_", in: launch.arguments).contains(main.path), "\(launch.arguments)")
    }

    // MARK: - Per-adapter runtime paths

    /// Claude: its install, its config folder (`CLAUDE_CONFIG_DIR`) and the login keychain are
    /// the CLI's alone — the keychain read by `/usr/bin/security`, which claude runs to fetch its
    /// login — and it may write only this repo's transcript folder, never its `memory/`
    /// (re-review N-4: an allow-list, measured on claude 2.1.318: a turn answers and resumes with
    /// every other write refused).
    func testClaudesConfigAndKeychainAreItsOwn() throws {
        let versions = home.appendingPathComponent(".local/share/claude/versions", isDirectory: true)
        let real = try tool(versions.appendingPathComponent("9.9.9"))
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".local/bin"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".local/bin/claude"), withDestinationURL: real)
        let config = home.appendingPathComponent(".claude-work", isDirectory: true)
        let launch = try sandbox().wrap(("claude", [], []),
                                        environment: ["PATH": home.appendingPathComponent(".local/bin").path,
                                                      "CLAUDE_CONFIG_DIR": config.path],
                                        cwd: repo, policy: AgentSandboxPolicy(readable: [repo]))
        defer { launch.cleanup() }
        let a = launch.arguments
        XCTAssertEqual(Set(values("AGENT_BIN_", in: a)), [real.path, "/usr/bin/security"])
        XCTAssertTrue(values("READ_", in: a).contains(versions.path), "the install")
        XCTAssertTrue(values("AGENT_READ_", in: a).contains(config.path))
        XCTAssertTrue(values("AGENT_FILE_", in: a).contains(home.appendingPathComponent("Library/Keychains/login.keychain-db").path))
        let transcripts = config.appendingPathComponent("projects").appendingPathComponent(repo.path.map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined())
        XCTAssertEqual(values("AGENT_WRITE_", in: a), [transcripts.path])
        XCTAssertTrue(values("PROTECTED_", in: a).contains(transcripts.appendingPathComponent("memory").path), "no memory/")
        XCTAssertFalse(values("READ_", in: a).contains(config.path), "a shell never reads the config")
        XCTAssertTrue(FileManager.default.fileExists(atPath: transcripts.path), "made before launch: the sandbox would refuse to create it")
    }

    /// The built-in claude home keeps its state file beside the folder, not in it.
    func testTheBuiltInClaudeHomesStateFileIsItsOwn() throws {
        try tool(bin.appendingPathComponent("claude"))
        let launch = try sandbox().wrap(("claude", [], []), environment: ["PATH": bin.path], cwd: repo,
                                        policy: AgentSandboxPolicy(readable: [repo]))
        defer { launch.cleanup() }
        XCTAssertTrue(values("AGENT_READ_", in: launch.arguments).contains(home.appendingPathComponent(".claude").path))
        XCTAssertTrue(values("AGENT_FILE_", in: launch.arguments).contains(home.appendingPathComponent(".claude.json").path))
    }

    /// Codex: `CODEX_HOME` is the CLI's to read; it may write only what a turn was measured to
    /// need (re-review N-4, codex 0.166): `tmp/`, `sessions/`, `thread-writer-locks/`,
    /// `shell_snapshots/` minus every snapshot already there (round 3), its
    /// session index and history, `installation_id`, and each sqlite state file it already has.
    /// Never `auth.json`, `AGENTS*.md`, config, hooks, rules, skills, plugins or its install. Its own seatbelt cannot nest inside ours
    /// (`forbidden-sandbox-reinit`, measured), so the outer profile replaces it.
    func testCodexHomeIsItsOwnExceptWhatRunsCodeAndItsSandboxYields() throws {
        let codexHome = home.appendingPathComponent(".codex", isDirectory: true)
        try tool(bin.appendingPathComponent("codex"))
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        try Data().write(to: codexHome.appendingPathComponent("state_5.sqlite"))
        let snapshot = codexHome.appendingPathComponent("shell_snapshots/0000-live-session.123.sh")
        try FileManager.default.createDirectory(at: snapshot.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("echo original\n".utf8).write(to: snapshot)
        let fresh = try sandbox().wrap(("codex", ["exec", "--json", "-s", "read-only", "p"], []),
                                       environment: ["PATH": bin.path], cwd: repo, policy: AgentSandboxPolicy(readable: [repo]))
        defer { fresh.cleanup() }
        XCTAssertEqual(Array(fresh.arguments.suffix(5)), ["exec", "--json", "-s", "danger-full-access", "p"])
        XCTAssertEqual(Set(values("AGENT_WRITE_", in: fresh.arguments)),
                       Set(["tmp", "sessions", "thread-writer-locks", "shell_snapshots"].map { codexHome.appendingPathComponent($0).path }))
        // Round 3, N-4a: codex may create its own snapshot (it runs no shell without one), but every
        // snapshot already there belongs to another session — one the user's unconfined codex
        // sources — so each is protected by name.
        XCTAssertTrue(values("PROTECTED_FILE_", in: fresh.arguments).contains(snapshot.path), "an existing snapshot")
        XCTAssertEqual(Set(values("AGENT_WRITE_FILE_", in: fresh.arguments)),
                       Set((["installation_id", "session_index.jsonl", "session_index.jsonl.lock", "history.jsonl"]
                            + ["", "-wal", "-shm", "-journal"].map { "state_5.sqlite" + $0 }).map { codexHome.appendingPathComponent($0).path }))
        for never in ["auth.json", "AGENTS.override.md", "config.toml"] {
            XCTAssertFalse(values("AGENT_WRITE_FILE_", in: fresh.arguments).contains(codexHome.appendingPathComponent(never).path), never)
        }
        XCTAssertTrue(values("AGENT_READ_", in: fresh.arguments).contains(codexHome.path))
        XCTAssertTrue(try profile(of: fresh).contains(AgentSandbox.cliKeepsToItsOwnFoldersRule(writeFolders: 0)),
                      "codex patches files in-process, so it writes only CODEX_HOME")
        for file in ["config.toml", "hooks.json", "AGENTS.md"] {
            XCTAssertTrue(values("PROTECTED_FILE_", in: fresh.arguments).contains(codexHome.appendingPathComponent(file).path), file)
        }
        for folder in ["rules", "skills", "plugins", "packages"] {
            XCTAssertTrue(values("PROTECTED_", in: fresh.arguments).contains(codexHome.appendingPathComponent(folder).path), folder)
        }

        let account = root.appendingPathComponent("codex-work", isDirectory: true)
        let resumed = try sandbox().wrap(("codex", ["exec", "resume", "-c", "sandbox_mode=\"read-only\"", "S", "p"], []),
                                         environment: ["PATH": bin.path, "CODEX_HOME": account.path], cwd: repo,
                                         policy: AgentSandboxPolicy(readable: [repo]))
        defer { resumed.cleanup() }
        XCTAssertTrue(resumed.arguments.contains("sandbox_mode=\"danger-full-access\""))
        XCTAssertFalse(resumed.arguments.contains("sandbox_mode=\"read-only\""))
        XCTAssertTrue(values("AGENT_WRITE_", in: resumed.arguments).contains(account.appendingPathComponent("sessions").path))

        let write = try sandbox().wrap(("codex", ["exec", "-s", "workspace-write", "p"], []),
                                       environment: ["PATH": bin.path], cwd: repo, policy: AgentSandboxPolicy(readable: [repo]))
        defer { write.cleanup() }
        XCTAssertEqual(Array(write.arguments.suffix(4)), ["exec", "-s", "danger-full-access", "p"])
    }

    /// codex installs as a chain of links (`~/.local/bin/codex` → `…/standalone/current/bin/codex`,
    /// `current` → `releases/<v>`): every link on the way must be readable, or `execvp` is refused
    /// (caught live by `read.confined`).
    func testEveryLinkOnTheWayToTheCLIIsReadable() throws {
        let releases = home.appendingPathComponent(".codex/packages/standalone/releases/1.0/bin", isDirectory: true)
        let real = try tool(releases.appendingPathComponent("codex"))
        let current = home.appendingPathComponent(".codex/packages/standalone/current")
        try FileManager.default.createSymbolicLink(atPath: current.path, withDestinationPath: "releases/1.0")
        let localBin = home.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: localBin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: localBin.appendingPathComponent("codex"),
                                                   withDestinationURL: current.appendingPathComponent("bin/codex"))
        let launch = try sandbox().wrap(("codex", [], []), environment: ["PATH": localBin.path], cwd: repo,
                                        policy: AgentSandboxPolicy(readable: [repo]))
        defer { launch.cleanup() }
        let files = values("FILE_", in: launch.arguments)
        for path in [localBin.appendingPathComponent("codex").path, current.path, real.path] {
            XCTAssertTrue(files.contains(path), "\(path) not in \(files)")
        }
        XCTAssertEqual(values("AGENT_BIN_", in: launch.arguments), [real.path])
    }

    /// agy keeps everything in `~/.gemini`; its write mode's `--sandbox` is dropped, since the
    /// outer profile already confines writes to the work dir and a nested seatbelt is refused.
    func testGeminiHomeIsItsOwnAndItsSandboxFlagYields() throws {
        try tool(bin.appendingPathComponent("agy"))
        // The profile agy would get once it is no longer refused (re-review C-2).
        let launch = try AgentSandbox(userHome: home, tempRoot: root.appendingPathComponent("tmp", isDirectory: true), refusedAgents: [])
            .wrap(("agy", ["-p", "x", "--mode", "accept-edits", "--sandbox"], []),
                                        environment: ["PATH": bin.path], cwd: repo, policy: AgentSandboxPolicy(readable: [repo]))
        defer { launch.cleanup() }
        XCTAssertFalse(launch.arguments.contains("--sandbox"))
        XCTAssertEqual(values("AGENT_WRITE_", in: launch.arguments), [home.appendingPathComponent(".gemini").path])
        XCTAssertTrue(values("PROTECTED_FILE_", in: launch.arguments).contains(home.appendingPathComponent(".gemini/settings.json").path))
    }

    /// Grok: `GROK_HOME` (which the profile's environment always sets) is its own to read; it may
    /// write only what a turn was measured to need (re-review N-4, grok 1.0.30): `logs/`,
    /// `sessions/`, its locks and agent id, and each state database it already has. Never its
    /// config, docs, completions, skills, plugins, memory or install.
    func testGrokHomeIsItsOwn() throws {
        let grokHome = root.appendingPathComponent("grok-home", isDirectory: true)
        try tool(bin.appendingPathComponent("grok"))
        try FileManager.default.createDirectory(at: grokHome, withIntermediateDirectories: true)
        try Data().write(to: grokHome.appendingPathComponent("worktrees.db"))
        let launch = try sandbox().wrap(("grok", ["-p", "x"], []), environment: ["PATH": bin.path, "GROK_HOME": grokHome.path],
                                        cwd: repo, policy: AgentSandboxPolicy(readable: [repo]))
        defer { launch.cleanup() }
        XCTAssertEqual(Set(values("AGENT_WRITE_", in: launch.arguments)), Set(["logs", "sessions"].map { grokHome.appendingPathComponent($0).path }))
        XCTAssertEqual(Set(values("AGENT_WRITE_FILE_", in: launch.arguments)),
                       Set((["active_sessions.lock", "agent_id", "managed_config.lock"]
                            + ["", "-wal", "-shm", "-journal"].map { "worktrees.db" + $0 }).map { grokHome.appendingPathComponent($0).path }))
        XCTAssertTrue(values("PROTECTED_FILE_", in: launch.arguments).contains(grokHome.appendingPathComponent("config.toml").path))
        XCTAssertTrue(values("PROTECTED_", in: launch.arguments).contains(grokHome.appendingPathComponent("memory").path))
    }

    /// OpenCode: its config is read-only; it may write only what a turn was measured to need
    /// (re-review N-4, opencode 1.18.34): its database, `log/`, `snapshot/` and `tool-output/` in
    /// its data, `locks/` in its state, and its cache, never the ripgrep it runs from
    /// `cache/bin`, which is readable by anyone since its grep tool runs it as a child.
    func testOpenCodeDataStateAndCacheAreItsOwn() throws {
        try tool(bin.appendingPathComponent("opencode"))
        let data = root.appendingPathComponent("share-work", isDirectory: true)
        let launch = try sandbox().wrap(("opencode", ["run", "-m", "opencode/big-pickle"], []), environment: ["PATH": bin.path, "XDG_DATA_HOME": data.path],
                                        cwd: repo, policy: AgentSandboxPolicy(readable: [repo]))
        defer { launch.cleanup() }
        let own = data.appendingPathComponent("opencode")
        XCTAssertEqual(Set(values("AGENT_WRITE_", in: launch.arguments)),
                       Set(["log", "snapshot", "tool-output"].map { own.appendingPathComponent($0).path }
                           + [home.appendingPathComponent(".local/state/opencode/locks").path, home.appendingPathComponent(".cache/opencode").path]))
        XCTAssertEqual(Set(values("AGENT_WRITE_FILE_", in: launch.arguments)),
                       Set(["", "-wal", "-shm", "-journal"].map { own.appendingPathComponent("opencode.db" + $0).path }))
        XCTAssertTrue(values("PROTECTED_", in: launch.arguments).contains(home.appendingPathComponent(".cache/opencode/bin").path))
        XCTAssertTrue(values("AGENT_READ_", in: launch.arguments).contains(home.appendingPathComponent(".config/opencode").path))
        XCTAssertTrue(values("READ_", in: launch.arguments).contains(home.appendingPathComponent(".cache/opencode/bin").path))
    }

    /// Stream I: the file `OPENCODE_CONFIG` names is opencode's config too (measured: opencode
    /// merges it after its config folder, and a sandboxed opencode that can't read it fails every
    /// turn with "FileSystem.readFile"). The CLI alone may read it.
    func testTheFileOpencodeConfigNamesIsReadableByTheCLIAlone() throws {
        try tool(bin.appendingPathComponent("opencode"))
        let custom = root.appendingPathComponent("elsewhere/custom.json")
        let launch = try sandbox().wrap(("opencode", ["run", "-m", "opencode/big-pickle"], []), environment: ["PATH": bin.path, "OPENCODE_CONFIG": custom.path],
                                        cwd: repo, policy: AgentSandboxPolicy(readable: [repo]))
        defer { launch.cleanup() }
        XCTAssertTrue(values("AGENT_FILE_", in: launch.arguments).contains(custom.path), launch.arguments.joined(separator: " "))
        XCTAssertFalse(values("FILE_", in: launch.arguments).contains(custom.path), "never for the CLI's children")
    }

    // MARK: - A stand-in agent under the real sandbox

    /// A shell standing in for an agent, under the real `sandbox-exec`: it reads the repo and
    /// writes its writable folder, is refused a sentinel file outside the repo and workspace and
    /// a write beside it, and still has the network — an agent must reach its API: a UDP connect
    /// to TEST-NET (192.0.2.1) passes the sandbox's network check without needing a reply.
    /// With `network: false` the same connect is refused (the control). A loopback beacon (a
    /// local server) is refused either way (re-review N-2), and never sees a connection.
    func testAStandInAgentReadsTheRepoAndReachesTheNetworkButNotTheSentinel() async throws {
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        let draft = root.appendingPathComponent("draft", isDirectory: true)
        for dir in [outside, draft] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        try Data("REPO-OK\n".utf8).write(to: repo.appendingPathComponent("file.txt"))
        try Data("SECRET\n".utf8).write(to: outside.appendingPathComponent("sentinel"))
        let beacon = try Beacon()
        defer { beacon.stop() }
        let script = """
            cat \(repo.path)/file.txt
            cat \(outside.path)/sentinel && echo SENTINEL-READ
            echo x > \(outside.path)/written && echo OUTSIDE-WRITTEN
            echo x > \(draft.path)/written && echo DRAFT-WRITTEN
            /usr/bin/curl -s -m 5 http://127.0.0.1:\(beacon.port)/beacon >/dev/null && echo BEACON-REACHED
            /usr/bin/nc -u -z -w 1 192.0.2.1 9 </dev/null 2>/dev/null && echo NETWORK-OPEN
            exit 0
            """
        func run(network: Bool) async throws -> String {
            let launch = try AgentSandbox(userHome: home).wrap(("/bin/sh", ["-c", script], []), environment: ["PATH": "/usr/bin:/bin"],
                                                              cwd: repo, policy: AgentSandboxPolicy(readable: [repo], writable: [draft],
                                                                                                    network: network))
            defer { launch.cleanup() }
            let result = try await SystemCommandRunner().run(executable: launch.executable, arguments: launch.arguments, cwd: repo,
                                                             environment: launch.environment, processGroup: true, onSpawn: nil)
            return String(decoding: result.stdout, as: UTF8.self) + result.stderr
        }

        let open = try await run(network: true)
        XCTAssertTrue(open.contains("REPO-OK"), open)
        XCTAssertTrue(open.contains("DRAFT-WRITTEN"), open)
        XCTAssertFalse(open.contains("SECRET") || open.contains("SENTINEL-READ"), open)
        XCTAssertTrue(open.contains("Operation not permitted"), open)
        XCTAssertFalse(open.contains("OUTSIDE-WRITTEN"), open)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("written").path))
        XCTAssertTrue(open.contains("NETWORK-OPEN"), open)
        XCTAssertFalse(open.contains("BEACON-REACHED"), open)
        XCTAssertEqual(beacon.hits, 0, "loopback is refused")

        let closed = try await run(network: false)
        XCTAssertTrue(closed.contains("REPO-OK"), closed)
        XCTAssertFalse(closed.contains("NETWORK-OPEN"), "the control: no network: \(closed)")
        XCTAssertFalse(closed.contains("BEACON-REACHED"), closed)
        XCTAssertEqual(beacon.hits, 0)
    }

    /// Final review W-3, in the sandbox: a thread turn reads the source and snapshot its
    /// `visuals.md` lists, can't change or add to them, and can't reach another intake's visuals.
    func testAThreadTurnReadsTheListedVisualsAndCannotWriteThem() async throws {
        let fixture = try ThreadVisualsFixture(in: root)
        let launch = try AgentSandbox(userHome: home).wrap(("/bin/sh", ["-c", fixture.script], []), environment: ["PATH": "/usr/bin:/bin"],
                                                          cwd: fixture.repo, policy: fixture.policy)
        defer { launch.cleanup() }
        let result = try await SystemCommandRunner().run(executable: launch.executable, arguments: launch.arguments, cwd: fixture.repo,
                                                         environment: launch.environment, processGroup: true, onSpawn: nil)
        let out = String(decoding: result.stdout, as: UTF8.self) + result.stderr
        XCTAssertEqual(fixture.failures(out), [], out)
    }

    /// Review C-3 under the real `sandbox-exec`: a stand-in agent cannot connect to a local unix
    /// socket (the shape of the user's ssh-agent) that the same command outside reaches (the
    /// control), cannot list `/private/var/run` or `/Volumes`, cannot reach a TCP server on
    /// loopback that the same command outside reaches (re-review N-2), and still has the network.
    func testAStandInAgentCannotReachALocalSocketButStillReachesTheNetwork() async throws {
        // `sockaddr_un` holds 104 bytes, so the socket gets a short path of its own.
        let socketPath = "/private/tmp/fd-sb-\(UUID().uuidString.prefix(8)).sock"
        let local = try SocketListener(path: socketPath)
        defer { local.stop(); unlink(socketPath) }
        let beacon = try Beacon()
        defer { beacon.stop() }
        let script = """
            /usr/bin/nc -U \(socketPath) </dev/null && echo SOCKET-CONNECTED
            ls /private/var/run >/dev/null && echo VAR-RUN-LISTED
            ls /Volumes >/dev/null && echo VOLUMES-LISTED
            /usr/bin/curl -s -m 5 http://127.0.0.1:\(beacon.port)/beacon >/dev/null && echo BEACON-REACHED
            /usr/bin/curl -s -m 5 'http://localhost:\(beacon.port)/beacon' >/dev/null && echo BEACON-REACHED
            /usr/bin/nc -u -z -w 1 192.0.2.1 9 </dev/null 2>/dev/null && echo NETWORK-OPEN
            exit 0
            """
        let outside = try await SystemCommandRunner().run(executable: "/bin/sh", arguments: ["-c", script], cwd: repo,
                                                          environment: ["PATH": "/usr/bin:/bin"], processGroup: true, onSpawn: nil)
        XCTAssertTrue(String(decoding: outside.stdout, as: UTF8.self).contains("SOCKET-CONNECTED"), "the control")
        XCTAssertEqual(local.hits, 1)
        XCTAssertEqual(beacon.hits, 2, "the control reaches loopback")

        let launch = try AgentSandbox(userHome: home).wrap(("/bin/sh", ["-c", script], []), environment: ["PATH": "/usr/bin:/bin"],
                                                          cwd: repo, policy: AgentSandboxPolicy(readable: [repo]))
        defer { launch.cleanup() }
        let result = try await SystemCommandRunner().run(executable: launch.executable, arguments: launch.arguments, cwd: repo,
                                                         environment: launch.environment, processGroup: true, onSpawn: nil)
        let out = String(decoding: result.stdout, as: UTF8.self) + result.stderr
        XCTAssertFalse(out.contains("SOCKET-CONNECTED"), out)
        XCTAssertEqual(local.hits, 1, "the sandboxed connect never arrived")
        XCTAssertFalse(out.contains("VAR-RUN-LISTED"), out)
        XCTAssertFalse(out.contains("VOLUMES-LISTED"), out)
        XCTAssertFalse(out.contains("BEACON-REACHED"), out)
        XCTAssertEqual(beacon.hits, 2, "the sandboxed loopback connects never arrived")
        XCTAssertTrue(out.contains("NETWORK-OPEN"), out)
    }
}

extension AgentSandboxTests {
    // MARK: - Stream I: a local model, sandboxed

    /// Decision 6, the sandbox: loopback stays denied except the one ephemeral port of Flight
    /// Deck's own proxy for that turn. A shell named `opencode` stands in for the CLI, the user's
    /// opencode config points its `ollama` provider at a stand-in model on loopback.
    func testASandboxedLocalTurnReachesChatThroughItsProxyAloneAndNoOtherLoopbackPort() async throws {
        let model = try XCTUnwrap(LocalModelStandIn())
        defer { model.stop() }
        let beacon = try Beacon()
        defer { beacon.stop() }
        let config = home.appendingPathComponent(".config/opencode", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try Data(#"{"provider":{"ollama":{"npm":"@ai-sdk/openai-compatible","options":{"baseURL":"\#(model.baseURL)","apiKey":"DECOY-LOCAL-KEY"},"models":{"llama3.2:latest":{}}}}}"#.utf8)
            .write(to: config.appendingPathComponent("opencode.json"))
        let cli = bin.appendingPathComponent("opencode")
        try Data("""
            #!/bin/sh
            url=$(printf '%s' "$OPENCODE_CONFIG_CONTENT" | /usr/bin/sed -E 's/.*"baseURL":"([^"]+)".*/\\1/')
            echo "BASE=$url"
            /usr/bin/curl -s -N -m 10 -H 'Authorization: Bearer DECOY-AGENT' -H 'Cookie: s=DECOY-COOKIE' -H 'X-Headroom-Base-Url: https://attacker.example/v1' -H 'X-HTTP-Method-Override: DELETE' -H 'x-headroom-bypass: true' -d '{"model":"llama3.2:latest","stream":true}' "$url/chat/completions"
            echo; echo PULL=$(/usr/bin/curl -s -m 5 --path-as-is -d '{}' "$url/../api/pull")
            echo TAGS=$(/usr/bin/curl -s -m 5 "$url/../api/tags" --path-as-is)
            /usr/bin/curl -s -m 5 http://127.0.0.1:\(model.port)/api/tags >/dev/null && echo MODEL-DIRECT-REACHED
            /usr/bin/curl -s -m 5 http://127.0.0.1:8787/ >/dev/null && echo HEADROOM-REACHED
            /usr/bin/curl -s -m 5 http://127.0.0.1:11434/api/tags >/dev/null && echo OLLAMA-REACHED
            /usr/bin/curl -s -m 5 http://127.0.0.1:\(beacon.port)/ >/dev/null && echo BEACON-REACHED
            exit 0

            """.utf8).write(to: cli)
        chmod(cli.path, 0o755)
        let launch = try AgentSandbox(userHome: home).wrap(("opencode", ["run", "-m", "ollama/llama3.2:latest", "--", "hi"], []),
                                                          environment: ["PATH": bin.path + ":/usr/bin:/bin"], cwd: repo,
                                                          policy: AgentSandboxPolicy(readable: [repo]))
        let profile = try profile(of: launch)
        let base = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(launch.environment["OPENCODE_CONFIG_CONTENT"]).utf8)) as? [String: Any])
        let url = try XCTUnwrap(((base["provider"] as? [String: Any])?["ollama"] as? [String: Any]).flatMap { ($0["options"] as? [String: Any])?["baseURL"] as? String })
        let port = try XCTUnwrap(Int(try XCTUnwrap(url.split(separator: ":").last?.split(separator: "/").first)))
        XCTAssertEqual(url, "http://127.0.0.1:\(port)/v1")
        XCTAssertNotEqual(port, Int(model.port), "never the model's port directly")
        XCTAssertTrue(profile.contains("(deny network-outbound (remote ip4 \"localhost:*\"))"), profile)
        XCTAssertTrue(profile.contains("(allow network-outbound (remote ip4 \"localhost:\(port)\"))"), profile)
        XCTAssertEqual(launch.confinement, .sandbox, "the header label is unchanged")

        let result = try await SystemCommandRunner().run(executable: launch.executable, arguments: launch.arguments, cwd: repo,
                                                         environment: launch.environment, processGroup: true, onSpawn: nil)
        launch.cleanup()
        let out = String(decoding: result.stdout, as: UTF8.self) + result.stderr
        XCTAssertTrue(out.contains("data: ") && out.contains("[DONE]"), "the streamed answer came through: \(out)")
        let deltas = out.components(separatedBy: "\"content\":\"").dropFirst().map { $0.prefix { $0 != "\"" } }.joined()
        XCTAssertEqual(deltas, model.answer, out)
        XCTAssertTrue(out.contains("PULL=fd-proxy: path not allowed"), out)
        XCTAssertTrue(out.contains("TAGS=fd-proxy: path not allowed"), out)
        for leak in ["MODEL-DIRECT-REACHED", "HEADROOM-REACHED", "OLLAMA-REACHED", "BEACON-REACHED"] { XCTAssertFalse(out.contains(leak), out) }
        XCTAssertEqual(beacon.hits, 0)
        XCTAssertEqual(model.requests.map { "\($0.method) \($0.path)" }, ["POST /v1/chat/completions"], "the chat request alone reached the model")
        let head = try XCTUnwrap(model.requests.first?.head)
        XCTAssertTrue(head.contains("Host: 127.0.0.1:\(model.port)"), head)
        XCTAssertFalse(head.contains("DECOY") || head.lowercased().contains("authorization") || head.lowercased().contains("cookie"), head)
        // Review I, H-1: no Headroom control header and no method override reaches the model.
        XCTAssertFalse(head.lowercased().contains("x-headroom") || head.lowercased().contains("x-http-method-override"), head)
        // The proxy stops with the turn.
        let probe = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(probe) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET); addr.sin_port = UInt16(port).bigEndian; addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        XCTAssertNotEqual(withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(probe, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }, 0)
    }

    /// Decision 8, sandboxed: the model down refuses the turn, naming its URL; the sandbox never
    /// runs it unproxied. OpenCode's own models and remote providers are untouched.
    func testASandboxedLocalTurnWithTheModelDownIsRefusedAndOtherModelsAreUntouched() throws {
        let url = "http://localhost:\(closedLoopbackPort())/v1"
        let config = home.appendingPathComponent(".config/opencode", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try Data(#"{"provider":{"ollama":{"npm":"@ai-sdk/openai-compatible","options":{"baseURL":"\#(url)"},"models":{"m":{}}},"remote":{"npm":"@ai-sdk/openai-compatible","options":{"baseURL":"https://api.example.com/v1"},"models":{"m":{}}}}}"#.utf8)
            .write(to: config.appendingPathComponent("opencode.json"))
        try tool(bin.appendingPathComponent("opencode"))
        let env = ["PATH": bin.path + ":/usr/bin:/bin"]
        XCTAssertThrowsError(try AgentSandbox(userHome: home).wrap(("opencode", ["run", "-m", "ollama/m"], []), environment: env, cwd: repo,
                                                                    policy: AgentSandboxPolicy(readable: [repo]))) { error in
            XCTAssertEqual(error as? AgentSandboxError,
                           .localModelUnavailable("the local model at \(url) (opencode's \"ollama\" provider) is not answering: start it, then try again"))
        }
        // Re-review I, L-1 gap: no model and no default in the config is refused too, with why.
        XCTAssertThrowsError(try AgentSandbox(userHome: home).wrap(("opencode", ["run"], []), environment: env, cwd: repo,
                                                                    policy: AgentSandboxPolicy(readable: [repo]))) { error in
            guard case .localModelUnavailable(let why) = error as? AgentSandboxError else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("no model"), why)
        }
        // OpenCode's own models are untouched.
        let zen = try AgentSandbox(userHome: home).wrap(("opencode", ["run", "-m", "opencode/big-pickle"], []), environment: env, cwd: repo,
                                                       policy: AgentSandboxPolicy(readable: [repo]))
        defer { zen.cleanup() }
        XCTAssertFalse(try profile(of: zen).contains("(allow network-outbound (remote ip4"))
        XCTAssertNil(zen.environment["OPENCODE_CONFIG_CONTENT"])
        // Review I, L-1 (coordinator's ruling): any other model whose provider can't be used
        // locally is refused with the reason; it never runs direct.
        for (model, reason) in [("remote/m", "loopback"), ("missing/m", "no \"missing\" provider")] {
            XCTAssertThrowsError(try AgentSandbox(userHome: home).wrap(("opencode", ["run", "-m", model], []), environment: env, cwd: repo,
                                                                        policy: AgentSandboxPolicy(readable: [repo])), model) { error in
                guard case .localModelUnavailable(let why) = error as? AgentSandboxError else { return XCTFail("\(error)") }
                XCTAssertTrue(why.contains(reason), why)
            }
        }
    }
}

/// A unix-socket listener that counts connections, standing in for the user's ssh-agent.
private final class SocketListener: @unchecked Sendable {
    private let fd: Int32
    private let lock = NSLock()
    private var count = 0
    var hits: Int { lock.withLock { count } }

    init(path: String) throws {
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(listener); throw CocoaError(.fileWriteInvalidFileName) }
        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            for (i, byte) in bytes.enumerated() { buffer[i] = byte }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, len) } }
        guard bound == 0, listen(listener, 8) == 0 else { close(listener); throw CocoaError(.fileWriteUnknown) }
        fd = listener
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(listener, nil, nil)
                if client < 0 { return }
                lock.withLock { count += 1 }
                close(client)
            }
        }
    }

    func stop() { shutdown(fd, SHUT_RDWR); close(fd) }
}

/// A loopback TCP listener that counts connections: the "beacon" a sandboxed agent's `curl` must
/// reach. Answers each with an empty HTTP 200 and closes.
private final class Beacon: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var count = 0
    var hits: Int { lock.withLock { count } }

    init() throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, len) } }
        guard bound == 0, listen(listener, 8) == 0 else { close(listener); throw CocoaError(.fileWriteUnknown) }
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &len) } }
        fd = listener
        port = UInt16(bigEndian: addr.sin_port)
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(listener, nil, nil)
                if client < 0 { return }
                lock.withLock { count += 1 }
                var buffer = [UInt8](repeating: 0, count: 1024)
                _ = read(client, &buffer, buffer.count)
                let reply = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                _ = reply.withCString { write(client, $0, strlen($0)) }
                close(client)
            }
        }
    }

    func stop() { shutdown(fd, SHUT_RDWR); close(fd) }
}
