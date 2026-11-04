import Darwin
import XCTest
import IntakeKit

/// `AgentContainer`: every headless planning agent runs in a fresh Linux container when a
/// container runtime works (planning v2 wave 2, stream F). These check, as values, what reaches
/// `docker run`: the mounts, the environment, the image tag, the flags and each CLI's staged
/// login. `AgentContainerIntegrationTests` runs a real container.
final class AgentContainerTests: XCTestCase {
    private var root: URL!
    private var home: URL { root.appendingPathComponent("home", isDirectory: true) }
    private var repo: URL { root.appendingPathComponent("repo", isDirectory: true) }

    override func setUpWithError() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("fd-agent-container-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: try XCTUnwrap(realpath(made.path, nil).map { p in defer { free(p) }; return String(cString: p) }),
                   isDirectory: true)
        for dir in [home, repo] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    // MARK: - The image

    func testTheImageTagIsTheDockerfilesHashNeverLatest() throws {
        let tag = AgentContainer.imageTag(dockerfile: Data("FROM x\n".utf8))
        XCTAssertTrue(tag.hasPrefix("flightdeck-agent:"), tag)
        XCTAssertFalse(tag.hasSuffix(":latest"))
        XCTAssertEqual(tag.count, "flightdeck-agent:".count + 16)
        XCTAssertNotEqual(tag, AgentContainer.imageTag(dockerfile: Data("FROM y\n".utf8)), "a changed Dockerfile is a new tag")
        XCTAssertEqual(tag, AgentContainer.imageTag(dockerfile: Data("FROM x\n".utf8)))
    }

    func testTheCommittedDockerfileShipsAndPinsEveryInput() throws {
        let text = String(decoding: try XCTUnwrap(AgentContainer.dockerfile, "the Dockerfile is a resource of IntakeKit"), as: UTF8.self)
        XCTAssertTrue(text.contains("FROM debian:trixie-slim@sha256:"), "the base is pinned by digest")
        for pin in ["git=", "iptables=", "ca-certificates=", "claude-code-releases/2.1.318", "rust-v0.166.0",
                    "grok-1.0.30", "v1.18.34", "br-0.6.0", "ripgrep-15.2.0"] {
            XCTAssertTrue(text.contains(pin), "pinned: \(pin)")
        }
        XCTAssertEqual(text.components(separatedBy: "sha256sum -c").count, text.components(separatedBy: "curl -fsSL").count,
                       "every download is checked against its pinned sha256")
        for pin in ["code-mode-host:", "exec-server:"] { XCTAssertTrue(text.contains(pin), "pinned: \(pin)") }
        XCTAssertTrue(text.contains("install -m 0711 claude"), "the CLIs are execute-only, so non-dumpable")
        XCTAssertTrue(text.contains("--landlock-access fs") && text.contains("/run/fd-live"), "tools can't read the login")
        XCTAssertFalse(text.contains(":latest"))
    }

    // MARK: - Mounts

    func testTheRepoIsReadOnlyTheWritableFoldersReadWriteAndBothKeepTheirHostPaths() throws {
        let mounts = try AgentContainer.mounts(readable: ["/Users/u/Projects/app", "/Users/u/Library/FD/intakes/1/ws"],
                                               writable: ["/Users/u/Library/FD/intakes/1/visuals/v/draft"],
                                               scratch: "/private/var/folders/x/T/fd-agent-1", agentHome: "/Users/u/Library/FD/agent-homes/k",
                                               logins: [], userHome: "/Users/u")
        XCTAssertEqual(mounts, [
            AgentMount(source: "/Users/u/Library/FD/agent-homes/k", target: "/home/agent", readOnly: false),
            AgentMount(source: "/Users/u/Library/FD/intakes/1/visuals/v/draft", target: "/Users/u/Library/FD/intakes/1/visuals/v/draft", readOnly: false),
            AgentMount(source: "/Users/u/Library/FD/intakes/1/ws", target: "/Users/u/Library/FD/intakes/1/ws", readOnly: true),
            AgentMount(source: "/Users/u/Projects/app", target: "/Users/u/Projects/app", readOnly: true),
            AgentMount(source: "/private/var/folders/x/T/fd-agent-1", target: "/private/var/folders/x/T/fd-agent-1", readOnly: false),
        ])
    }

    func testOverlappingFoldersMountOnceWithTheStrongerAccess() throws {
        let mounts = try AgentContainer.mounts(readable: ["/w/repo", "/w/repo/sub", "/w/draft", "/w/draft/inner"],
                                               writable: ["/w/draft", "/w/repo/out"], scratch: "/s", agentHome: "/h",
                                               logins: [], userHome: "/Users/u")
        let byTarget = Dictionary(uniqueKeysWithValues: mounts.map { ($0.target, $0.readOnly) })
        XCTAssertEqual(byTarget["/w/repo"], true)
        XCTAssertNil(byTarget["/w/repo/sub"], "inside a read-only mount already")
        XCTAssertEqual(byTarget["/w/draft"], false, "a folder both readable and writable is writable")
        XCTAssertNil(byTarget["/w/draft/inner"], "inside a writable mount already")
        XCTAssertEqual(byTarget["/w/repo/out"], false, "a writable folder inside the read-only repo is its own mount")
        XCTAssertEqual(Set(mounts.map(\.target)).count, mounts.count, "docker refuses a duplicate mount point")
    }

    func testAFolderThatWouldExposeTheHomeOrTheDiskIsRefused() {
        for bad in ["/", "/Users", "/Users/u", "/Users/u/"] {
            XCTAssertThrowsError(try AgentContainer.mounts(readable: [bad], writable: [], scratch: "/s", agentHome: "/h",
                                                           logins: [], userHome: "/Users/u"), bad) { error in
                guard case AgentContainerError.refusedMount = error else { return XCTFail("\(error)") }
            }
        }
        XCTAssertThrowsError(try AgentContainer.mounts(readable: ["/w/repo"], writable: ["/Users/u"], scratch: "/s", agentHome: "/h",
                                                       logins: [], userHome: "/Users/u"))
    }

    func testAMountArgumentQuotesAPathWithACommaOrQuote() {
        XCTAssertEqual(AgentMount(source: "/a b", target: "/a b", readOnly: true).argument, "type=bind,src=/a b,dst=/a b,readonly")
        XCTAssertEqual(AgentMount(source: "/a,b", target: "/c\"d", readOnly: false).argument,
                       "type=bind,\"src=/a,b\",\"dst=/c\"\"d\"")
    }

    // MARK: - Environment

    func testTheEnvironmentIsTheSandboxAllowListWithContainerPathsForEveryHome() {
        let env = AgentContainer.environment([
            "PATH": "/Users/u/.local/bin:/usr/bin", "HOME": "/Users/u/.grok", "TMPDIR": "/var/folders/x/T/",
            "CLAUDE_CONFIG_DIR": "/Users/u/.claude-work", "CODEX_HOME": "/Users/u/.codex", "GROK_HOME": "/Users/u/.grok",
            "XDG_DATA_HOME": "/Users/u/Library/FD/accounts/a", "GROK_MEMORY": "0", "OPENCODE_CONFIG_CONTENT": "{}",
            "SSH_AUTH_SOCK": "/private/var/run/x/Listeners", "NPM_TOKEN": "x", "ANTHROPIC_API_KEY": "x",
            "DEVELOPER_DIR": "/Applications/Xcode.app", "xcrun_db": "/s/xcrun_db", "LANG": "en_US.UTF-8",
            "FLIGHT_DECK_CALLER": "thread-agent:none", "RANDOM_THING": "y",
        ])
        XCTAssertEqual(env["HOME"], "/home/agent")
        XCTAssertEqual(env["PATH"], "/opt/fd/bin:/usr/local/bin:/usr/bin:/bin")
        XCTAssertEqual(env["TMPDIR"], "/tmp")
        XCTAssertEqual(env["USER"], "agent")
        XCTAssertEqual(env["CLAUDE_CONFIG_DIR"], "/home/agent/.claude")
        XCTAssertEqual(env["CODEX_HOME"], "/home/agent/.codex")
        XCTAssertEqual(env["GROK_HOME"], "/home/agent/.grok")
        XCTAssertEqual(env["XDG_DATA_HOME"], "/home/agent/.local/share")
        XCTAssertEqual(env["XDG_CONFIG_HOME"], "/home/agent/.config")
        XCTAssertEqual(env["GROK_MEMORY"], "0", "a CLI's own isolation settings stay")
        XCTAssertEqual(env["OPENCODE_CONFIG_CONTENT"], "{}")
        XCTAssertEqual(env["LANG"], "en_US.UTF-8")
        XCTAssertEqual(env["FLIGHT_DECK_CALLER"], "thread-agent:none")
        for gone in ["SSH_AUTH_SOCK", "NPM_TOKEN", "ANTHROPIC_API_KEY", "DEVELOPER_DIR", "xcrun_db", "RANDOM_THING"] {
            XCTAssertNil(env[gone], gone)
        }
        XCTAssertFalse(env.values.contains { $0.contains("/Users/u/.") }, "no Mac home path survives: \(env)")
    }

    // MARK: - docker run

    func testTheRunIsFreshRemovedConfinedAndLabelledAsFlightDecks() {
        let args = AgentContainer.runArguments(name: "fd-agent-1", image: "flightdeck-agent:0123456789abcdef", cwd: "/w/repo",
                                               mounts: [AgentMount(source: "/w/repo", target: "/w/repo", readOnly: true)],
                                               environment: ["HOME": "/home/agent"], runnerPID: 42,
                                               command: ["claude", "-p", "hi"])
        XCTAssertEqual(Array(args.prefix(2)), ["run", "--rm"])
        XCTAssertEqual(Array(args.suffix(4)), ["flightdeck-agent:0123456789abcdef", "claude", "-p", "hi"])
        func pair(_ flag: String, _ value: String) -> Bool {
            zip(args, args.dropFirst()).contains { $0 == flag && $1 == value }
        }
        XCTAssertTrue(pair("--name", "fd-agent-1"))
        XCTAssertTrue(pair("--label", "dev.flightdeck.agent=1"))
        XCTAssertTrue(pair("--label", "dev.flightdeck.agent.runner=42"))
        XCTAssertTrue(pair("--cap-drop", "ALL"))
        XCTAssertEqual(Set(zip(args, args.dropFirst()).filter { $0.0 == "--cap-add" }.map(\.1)),
                       ["NET_ADMIN", "SETUID", "SETGID", "SETPCAP"], "only what the firewall and the drop to `agent` need")
        XCTAssertTrue(pair("--security-opt", "no-new-privileges"))
        XCTAssertTrue(pair("--network", "bridge"))
        XCTAssertTrue(pair("--pull", "never"))
        XCTAssertTrue(pair("--sysctl", "net.ipv6.conf.all.disable_ipv6=1"))
        XCTAssertTrue(pair("-w", "/w/repo"))
        XCTAssertTrue(pair("-e", "HOME=/home/agent"))
        XCTAssertTrue(pair("--mount", "type=bind,src=/w/repo,dst=/w/repo,readonly"))
        XCTAssertTrue(args.contains("--init") && args.contains("--read-only"))
        XCTAssertFalse(args.contains { $0.hasPrefix("--privileged") || $0 == "host" || $0.contains("docker.sock") })
        XCTAssertFalse(args.contains("-i") || args.contains("-t"))
    }

    // MARK: - Logins

    func testClaudesKeychainItemIsTheOneTheCLIUses() {
        XCTAssertEqual(AgentLogin.claudeService(configDirectory: nil), "Claude Code-credentials")
        // sha256("/Users/me/.claude-radify") begins 2b48ab14 (measured against the keychain).
        XCTAssertEqual(AgentLogin.claudeService(configDirectory: "/Users/me/.claude-radify"), "Claude Code-credentials-2b48ab14")
    }

    func testEachLoginLosesItsRefreshTokenSoALeakExpires() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let soon = now.addingTimeInterval(3 * 3600)
        func object(_ data: Data) throws -> [String: Any] { try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]) }

        let claude = try AgentLogin.withoutRefresh(.claude, Data("""
            {"claudeAiOauth":{"accessToken":"A","refreshToken":"R","expiresAt":\(Int(soon.timeIntervalSince1970 * 1000)),\
            "refreshTokenExpiresAt":1,"scopes":["s"]}}
            """.utf8), now: now)
        let oauth = try XCTUnwrap(try object(claude)["claudeAiOauth"] as? [String: Any])
        XCTAssertEqual(oauth["accessToken"] as? String, "A")
        XCTAssertNil(oauth["refreshToken"]); XCTAssertNil(oauth["refreshTokenExpiresAt"])

        let jwt = "x." + Data("{\"exp\":\(Int(soon.timeIntervalSince1970))}".utf8).base64EncodedString()
            .replacingOccurrences(of: "=", with: "") + ".y"
        let codex = try AgentLogin.withoutRefresh(.codex, Data("""
            {"auth_mode":"chatgpt","tokens":{"access_token":"\(jwt)","refresh_token":"R","id_token":"I","account_id":"a"}}
            """.utf8), now: now)
        let tokens = try XCTUnwrap(try object(codex)["tokens"] as? [String: Any])
        XCTAssertEqual(tokens["access_token"] as? String, jwt)
        XCTAssertEqual(tokens["refresh_token"] as? String, "", "emptied: codex sends no bearer without the field")

        let grok = try AgentLogin.withoutRefresh(.grok, Data("""
            {"https://auth.x.ai::c":{"key":"K","refresh_token":"R","expires_at":"2033-05-18T06:33:20.000000Z"}}
            """.utf8), now: now)
        let entry = try XCTUnwrap(try object(grok).values.first as? [String: Any])
        XCTAssertEqual(entry["key"] as? String, "K"); XCTAssertNil(entry["refresh_token"])

        let agy = try AgentLogin.withoutRefresh(.gemini, Data("""
            {"token":{"access_token":"A","refresh_token":"R","expiry":"2033-05-18T06:33:20.000000-00:00"}}
            """.utf8), now: now)
        let token = try XCTUnwrap(try object(agy)["token"] as? [String: Any])
        XCTAssertEqual(token["access_token"] as? String, "A"); XCTAssertNil(token["refresh_token"])
        XCTAssertFalse(String(decoding: claude + codex + grok + agy, as: UTF8.self).contains("\"R\""))
    }

    func testALoginAboutToExpireIsNotStagedSoTheTurnRunsWhereTheCLICanRefreshIt() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let late = Int(now.addingTimeInterval(5 * 60).timeIntervalSince1970 * 1000)
        XCTAssertThrowsError(try AgentLogin.withoutRefresh(.claude, Data("""
            {"claudeAiOauth":{"accessToken":"A","refreshToken":"R","expiresAt":\(late)}}
            """.utf8), now: now)) { error in
            guard case AgentContainerError.loginUnavailable(.claude, let why) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("expires"), why)
        }
        XCTAssertThrowsError(try AgentLogin.withoutRefresh(.claude, Data("{\"claudeAiOauth\":{\"accessToken\":\"\"}}".utf8), now: now))
        XCTAssertThrowsError(try AgentLogin.withoutRefresh(.codex, Data("not json".utf8), now: now))
    }

    func testStagingWritesOnlyThisCLIsLoginAndAManifestIntoAPrivateFolder() throws {
        let codexHome = home.appendingPathComponent(".codex", isDirectory: true)
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        let exp = Int(Date().addingTimeInterval(3600 * 24).timeIntervalSince1970)
        let jwt = "x." + Data("{\"exp\":\(exp)}".utf8).base64EncodedString().replacingOccurrences(of: "=", with: "") + ".y"
        try Data("{\"tokens\":{\"access_token\":\"\(jwt)\",\"refresh_token\":\"DECOY-REFRESH\"}}".utf8)
            .write(to: codexHome.appendingPathComponent("auth.json"))
        let folder = root.appendingPathComponent("login", isDirectory: true)
        let login = AgentLogin(keychain: { _ in XCTFail("codex never reads the keychain"); return nil }, userHome: home.path)
        let staged = try login.stage(.codex, environment: ["CODEX_HOME": codexHome.path], arguments: [], into: folder)
        XCTAssertEqual(staged, [AgentLogin.Staged(name: "auth.json", target: "/home/agent/.codex/auth.json")])
        var info = stat()
        XCTAssertEqual(stat(folder.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
        XCTAssertEqual(stat(folder.appendingPathComponent("auth.json").path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        let written = try String(contentsOf: folder.appendingPathComponent("auth.json"), encoding: .utf8)
        XCTAssertFalse(written.contains("DECOY-REFRESH"))
        XCTAssertTrue(written.contains(jwt))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["auth.json", "manifest"])
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("manifest"), encoding: .utf8),
                       "auth.json\t/home/agent/.codex/auth.json\n", "what fd-agent-init reads")
    }

    func testOpenCodeWithNoLoginFileStagesNothingAndGetsOnlyItsModelsProvider() throws {
        let login = AgentLogin(keychain: { _ in nil }, userHome: home.path)
        XCTAssertEqual(try login.stage(.opencode, environment: [:], arguments: ["-m", "opencode/big-pickle"],
                                       into: root.appendingPathComponent("login", isDirectory: true)), [])
        let data = home.appendingPathComponent(".local/share/opencode", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try Data("{\"opencode\":{\"type\":\"api\",\"key\":\"K1\"},\"openai\":{\"type\":\"api\",\"key\":\"DECOY-OTHER\"}}".utf8)
            .write(to: data.appendingPathComponent("auth.json"))
        let folder = root.appendingPathComponent("login2", isDirectory: true)
        let staged = try login.stage(.opencode, environment: [:], arguments: ["-m", "opencode/big-pickle"], into: folder)
        XCTAssertEqual(staged.map(\.target), ["/home/agent/.local/share/opencode/auth.json"])
        let written = try String(contentsOf: folder.appendingPathComponent("auth.json"), encoding: .utf8)
        XCTAssertTrue(written.contains("K1")); XCTAssertFalse(written.contains("DECOY-OTHER"))
    }

    func testClaudeReadsTheKeychainItemForItsConfigDirectory() throws {
        let exp = Int(Date().addingTimeInterval(3600 * 5).timeIntervalSince1970 * 1000)
        let asked = LockedList()
        let login = AgentLogin(keychain: { service in
            asked.append(service)
            return Data("{\"claudeAiOauth\":{\"accessToken\":\"A\",\"refreshToken\":\"DECOY-REFRESH\",\"expiresAt\":\(exp)}}".utf8)
        }, userHome: home.path)
        let folder = root.appendingPathComponent("login", isDirectory: true)
        let staged = try login.stage(.claude, environment: ["CLAUDE_CONFIG_DIR": "/Users/me/.claude-radify"], arguments: [], into: folder)
        XCTAssertEqual(asked.items, ["Claude Code-credentials-2b48ab14"])
        XCTAssertEqual(staged.map(\.target), ["/home/agent/.claude/.credentials.json"])
        XCTAssertFalse(try String(contentsOf: folder.appendingPathComponent(".credentials.json"), encoding: .utf8).contains("DECOY-REFRESH"))
    }

    func testAMissingLoginIsAReasonNotACrash() {
        let login = AgentLogin(keychain: { _ in nil }, userHome: home.path)
        XCTAssertThrowsError(try login.stage(.claude, environment: [:], arguments: [],
                                             into: root.appendingPathComponent("l", isDirectory: true))) { error in
            guard case AgentContainerError.loginUnavailable(.claude, _) = error else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try login.stage(.grok, environment: ["GROK_HOME": home.appendingPathComponent(".grok").path],
                                             arguments: [], into: root.appendingPathComponent("l2", isDirectory: true)))
    }

    // MARK: - Choosing

    private func sandbox(_ runtime: AgentContainerRuntime) -> AgentSandbox {
        AgentSandbox(userHome: home, tempRoot: root.appendingPathComponent("tmp"),
                     container: AgentContainer(runtime: runtime, homesRoot: root.appendingPathComponent("homes")))
    }

    /// A stand-in `docker`: `version` exits `versionStatus`, `image inspect` fails (no image),
    /// `build` waits on a file that never comes, so the build stays running for the test.
    private func fakeDocker(versionStatus: Int) throws -> String {
        let path = root.appendingPathComponent("docker").path
        try Data("""
            #!/bin/sh
            case "$1" in
              version) exit \(versionStatus) ;;
              build) i=0; while [ $i -lt 100 ] && [ ! -f \(root.path)/never ]; do sleep 0.1; i=$((i+1)); done; exit 1 ;;
              *) exit 1 ;;
            esac
            """.utf8).write(to: URL(fileURLWithPath: path))
        chmod(path, 0o755)
        return path
    }

    private func confined(_ sandbox: AgentSandbox) async throws -> AgentLaunch {
        try await sandbox.confine(("sh", ["-c", "true"], []), environment: ["PATH": "/bin:/usr/bin"], cwd: repo,
                                  policy: AgentSandboxPolicy(readable: [repo]))
    }

    /// Why `sandbox` refused to run the agent, or a failure if it ran it anywhere.
    private func refusal(_ sandbox: AgentSandbox) async -> String {
        do {
            let launch = try await confined(sandbox)
            launch.cleanup()
            XCTFail("ran \(launch.confinement.label)")
            return ""
        } catch let error as AgentSandboxError {
            guard case .containerUnavailable(let why) = error else { XCTFail("\(error)"); return "" }
            return why
        } catch { XCTFail("\(error)"); return "" }
    }

    /// No runtime installed (no docker command, no runtime socket): the sandbox, with the reason.
    func testWithNoContainerRuntimeInstalledTheAgentRunsSandboxedAndTheLaunchSaysWhy() async throws {
        let launch = try await confined(sandbox(AgentContainerRuntime(docker: root.appendingPathComponent("no-docker").path, sockets: [])))
        defer { launch.cleanup() }
        XCTAssertEqual(launch.confinement, .sandbox)
        XCTAssertEqual(launch.executable, AgentSandbox.defaultExecPath)
        XCTAssertEqual(launch.confinementNote, "no container runtime (docker or OrbStack) is installed")
    }

    /// Re-review 3 N-2b: a runtime that is installed but not answering refuses the agent; the
    /// sandbox can't keep it off the runtime's bridge network.
    func testAnInstalledRuntimeThatIsNotAnsweringRefusesTheAgent() async throws {
        let runtime = AgentContainerRuntime(docker: try fakeDocker(versionStatus: 1), sockets: [])
        let refusing = sandbox(runtime)
        let whyStopped = await refusal(refusing)
        XCTAssertTrue(whyStopped.contains("installed but not answering: start it"), whyStopped)
        // Only its socket left, no docker command: still installed, still refused.
        let socket = root.appendingPathComponent("docker.sock").path
        FileManager.default.createFile(atPath: socket, contents: nil)
        let socketOnly = sandbox(AgentContainerRuntime(docker: root.appendingPathComponent("no-docker").path, sockets: [socket]))
        let whySocketOnly = await refusal(socketOnly)
        XCTAssertTrue(whySocketOnly.contains("installed"), whySocketOnly)
    }

    /// The image missing (first use or a changed Dockerfile): its build starts, and the agent is
    /// refused, with the build in the reason, until it is done. Never the sandbox.
    func testWhileTheImageBuildsTheAgentIsRefusedWithTheBuildInTheReason() async throws {
        let runtime = AgentContainerRuntime(docker: try fakeDocker(versionStatus: 0), dockerfile: Data("FROM x\n".utf8),
                                            stateFolder: root.appendingPathComponent("image"), sockets: [])
        let building = sandbox(runtime)
        let whyBuilding = await refusal(building)
        XCTAssertTrue(whyBuilding.contains("building its agent container image"), whyBuilding)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: root.appendingPathComponent("never").path, contents: nil)
    }

    // MARK: - The record

    func testRecordsWrittenBeforeContainersStillLoad() throws {
        let turn = try IntakeJSON.decoder.decode(ThreadTurn.self, from: Data("""
            {"seq":1,"messageID":"m","actions":[],"errors":[],"checkpoint":1,"startedAt":"2026-11-01T00:00:00Z"}
            """.utf8))
        XCTAssertNil(turn.confinement)
        let run = try IntakeJSON.decoder.decode(RunRecord.self, from: Data(#"{"started":"2026-11-01T00:00:00Z"}"#.utf8))
        XCTAssertNil(run.confinement)
        var ran = turn
        ran.confinement = .sandbox
        ran.confinementNote = "no container runtime (docker or OrbStack) is installed"
        XCTAssertEqual(try IntakeJSON.decoder.decode(ThreadTurn.self, from: IntakeJSON.encoder.encode(ran)), ran)
    }

    func testTheConfinementReadsAsTheHeaderSaysIt() throws {
        XCTAssertEqual(AgentConfinement.container.label, "in a container")
        XCTAssertEqual(AgentConfinement.sandbox.label, "sandboxed")
        XCTAssertEqual(String(decoding: try JSONEncoder().encode(AgentConfinement.container), as: UTF8.self), "\"container\"")
    }
}

final class LockedList: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func append(_ item: String) { lock.lock(); stored.append(item); lock.unlock() }
    var items: [String] { lock.lock(); defer { lock.unlock() }; return stored }
}
