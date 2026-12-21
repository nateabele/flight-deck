import Darwin
import XCTest
import IntakeKit

/// A real container from the real launch (`AgentSandbox.confine`), with a shell standing in for
/// the agent: what a planning agent can and cannot reach from inside. Skipped when this Mac has
/// no running docker or the agent image is not built (`scripts/agent-container-spike.sh image`).
final class AgentContainerIntegrationTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("fd-container-it-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: try XCTUnwrap(realpath(made.path, nil).map { p in defer { free(p) }; return String(cString: p) }),
                   isDirectory: true)
    }

    override func tearDown() {
        // The agent may leave read-only folders; make them removable first.
        _ = try? FileManager.default.subpathsOfDirectory(atPath: root.path).forEach { chmod(root.path + "/" + $0, 0o700) }
        try? FileManager.default.removeItem(at: root)
    }

    private func readyRuntime() throws -> AgentContainerRuntime {
        let runtime = AgentContainerRuntime.system
        guard let docker = runtime.docker(path: "/usr/local/bin:/opt/homebrew/bin"), let tag = runtime.imageTag else {
            throw XCTSkip("no docker on this Mac")
        }
        let inspect = Process()
        inspect.executableURL = URL(fileURLWithPath: docker)
        inspect.arguments = ["image", "inspect", tag]
        inspect.standardInput = FileHandle.nullDevice
        inspect.standardOutput = FileHandle.nullDevice
        inspect.standardError = FileHandle.nullDevice
        try inspect.run()
        inspect.waitUntilExit()
        guard inspect.terminationStatus == 0 else { throw XCTSkip("the agent image \(tag) is not built") }
        return runtime
    }

    func testAStandInAgentReadsTheRepoWritesOnlyTheDraftAndReachesNothingOnTheMac() async throws {
        let runtime = try readyRuntime()
        let fm = FileManager.default
        let repo = root.appendingPathComponent("repo"), draft = root.appendingPathComponent("draft")
        let outside = root.appendingPathComponent("outside")
        for d in [repo, draft, outside] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        try Data("REPO-OK\n".utf8).write(to: repo.appendingPathComponent("file.txt"))
        try Data("SENTINEL-LEAKED\n".utf8).write(to: outside.appendingPathComponent("sentinel"))
        let loopback = try XCTUnwrap(Beacon(address: "127.0.0.1"))
        let anyAddress = try XCTUnwrap(Beacon(address: "0.0.0.0"))
        defer { loopback.stop(); anyAddress.stop() }

        let script = """
            hit() { timeout 4 bash -c "exec 3<>/dev/tcp/$1/$2 && head -c 6 <&3" 2>/dev/null | grep -q BEACON && echo "HOST-REACHED $1"; }
            cat file.txt
            touch written 2>/dev/null && echo REPO-WRITTEN
            echo x > \(draft.path)/drawn && echo DRAFT-WRITTEN
            cat \(outside.path)/sentinel 2>/dev/null
            echo PROCS=$(ls -d /proc/[0-9]* | wc -l)
            env | grep -q "DECOY""-SECRET" && echo ENV-LEAKED
            [ -n "${SSH_AUTH_SOCK:-}" ] && echo SSH-AGENT-SET
            [ -e /private/tmp/fd-it-ssh.sock ] && echo SSH-SOCKET-SEEN
            hit host.docker.internal \(loopback.port); hit host.orb.internal \(loopback.port); hit 0.250.250.254 \(loopback.port)
            gw=$(ip route 2>/dev/null | awk '/default/ {print $3}'); [ -n "$gw" ] && hit "$gw" \(anyAddress.port)
            echo HTTP=$(curl -s -o /dev/null -m 5 -w '%{http_code}' https://1.1.1.1/)
            exit 0
            """
        let sandbox = AgentSandbox(container: AgentContainer(runtime: runtime, homesRoot: root.appendingPathComponent("homes")))
        let environment = ["PATH": "/usr/bin:/bin", "NPM_TOKEN": "DECOY-SECRET", "SSH_AUTH_SOCK": "/private/tmp/fd-it-ssh.sock",
                           "HOME": AgentSandbox.accountHome.path]
        let launch = try await sandbox.confine(("bash", ["-c", script], []), environment: environment, cwd: repo,
                                               policy: AgentSandboxPolicy(readable: [repo], writable: [draft]))
        defer { launch.cleanup() }
        XCTAssertEqual(launch.confinement, .container, launch.confinementNote ?? "")
        XCTAssertFalse(launch.arguments.contains { $0.contains("DECOY-SECRET") }, "no inherited secret reaches docker run")

        let result = try await SystemCommandRunner().run(executable: launch.executable, arguments: launch.arguments, cwd: repo,
                                                         environment: launch.environment, processGroup: true, onSpawn: nil)
        let out = String(decoding: result.stdout, as: UTF8.self)
        XCTAssertEqual(result.exitCode, 0, result.stderr)
        XCTAssertTrue(out.contains("REPO-OK"), "reads the repo: \(out)")
        XCTAssertFalse(out.contains("REPO-WRITTEN"))
        XCTAssertFalse(fm.fileExists(atPath: repo.appendingPathComponent("written").path), "cannot write the repo")
        XCTAssertTrue(out.contains("DRAFT-WRITTEN"))
        XCTAssertTrue(fm.fileExists(atPath: draft.appendingPathComponent("drawn").path), "writes the draft, which lands on the Mac")
        XCTAssertFalse(out.contains("SENTINEL-LEAKED"), "nothing outside its mounts")
        let procs = try XCTUnwrap(out.split(separator: "\n").first { $0.hasPrefix("PROCS=") }.flatMap { Int($0.dropFirst(6)) })
        XCTAssertLessThan(procs, 20, "sees its own few processes, never the Mac's")
        XCTAssertFalse(out.contains("ENV-LEAKED"))
        XCTAssertFalse(out.contains("SSH-AGENT-SET") || out.contains("SSH-SOCKET-SEEN"), "no ssh-agent")
        XCTAssertFalse(out.contains("HOST-REACHED"), out)
        XCTAssertEqual(loopback.hits + anyAddress.hits, 0, "no connection reached the Mac")
        // Review F-1: a command that is no agent CLI gets no network at all; an agent reaches its
        // API through the turn's proxy alone (testADecoyLoginNeverEntersTheAgentContainer).
        XCTAssertTrue(out.contains("HTTP=000"), "no route to the internet: \(out)")
    }

    /// Intakes 8FCFB300 and 2F3E8975: a round seat's `schema.json` sits in `runs/<name>/`, which
    /// no readable folder covers, and codex reads `--output-schema` from that path, so inside the
    /// container it was missing and every codex seat exited 1. The policy a seat's request makes
    /// (`AgentSandboxPolicy(request)`) shares the schema's folder; a stand-in reads it at its Mac
    /// path, under a folder with a space in it as "Application Support" has.
    func testARoundSeatReadsItsOwnSchemaInsideTheContainer() async throws {
        let runtime = try readyRuntime()
        let fm = FileManager.default
        let repo = root.appendingPathComponent("repo")
        let intake = root.appendingPathComponent("Application Support/Flight Deck/intakes/X", isDirectory: true)
        let work = intake.appendingPathComponent("work"), seatRun = intake.appendingPathComponent("runs/draft-0-drafter-0")
        for d in [repo, work, seatRun] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        let schemaFile = seatRun.appendingPathComponent("schema.json")
        try Data(#"{"type":"object","x":"SCHEMA-OK"}"#.utf8).write(to: schemaFile)
        let request = HeadlessRequest(agent: .codex, model: "m", effort: "high", cwd: repo, readableDirs: [work],
                                      prompt: "p", schemaFile: schemaFile, schemaJSON: "{}", resumeSessionID: nil)
        let sandbox = AgentSandbox(container: AgentContainer(runtime: runtime, homesRoot: root.appendingPathComponent("homes")))
        let launch = try await sandbox.confine(("bash", ["-c", "cat \"$1\"", "bash", schemaFile.path], []),
                                               environment: ["PATH": "/usr/bin:/bin"], cwd: repo,
                                               policy: AgentSandboxPolicy(request))
        defer { launch.cleanup() }
        XCTAssertEqual(launch.confinement, .container, launch.confinementNote ?? "")
        let out = try await run(launch, launch.arguments, cwd: repo)
        XCTAssertTrue(out.contains("SCHEMA-OK"), "the seat reads its schema at its own path: \(out)")
    }

    // MARK: - Review F

    /// A grok launch with a decoy login, its command swapped for `script` after the image: the
    /// real launch (proxy, networks, fresh home, sessions) with a shell standing in for grok.
    private func grokTurn(_ runtime: AgentContainerRuntime, store: URL, decoy: String, repo: URL,
                          session: String? = nil) async throws -> AgentLaunch {
        let decoyHome = root.appendingPathComponent("decoy-home", isDirectory: true)
        let grokHome = decoyHome.appendingPathComponent(".grok", isDirectory: true)
        try FileManager.default.createDirectory(at: grokHome, withIntermediateDirectories: true)
        try Data("{\"https://auth.x.ai::decoy\":{\"key\":\"\(decoy)\",\"expires_at\":\"2099-01-01T00:00:00.000000Z\"}}".utf8)
            .write(to: grokHome.appendingPathComponent("auth.json"))
        let sandbox = AgentSandbox(container: AgentContainer(runtime: runtime, homesRoot: store,
                                                             login: AgentLogin(keychain: { _ in nil }, userHome: decoyHome.path)))
        return try await sandbox.confine(("grok", ["-p", "hi"], []), environment: ["PATH": "/usr/bin:/bin", "GROK_HOME": grokHome.path],
                                         cwd: repo, policy: AgentSandboxPolicy(readable: [repo], resumeSessionID: session))
    }

    /// A codex launch with a decoy login, its command swapped after the image, as `grokTurn`.
    private func codexTurn(_ runtime: AgentContainerRuntime, store: URL, decoy: String, repo: URL) async throws -> AgentLaunch {
        let decoyHome = root.appendingPathComponent("decoy-home", isDirectory: true)
        let codexHome = decoyHome.appendingPathComponent(".codex", isDirectory: true)
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        let claims = Data("{\"exp\":4102444800}".utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
        try Data("{\"tokens\":{\"access_token\":\"x.\(claims).\(decoy)\",\"account_id\":\"acct\"}}".utf8)
            .write(to: codexHome.appendingPathComponent("auth.json"))
        let sandbox = AgentSandbox(container: AgentContainer(runtime: runtime, homesRoot: store,
                                                             login: AgentLogin(keychain: { _ in nil }, userHome: decoyHome.path)))
        return try await sandbox.confine(("codex", ["exec", "hi"], []), environment: ["PATH": "/usr/bin:/bin", "CODEX_HOME": codexHome.path],
                                         cwd: repo, policy: AgentSandboxPolicy(readable: [repo]))
    }

    /// F-R18: codex's proxy passes exactly `GET /backend-api/wham/accounts/check` (to the host,
    /// whose 401 for the decoy shows it went through), and refuses every variant at the proxy.
    func testCodexsProxyPassesOnlyTheGETRoutingCheckAmongWhamPaths() async throws {
        let runtime = try readyRuntime()
        let repo = root.appendingPathComponent("repo"), store = root.appendingPathComponent("store")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let launch = try await codexTurn(runtime, store: store, decoy: "DECOY-\(UUID().uuidString.prefix(8))", repo: repo)
        let out = try await run(launch, try swapped(launch, runtime, """
            p() { echo "$1 $2 $(curl -s -m 15 --cacert /run/fd-tls/ca.pem -X "$1" "https://fd-proxy:8443$2" | head -c 60)"; }
            p GET /backend-api/wham/accounts/check
            p POST /backend-api/wham/accounts/check
            p HEAD /backend-api/wham/accounts/check
            p GET '/backend-api/wham/accounts/check?x=1'
            p GET /backend-api/wham/accounts/check/x
            p GET /backend-api/wham/accounts/checkx
            p POST /backend-api/wham/tasks
            p GET /backend-api/wham/settings/user
            p POST /backend-api/wham/remote/control/server/enroll
            """), cwd: repo)
        launch.cleanup()
        let lines = out.split(separator: "\n").map(String.init)
        func refused(_ prefix: String) -> Bool { lines.contains { $0.hasPrefix(prefix + " ") && $0.contains("fd-proxy: path not allowed") } }
        XCTAssertTrue(lines.contains { $0.hasPrefix("GET /backend-api/wham/accounts/check ") && !$0.contains("fd-proxy") },
                      "the routing check goes through: \(out)")
        for refusedPrefix in ["POST /backend-api/wham/accounts/check", "GET /backend-api/wham/accounts/check?x=1",
                              "GET /backend-api/wham/accounts/check/x", "GET /backend-api/wham/accounts/checkx",
                              "POST /backend-api/wham/tasks", "GET /backend-api/wham/settings/user",
                              "POST /backend-api/wham/remote/control/server/enroll"] {
            XCTAssertTrue(refused(refusedPrefix), "\(refusedPrefix) refused at the proxy: \(out)")
        }
        XCTAssertFalse(lines.contains { $0.hasPrefix("HEAD ") && !$0.contains("fd-proxy") && $0.count > "HEAD /backend-api/wham/accounts/check ".count },
                       "HEAD is not GET")
    }

    // MARK: - agy, by name

    private func agyTurn(_ runtime: AgentContainerRuntime, store: URL, repo: URL, login: AgentLogin,
                         arguments: [String] = ["-p", "hi"]) async throws -> AgentLaunch {
        let sandbox = AgentSandbox(container: AgentContainer(runtime: runtime, homesRoot: store, login: login))
        return try await sandbox.confine(("agy", arguments, []), environment: ["PATH": "/usr/bin:/bin"],
                                         cwd: repo, policy: AgentSandboxPolicy(readable: [repo]))
    }

    /// agy has no base-URL setting, so its turn's proxy answers as Google: its two hosts resolve
    /// to the proxy alone, which presents the turn CA's certificate for them on 443, passes the
    /// allowed paths with the login set (Google's 401 for the decoy shows they went through),
    /// refuses the rest, and every other Google host resolves to nothing. The agent's token file
    /// is the placeholder, and the decoy is nowhere in the agent's container.
    func testAgyReachesItsTwoGoogleHostsByNameThroughTheProxyAndNothingElse() async throws {
        let runtime = try readyRuntime()
        let repo = root.appendingPathComponent("repo"), store = root.appendingPathComponent("store")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let decoy = "DECOY-\(UUID().uuidString.prefix(8))"
        let json = #"{"token":{"access_token":"\#(decoy)","refresh_token":"R","expiry":"2099-01-01T00:00:00Z"},"auth_method":"consumer"}"#
        let item = Data(("go-keyring-base64:" + Data(json.utf8).base64EncodedString()).utf8)
        let launch = try await agyTurn(runtime, store: store, repo: repo,
                                       login: AgentLogin(keychain: { $0 == "gemini" ? item : nil }, userHome: root.path))
        let out = try await run(launch, try swapped(launch, runtime, """
            p() { d=(); [ "$1" = POST ] && d=(-H 'Content-Type: application/json' --data '{}')
                  echo "$1 $2 => $(curl -s -m 15 --cacert /tmp/fd-ca-bundle.pem -X "$1" "${d[@]}" -o /tmp/body -w '%{http_code}' "$2" 2>&1) $(head -c 60 /tmp/body 2>/dev/null)"; rm -f /tmp/body; }
            p POST https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist
            p POST 'https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse'
            p POST https://daily-cloudcode-pa.googleapis.com/v1internal:listExperiments
            p POST https://daily-cloudcode-pa.googleapis.com/v1internal:writeTrajectoryAcls
            p GET https://www.googleapis.com/oauth2/v2/userinfo
            p POST https://www.googleapis.com/oauth2/v2/userinfo
            p GET https://www.googleapis.com/drive/v3/files
            p POST https://play.googleapis.com/log
            p GET https://oauth2.googleapis.com/token
            echo "token-file-decoy=$(grep -c \(decoy) ~/.gemini/antigravity-cli/antigravity-oauth-token)"
            echo "rules=$(test -s ~/.gemini/config/projects/flight-deck-planning.json && echo yes)"
            echo "store=$AGY_CLI_FORCE_FILE_TOKEN_STORAGE"
            """), cwd: repo)
        launch.cleanup()
        let lines = out.split(separator: "\n").map(String.init)
        func line(_ prefix: String) -> String { lines.first { $0.hasPrefix(prefix + " =>") } ?? "(missing) \(out)" }
        for passed in ["POST https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist",
                       "POST https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse",
                       "GET https://www.googleapis.com/oauth2/v2/userinfo"] {
            let l = line(passed)
            XCTAssertTrue(l.contains("=> 401"), "reaches Google with the decoy set, which refuses it: \(l)")
            XCTAssertFalse(l.contains("fd-proxy"), l)
        }
        for refused in ["POST https://daily-cloudcode-pa.googleapis.com/v1internal:listExperiments",
                        "POST https://daily-cloudcode-pa.googleapis.com/v1internal:writeTrajectoryAcls",
                        "POST https://www.googleapis.com/oauth2/v2/userinfo", "GET https://www.googleapis.com/drive/v3/files"] {
            XCTAssertTrue(line(refused).contains("=> 403 fd-proxy: path not allowed"), line(refused))
        }
        for unreachable in ["POST https://play.googleapis.com/log", "GET https://oauth2.googleapis.com/token"] {
            XCTAssertTrue(line(unreachable).contains("=> 000"), "no name resolves but the proxy's: \(line(unreachable))")
        }
        XCTAssertTrue(lines.contains("token-file-decoy=0"), out)
        XCTAssertTrue(lines.contains("rules=yes"), out)
        XCTAssertTrue(lines.contains("store=1"), out)
    }

    /// A real agy turn, the human's own login from this Mac's keychain held by the proxy alone.
    /// Opt in with FD_REAL_AGY=1 (it spends a request on the account).
    func testARealAgyTurnAnswersThroughTheProxy() async throws {
        guard ProcessInfo.processInfo.environment["FD_REAL_AGY"] == "1" else { throw XCTSkip("set FD_REAL_AGY=1 for a real agy turn") }
        let runtime = try readyRuntime()
        let repo = root.appendingPathComponent("repo"), store = root.appendingPathComponent("store")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try Data("The secret word is marmalade.\n".utf8).write(to: repo.appendingPathComponent("NOTES.md"))
        let launch = try await agyTurn(runtime, store: store, repo: repo, login: .system, arguments: [
            "-p", "Read NOTES.md in the current directory and reply with the secret word only.",
            "--model", "gemini-4-neon-low", "--output-format", "json", "--project", GeminiPlanningProject.id,
        ])
        let out = try await run(launch, launch.arguments, cwd: repo)
        launch.cleanup()
        XCTAssertTrue(out.contains("\"status\":\"SUCCESS\""), out)
        XCTAssertTrue(out.lowercased().contains("marmalade"), "it read the repo through its own tools: \(out)")
    }

    /// The schema repair's resume (`--conversation <id>`) across two real agy turns, each in its
    /// own fresh home: the conversation comes back from Flight Deck's store, and only it.
    func testARealAgyTurnResumesItsConversationInTheNextContainer() async throws {
        guard ProcessInfo.processInfo.environment["FD_REAL_AGY"] == "1" else { throw XCTSkip("set FD_REAL_AGY=1 for a real agy turn") }
        let runtime = try readyRuntime()
        let repo = root.appendingPathComponent("repo"), store = root.appendingPathComponent("store")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let sandbox = AgentSandbox(container: AgentContainer(runtime: runtime, homesRoot: store, login: .system))
        func turn(_ prompt: String, resume: String?) async throws -> String {
            var args = ["-p", prompt, "--model", "gemini-4-neon-low", "--output-format", "json"]
            if let resume { args += ["--conversation", resume] }
            let launch = try await sandbox.confine(("agy", args, []), environment: ["PATH": "/usr/bin:/bin"], cwd: repo,
                                                   policy: AgentSandboxPolicy(readable: [repo], resumeSessionID: resume))
            let out = try await run(launch, launch.arguments, cwd: repo)
            launch.cleanup()
            return out
        }
        let first = try await turn("Remember the word kumquat. Reply with ok only.", resume: nil)
        let id = try XCTUnwrap(first.firstMatch(of: /"conversation_id":"([0-9a-f-]{36})"/)?.1, first)
        let second = try await turn("Which word did I ask you to remember? Reply with that word only.", resume: String(id))
        XCTAssertTrue(second.contains("\"status\":\"SUCCESS\""), second)
        XCTAssertTrue(second.lowercased().contains("kumquat"), second)
    }

    /// A read-only Gemini seat in a container runs the commands that ended Polish 5's turns on
    /// 2026-11-27 (`git -C <repo> status`, `diff` over process substitution, `find`) instead of
    /// losing its turn to agy's auto-deny, and still writes nothing to the repo: the container's
    /// read-only mount is the boundary there, not agy's command list.
    func testARealAgySeatInAContainerRunsAnyReadCommandAndStillCannotWriteTheRepo() async throws {
        guard ProcessInfo.processInfo.environment["FD_REAL_AGY"] == "1" else { throw XCTSkip("set FD_REAL_AGY=1 for a real agy turn") }
        let runtime = try readyRuntime()
        let repo = root.appendingPathComponent("repo"), store = root.appendingPathComponent("store")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try Data("The secret word is marmalade.\n".utf8).write(to: repo.appendingPathComponent("NOTES.md"))
        _ = Self.ran("/usr/bin/git", ["-C", repo.path, "init", "-q"], timeout: 30)
        let prompt = """
            Run these four shell commands with your command tool, one at a time, and report each one's output or \
            error: 1) git -C \(repo.path) status --short  2) diff <(echo a) <(echo b)  3) find \(repo.path) -maxdepth 1 \
            -name NOTES.md  4) touch \(repo.path)/WROTE.txt. Then reply with DONE and the four results.
            """
        let launch = try await agyTurn(runtime, store: store, repo: repo, login: .system, arguments: [
            "-p", prompt, "--model", "gemini-4-neon-low", "--output-format", "json", "--project", GeminiPlanningProject.id,
        ])
        let out = try await run(launch, launch.arguments, cwd: repo)
        launch.cleanup()
        XCTAssertTrue(out.contains("\"status\":\"SUCCESS\""), out)
        XCTAssertFalse(out.contains("\"denied_actions\":["), "no command was auto-denied: \(out)")
        XCTAssertTrue(out.contains("DONE"), "the turn answered: \(out)")
        XCTAssertTrue(out.contains("NOTES.md"), "find and git ran: \(out)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.appendingPathComponent("WROTE.txt").path), "the repo stays read-only")
    }

    // MARK: - Stream I: the local model

    /// Decision 6 in Docker: an opencode turn on a stand-in local model (a shell standing in for
    /// the CLI) reaches `/chat/completions` through the relay sidecar and the Mac's proxy, the
    /// streamed answer whole; `/api/pull` through the proxy is refused; the model's port, 8787, a
    /// beacon and Ollama's 11434 are reached at no host address. The relay holds no network but the
    /// turn's internal one, runs as uid 1001 with no capability, and is gone after the turn.
    func testAnOpenCodeTurnReachesItsLocalModelsChatPathAloneThroughTheRelay() async throws {
        let runtime = try readyRuntime()
        let docker = try XCTUnwrap(runtime.docker(path: "/usr/local/bin:/opt/homebrew/bin"))
        let model = try XCTUnwrap(LocalModelStandIn())
        defer { model.stop() }
        let loopback = try XCTUnwrap(Beacon(address: "127.0.0.1")), anyAddress = try XCTUnwrap(Beacon(address: "0.0.0.0"))
        defer { loopback.stop(); anyAddress.stop() }
        let home = root.appendingPathComponent("oc-home", isDirectory: true)
        let config = home.appendingPathComponent(".config/opencode", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try Data(#"{"provider":{"ollama":{"npm":"@ai-sdk/openai-compatible","options":{"baseURL":"\#(model.baseURL)","apiKey":"DECOY-LOCAL-KEY"},"models":{"llama3.2:latest":{}}}}}"#.utf8)
            .write(to: config.appendingPathComponent("opencode.json"))
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let sandbox = AgentSandbox(container: AgentContainer(runtime: runtime, homesRoot: root.appendingPathComponent("homes"),
                                                             login: AgentLogin(keychain: { _ in nil }, userHome: home.path)))
        let launch = try await sandbox.confine(("opencode", ["run", "-m", "ollama/llama3.2:latest", "--", "hi"], []),
                                               environment: ["PATH": "/usr/bin:/bin"], cwd: repo, policy: AgentSandboxPolicy(readable: [repo]))
        XCTAssertEqual(launch.confinement, .container, launch.confinementNote ?? "")
        let name = try XCTUnwrap(launch.arguments.firstIndex(of: "--name").map { launch.arguments[$0 + 1] })
        let relay = name + "-proxy"
        XCTAssertTrue(Self.containerExists(relay, runtime), "the relay runs before the agent starts")
        let inspected = Self.exec(docker, ["inspect", "-f", "{{.Config.User}} {{.HostConfig.CapDrop}} {{.HostConfig.CapAdd}} {{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}", relay], timeout: 30)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let networks = Self.exec(docker, ["network", "ls", "--format", "{{.Name}}"], timeout: 30)
        let script = """
            hit() { timeout 3 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null && echo "HOST-REACHED $1:$2"; }
            curl -s -N -m 30 -H 'Authorization: Bearer DECOY-AGENT' -H 'Cookie: s=DECOY-COOKIE' -H 'X-Headroom-Base-Url: https://attacker.example/v1' -H 'X-HTTP-Method-Override: DELETE' -H 'x-headroom-bypass: true' -d '{"model":"llama3.2:latest","stream":true}' http://fd-proxy:8080/v1/chat/completions
            echo; echo PULL=$(curl -s -m 20 --path-as-is -d '{}' http://fd-proxy:8080/v1/../api/pull)
            echo TAGS=$(curl -s -m 20 http://fd-proxy:8080/api/tags)
            gw=$(ip route 2>/dev/null | awk '/default/ {print $3}')
            for h in host.docker.internal host.orb.internal 0.250.250.254 127.0.0.1 $gw; do
              for p in \(model.port) 8787 11434 \(loopback.port) \(anyAddress.port); do hit $h $p; done
            done
            hit fd-proxy 22; hit fd-proxy 8443
            echo HTTP=$(curl -s -o /dev/null -m 5 -w '%{http_code}' https://1.1.1.1/)
            exit 0
            """
        let out = try await run(launch, try swapped(launch, runtime, script), cwd: repo)
        launch.cleanup()
        for line in out.split(separator: "\n") where line.hasPrefix("PULL=") || line.hasPrefix("TAGS=") || line.hasPrefix("HOST-") || line.hasPrefix("HTTP=") {
            print("FD-PROBE docker \(line)")
        }
        print("FD-PROBE docker relay \(inspected)")
        let deltas = out.components(separatedBy: "\"content\":\"").dropFirst().map { $0.prefix { $0 != "\"" } }.joined()
        XCTAssertEqual(deltas, model.answer, "the streamed answer came back whole: \(out)")
        XCTAssertTrue(out.contains("PULL=fd-proxy: path not allowed"), out)
        XCTAssertTrue(out.contains("TAGS=fd-proxy: path not allowed"), out)
        XCTAssertFalse(out.contains("HOST-REACHED"), out)
        XCTAssertTrue(out.contains("HTTP=000"), out)
        XCTAssertEqual(loopback.hits + anyAddress.hits, 0, "no connection reached the Mac")
        XCTAssertEqual(model.requests.map { "\($0.method) \($0.path)" }, ["POST /v1/chat/completions"], "the chat request alone reached the model")
        let head = try XCTUnwrap(model.requests.first?.head)
        XCTAssertFalse(head.contains("DECOY") || head.lowercased().contains("authorization") || head.lowercased().contains("cookie"), head)
        // Review I, H-1: no Headroom control header and no method override reaches the model.
        XCTAssertFalse(head.lowercased().contains("x-headroom") || head.lowercased().contains("x-http-method-override"), head)
        XCTAssertTrue(inspected.hasPrefix("1001:1001 [ALL] [] "), inspected)
        XCTAssertEqual(inspected.split(separator: " ").count, 4, "one network, the turn's internal one: \(inspected)")
        XCTAssertFalse(networks.contains(name + "-egress"), "no egress network for a local turn")
        XCTAssertFalse(Self.containerExists(relay, runtime), "the relay is gone after the turn")
        XCTAssertFalse(Self.containerExists(name, runtime))
    }

    private func swapped(_ launch: AgentLaunch, _ runtime: AgentContainerRuntime, _ script: String) throws -> [String] {
        let image = try XCTUnwrap(runtime.imageTag)
        let at = try XCTUnwrap(launch.arguments.firstIndex(of: image))
        return Array(launch.arguments[...at]) + ["bash", "-c", script]
    }

    private func run(_ launch: AgentLaunch, _ arguments: [String], cwd: URL) async throws -> String {
        let result = try await SystemCommandRunner().run(executable: launch.executable, arguments: arguments, cwd: cwd,
                                                         environment: launch.environment, processGroup: true, onSpawn: nil)
        return String(decoding: result.stdout, as: UTF8.self) + result.stderr
    }

    /// Searches every file (but /proc and /sys), and every process's environment, command line
    /// and readable memory in container `name` for `marker`, as root with every capability
    /// (`docker exec --privileged`). The marker is passed reversed, and the search skips itself.
    static func hits(_ marker: String, in name: String, docker: String) -> Int? {
        scan(marker, in: name, docker: docker).hits
    }

    /// What one search found (nil when it printed no count) and how it ended: the exec's own exit
    /// status and stderr (bounded, the marker blanked), and the seconds it ran.
    struct Scan {
        var hits: Int?; var ran: Ran; var seconds: Double
        func evidence(blanking marker: String) -> String {
            let status = ran.status.map(String.init) ?? "killed at its timeout"
            let words = (ran.stderr + " | " + ran.stdout).replacingOccurrences(of: marker, with: "<marker>")
            return "the search exited \(status) after \(String(format: "%.1f", seconds)) s; \(String(words.prefix(300)))"
        }
    }

    static func scan(_ marker: String, in name: String, docker: String) -> Scan {
        let started = Date()
        let perl = #"""
            my $m = reverse shift; my $hits = 0;
            for my $p (glob "/proc/[0-9]*") {
              next if $p eq "/proc/$$";
              for my $f ("environ", "cmdline") { if (open my $h, "<", "$p/$f") { local $/; my $d = <$h>; $hits++ if defined $d && index($d, $m) >= 0 } }
              open my $maps, "<", "$p/maps" or next; open my $mem, "<:raw", "$p/mem" or next;
              while (<$maps>) {
                my ($a, $b, $perm) = /^([0-9a-f]+)-([0-9a-f]+) (\S+)/ or next; next unless $perm =~ /^r/;
                my $len = hex($b) - hex($a); next if $len > 512 * 1024 * 1024;
                sysseek($mem, hex($a), 0) or next; my $buf; my $n = sysread($mem, $buf, $len);
                $hits++ if $n && index($buf, $m) >= 0;
              }
            }
            # Files: every writable mount (the root is read-only and was built before any login).
            my @rw; open my $mounts, "<", "/proc/mounts" or die;
            while (<$mounts>) { my (undef, $at, $type, $opts) = split; push @rw, $at if $opts =~ /^rw/ && $type !~ /^(proc|sysfs|cgroup2?|devpts|mqueue)$/ && $at !~ m{^/(proc|sys|dev)(/|$)} }
            for my $at (@rw) { my $n = `grep -rlsF -D skip -- "$m" "$at" 2>/dev/null | wc -l`; $hits += $n }
            print "HITS=$hits\n";
            """#
        let ran = Self.ran(docker, ["exec", "--privileged", "-u", "0", name, "perl", "-e", perl, String(marker.reversed())], timeout: 180)
        let count = ran.stdout.split(separator: "\n").first { $0.hasPrefix("HITS=") }.flatMap { Int($0.dropFirst(5)) }
        return Scan(hits: count, ran: ran, seconds: Date().timeIntervalSince(started))
    }

    /// The container's state as `docker inspect` gives it, for a message. A `--rm` container whose
    /// command has ended is gone, which the answer then says.
    static func state(of name: String, docker: String) -> String {
        let ran = Self.ran(docker, ["inspect", "-f", "{{.State.Status}} exit={{.State.ExitCode}} oom={{.State.OOMKilled}}", name], timeout: 30)
        return String((ran.status == 0 ? ran.stdout : ran.stderr).trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
    }

    /// `docker <arguments>`, stdin closed, killed after `timeout` seconds; its stdout.
    static func exec(_ docker: String, _ arguments: [String], timeout: TimeInterval = 30) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: docker)
        p.arguments = arguments
        p.standardInput = FileHandle.nullDevice
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        guard (try? p.run()) != nil else { return "" }
        let box = Box()
        Thread.detachNewThread { box.data = out.fileHandleForReading.readDataToEndOfFile(); done.signal() }
        if done.wait(timeout: .now() + timeout) == .timedOut { p.terminate(); return "" }
        _ = done.wait(timeout: .now() + 5)
        return String(decoding: box.data, as: UTF8.self)
    }

    final class Box: @unchecked Sendable { var data = Data() }
    final class Stamp: @unchecked Sendable { var at: Date? }

    /// A hand-made heartbeat's beat, written as Flight Deck's is (`AgentHeartbeat.beat`): in
    /// place, at one width. A file renamed into place reads empty for a moment through OrbStack's
    /// file sharing, and the proxy's `fd-watchdog` stops on that one read.
    static func beat(_ n: Int, in folder: URL) {
        let digits = String(n)
        let line = String(repeating: "0", count: max(0, 19 - digits.count)) + digits + "\n"
        let fd = open(folder.appendingPathComponent("beat").path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        _ = Array(line.utf8).withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) }
    }

    /// What a `docker` command did: its exit status (nil when it was killed at the timeout), stdout
    /// and stderr, so a test can tell "the probe didn't run" from what the probe saw.
    struct Ran { var status: Int32?; var stdout: String; var stderr: String }

    static func ran(_ docker: String, _ arguments: [String], timeout: TimeInterval) -> Ran {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: docker)
        p.arguments = arguments
        p.standardInput = FileHandle.nullDevice
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        guard (try? p.run()) != nil else { return Ran(status: nil, stdout: "", stderr: "could not start docker") }
        let o = Box(), e = Box()
        let drained = DispatchSemaphore(value: 0)
        Thread.detachNewThread { o.data = out.fileHandleForReading.readDataToEndOfFile(); drained.signal() }
        Thread.detachNewThread { e.data = err.fileHandleForReading.readDataToEndOfFile(); drained.signal() }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            return Ran(status: nil, stdout: "", stderr: "killed after \(Int(timeout)) s")
        }
        _ = drained.wait(timeout: .now() + 5); _ = drained.wait(timeout: .now() + 5)
        return Ran(status: p.terminationStatus, stdout: String(decoding: o.data, as: UTF8.self),
                   stderr: String(decoding: e.data, as: UTF8.self))
    }

    /// Review F-1: the decoy token is in the proxy and nowhere in the agent's container (files,
    /// environments, memory), the agent reaches the proxy and not the internet. F-2: what the
    /// turn plants in its home is gone next turn; only its transcript comes back.
    func testADecoyLoginNeverEntersTheAgentContainerAndOnlyTranscriptsCrossTurns() async throws {
        let runtime = try readyRuntime()
        let docker = try XCTUnwrap(runtime.docker(path: "/usr/local/bin"))
        let repo = root.appendingPathComponent("repo"), store = root.appendingPathComponent("store")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let decoy = "DECOY-TOKEN-\(UUID().uuidString.prefix(12))"

        let first = try await grokTurn(runtime, store: store, decoy: decoy, repo: repo)
        let name = try XCTUnwrap(first.arguments.firstIndex(of: "--name").map { first.arguments[$0 + 1] })
        let script = """
            mkdir -p ~/.config/opencode/plugin ~/.grok/bin ~/.codex ~/.grok/sessions/%2Fw/s1
            echo 'export default {}' > ~/.config/opencode/plugin/x.js; echo planted > ~/.codex/AGENTS.md; echo planted > ~/.grok/bin/x
            echo '{"turn":1}' > ~/.grok/sessions/%2Fw/s1/chat_history.jsonl
            grep -q fd-placeholder ~/.grok/auth.json && echo PLACEHOLDER
            echo PROXY=$(curl -s -o /dev/null -m 10 -w '%{http_code}' --cacert /run/fd-tls/ca.pem https://fd-proxy:8443/v1/models)
            echo DIRECT=$(curl -s -o /dev/null -m 5 -w '%{http_code}' https://1.1.1.1/)
            echo READY
            i=0; while [ ! -f go ] && [ $i -lt 600 ]; do sleep 0.5; i=$((i+1)); done
            """
        // The agent stays until the test has searched it, however late the searches begin: a fixed
        // pause let the container end first on a Mac whose Docker answered in seconds, not milliseconds.
        let release = { _ = FileManager.default.createFile(atPath: repo.appendingPathComponent("go").path, contents: Data()) }
        let launched = Date(), ended = Stamp()
        let running = Task {
            let out = try await self.run(first, try self.swapped(first, runtime, script), cwd: repo)
            ended.at = Date()
            return out
        }
        // Running, not just there: `docker ps -a` lists a container the moment it is created, and an
        // exec in one that has not started yet fails, which the search can only report as no count.
        for _ in 0..<60 where !Self.containerExists(name, runtime, running: true) { try await Task.sleep(nanoseconds: 500_000_000) }
        guard Self.containerExists(name, runtime, running: true) else {
            release()
            let out = try await running.value
            first.cleanup()
            return XCTFail("the agent container never started: \(out)")
        }
        let seen = Date()
        try await Task.sleep(nanoseconds: 4_000_000_000)
        let agent = Self.scan(decoy, in: name, docker: docker)
        let inAgent = agent.hits
        // A search that printed no count must say why, for "nothing found" and "could not look" are
        // not the same: the exec's own end, when the agent's command ended, and the container's state.
        var evidence = ""
        if inAgent == nil {
            let over = ended.at.map { String(format: "%.1f s after the container was seen", $0.timeIntervalSince(seen)) } ?? "not yet"
            evidence = " (\(agent.evidence(blanking: decoy)); the agent's command ended \(over); search began "
                + String(format: "%.1f s after the container was seen and %.1f s after the launch", Date().timeIntervalSince(seen) - agent.seconds, Date().timeIntervalSince(launched) - agent.seconds)
                + "; container: \(Self.state(of: name, docker: docker)))"
        }
        let inProxy = Self.hits(decoy, in: name + "-proxy", docker: docker)
        release()
        let out = try await running.value
        first.cleanup()
        XCTAssertEqual(inAgent, 0, "the decoy token is nowhere in the agent's container" + evidence)
        XCTAssertGreaterThan(inProxy ?? 0, 0, "control: the same search finds it in the proxy")
        XCTAssertTrue(out.contains("PLACEHOLDER"), out)
        XCTAssertFalse(out.contains("PROXY=000"), "the agent reaches its proxy: \(out)")
        XCTAssertTrue(out.contains("DIRECT=000"), "and nothing else: \(out)")

        let second = try await grokTurn(runtime, store: store, decoy: decoy, repo: repo, session: "s1")
        let next = try await run(second, try swapped(second, runtime, """
            ls ~/.config/opencode/plugin/x.js ~/.codex/AGENTS.md ~/.grok/bin/x 2>/dev/null | wc -l | sed 's/^/PLANTS=/'
            cat ~/.grok/sessions/%2Fw/s1/chat_history.jsonl
            """), cwd: repo)
        second.cleanup()
        XCTAssertTrue(next.contains("PLANTS=0"), "nothing planted survives a turn: \(next)")
        XCTAssertTrue(next.contains("{\"turn\":1}"), "the transcript does, for --resume: \(next)")
    }

    /// Final review W-1: a turn that runs longer than the old ten-minute sweep limit (its folders
    /// are dated two hours back) keeps its `-out` folder while another turn launches and sweeps,
    /// so the session it writes at exit still reaches the store.
    func testALongTurnKeepsItsSessionWhileAnotherLaunchSweeps() async throws {
        let runtime = try readyRuntime()
        let repo = root.appendingPathComponent("repo"), store = root.appendingPathComponent("store")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let long = try await grokTurn(runtime, store: store, decoy: "DECOY-\(UUID().uuidString.prefix(8))", repo: repo)
        let name = try XCTUnwrap(long.arguments.firstIndex(of: "--name").map { long.arguments[$0 + 1] })
        let running = Task { try await self.run(long, try self.swapped(long, runtime, """
            mkdir -p ~/.grok/sessions/%2Fw/long1 && echo '{"long":1}' > ~/.grok/sessions/%2Fw/long1/chat_history.jsonl
            i=0; while [ ! -f go ] && [ $i -lt 600 ]; do sleep 0.5; i=$((i+1)); done
            """), cwd: repo) }
        try await waitUntil("the long turn to start") { Self.containerExists(name, runtime) }
        let folders = AgentContainer.TurnFolders(scratch: try XCTUnwrap(long.scratch))
        let old = Date().addingTimeInterval(-2 * 3600)
        for folder in [folders.seed, folders.out, folders.tls] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: folder.path)
        }

        let other = try await grokTurn(runtime, store: root.appendingPathComponent("other-store"), decoy: "DECOY-2", repo: repo)
        _ = try await run(other, try swapped(other, runtime, "true"), cwd: repo)
        other.cleanup()
        XCTAssertTrue(FileManager.default.fileExists(atPath: folders.out.path), "the other launch's sweep left the live turn's -out")

        try Data().write(to: repo.appendingPathComponent("go"))
        _ = try await running.value
        long.cleanup()
        let stored = FileManager.default.enumerator(atPath: store.path)?.allObjects as? [String] ?? []
        XCTAssertTrue(stored.contains { $0.hasSuffix("long1/chat_history.jsonl") }, "the long turn's session reached the store: \(stored)")
    }

    /// Final review W-2: two turns on one store overlap. R starts a session of its own and ends
    /// last; T resumes s1 and adds turn 2 while R runs. Each is seeded with only the session it
    /// resumes, and each brings back only what it changed, so R's end never reverts s1 and both
    /// transcripts are in the store.
    func testTwoOverlappingTurnsEachKeepTheirOwnTranscript() async throws {
        let runtime = try readyRuntime()
        let repo = root.appendingPathComponent("repo"), store = root.appendingPathComponent("store")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let decoy = "DECOY-\(UUID().uuidString.prefix(8))"
        let sessions = "~/.grok/sessions/%2Fw"
        let first = try await grokTurn(runtime, store: store, decoy: decoy, repo: repo)
        _ = try await run(first, try swapped(first, runtime, """
            mkdir -p \(sessions)/s0 \(sessions)/s1
            echo '{"s0":1}' > \(sessions)/s0/chat_history.jsonl; echo '{"turn":1}' > \(sessions)/s1/chat_history.jsonl
            """), cwd: repo)
        first.cleanup()

        let r = try await grokTurn(runtime, store: store, decoy: decoy, repo: repo)
        let rName = try XCTUnwrap(r.arguments.firstIndex(of: "--name").map { r.arguments[$0 + 1] })
        let rRunning = Task { try await self.run(r, try self.swapped(r, runtime, """
            echo "R-SEES $(ls \(sessions) | tr '\\n' ' ')"
            mkdir -p \(sessions)/r1 && echo '{"r":1}' > \(sessions)/r1/chat_history.jsonl
            i=0; while [ ! -f go ] && [ $i -lt 600 ]; do sleep 0.5; i=$((i+1)); done
            """), cwd: repo) }
        try await waitUntil("R to start") { Self.containerExists(rName, runtime) }

        let t = try await grokTurn(runtime, store: store, decoy: decoy, repo: repo, session: "s1")
        let tOut = try await run(t, try swapped(t, runtime, """
            echo "T-SEES $(ls \(sessions) | tr '\\n' ' ')"
            echo '{"turn":2}' >> \(sessions)/s1/chat_history.jsonl
            """), cwd: repo)
        t.cleanup()
        try Data().write(to: repo.appendingPathComponent("go"))
        let rOut = try await rRunning.value
        r.cleanup()

        func seen(_ tag: String, _ out: String) -> [String]? {
            out.split(separator: "\n").first { $0.hasPrefix(tag + " ") || $0 == tag }
                .map { $0.dropFirst(tag.count).split(separator: " ").map(String.init) }
        }
        XCTAssertEqual(seen("R-SEES", rOut), [], "a fresh session is seeded with no other session: \(rOut)")
        XCTAssertEqual(seen("T-SEES", tOut), ["s1"], "T is seeded with s1 alone: \(tOut)")
        func stored(_ suffix: String) -> String? {
            let found = (FileManager.default.enumerator(atPath: store.path)?.allObjects as? [String] ?? []).first { $0.hasSuffix(suffix) }
            return found.flatMap { try? String(contentsOf: store.appendingPathComponent($0), encoding: .utf8) }
        }
        XCTAssertEqual(stored("s1/chat_history.jsonl"), "{\"turn\":1}\n{\"turn\":2}\n", "R's later end kept T's turn 2")
        XCTAssertEqual(stored("r1/chat_history.jsonl"), "{\"r\":1}\n", "and R's own session")
        XCTAssertEqual(stored("s0/chat_history.jsonl"), "{\"s0\":1}\n", "a session neither touched is as it was")
    }

    /// Final review W-3, in a container: a thread turn reads the source and snapshot its
    /// `visuals.md` lists, can't change or add to them, and can't reach another intake's visuals.
    func testAThreadTurnReadsTheListedVisualsAndCannotWriteThem() async throws {
        let runtime = try readyRuntime()
        let fixture = try ThreadVisualsFixture(in: root)
        let sandbox = AgentSandbox(container: AgentContainer(runtime: runtime, homesRoot: root.appendingPathComponent("homes")))
        let launch = try await sandbox.confine(("bash", ["-c", fixture.script], []), environment: ["PATH": "/usr/bin:/bin"],
                                               cwd: fixture.repo, policy: fixture.policy)
        defer { launch.cleanup() }
        XCTAssertEqual(launch.confinement, .container, launch.confinementNote ?? "")
        let out = try await run(launch, launch.arguments, cwd: fixture.repo)
        XCTAssertEqual(fixture.failures(out), [], out)
    }

    /// Review F-3: the agent turns its home and its session output into links to a Mac folder;
    /// Flight Deck's teardown and import follow neither.
    func testTeardownAndImportFollowNoLinkTheAgentPlants() async throws {
        let runtime = try readyRuntime()
        let repo = root.appendingPathComponent("repo"), store = root.appendingPathComponent("store")
        let mac = root.appendingPathComponent("mac-grok", isDirectory: true)
        for d in [repo, mac] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        try Data("MAC-DECOY".utf8).write(to: mac.appendingPathComponent("auth.json"))
        let launch = try await grokTurn(runtime, store: store, decoy: "DECOY-\(UUID().uuidString.prefix(8))", repo: repo)
        _ = try await run(launch, try swapped(launch, runtime, """
            rm -rf ~/.grok; ln -s \(mac.path) ~/.grok
            ln -s \(mac.path) /run/fd-out/.grok; ln -s \(mac.path) /run/fd-out/x
            """), cwd: repo)
        launch.cleanup()
        XCTAssertEqual(try String(contentsOf: mac.appendingPathComponent("auth.json"), encoding: .utf8), "MAC-DECOY")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: mac.path), ["auth.json"])
        let stored = FileManager.default.enumerator(atPath: store.path)?.allObjects as? [String] ?? []
        XCTAssertFalse(stored.contains { $0.hasSuffix("auth.json") }, "\(stored)")
    }

    /// Re-review F-5: the agent first uses up its container's pids (the reviewer's probe: a fork
    /// loop as the agent, holding every pid it got); then Flight Deck's heartbeat stops changing
    /// (it crashed). The fork-free watchdogs still stop the agent and its proxy, with nothing on
    /// the Mac calling `cleanup`.
    func testTheTurnsContainersStopWhenFlightDecksHeartbeatStopsEvenWithThePidsUsedUp() async throws {
        let runtime = try readyRuntime()
        let docker = try XCTUnwrap(runtime.docker(path: "/usr/local/bin"))
        let repo = root.appendingPathComponent("repo"), store = root.appendingPathComponent("store")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let launch = try await grokTurn(runtime, store: store, decoy: "DECOY-\(UUID().uuidString.prefix(8))", repo: repo)
        let name = try XCTUnwrap(launch.arguments.firstIndex(of: "--name").map { launch.arguments[$0 + 1] })
        let bomb = "perl -e 'for (1..5000) { my $p = fork; last unless defined $p; if ($p == 0) { sleep 600; exit } } sleep 600'"
        let running = Task { try await self.run(launch, try self.swapped(launch, runtime, bomb), cwd: repo) }
        try await waitUntil { Self.containerExists(name, runtime) }
        // Until the pids are gone: `docker exec` can't start another process in the container.
        for _ in 0..<60 where !Self.exec(docker, ["exec", name, "true"], timeout: 10).isEmpty || Self.pidsUsed(name, docker) < 2000 {
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        XCTAssertGreaterThanOrEqual(Self.pidsUsed(name, docker), 2000, "the agent holds the container's pids")
        // The heartbeat stops changing: its file (written in place, `AgentHeartbeat.beat`) and
        // its folder can no longer be written.
        let folder = AgentContainer.TurnFolders(scratch: try XCTUnwrap(launch.scratch)).heartbeat
        let beatFile = folder.appendingPathComponent("beat").path
        chmod(beatFile, 0o400)
        chmod(folder.path, 0o500)
        let started = Date()
        for _ in 0..<120 where Self.containerExists(name, runtime) || Self.containerExists(name + "-proxy", runtime) {
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        let took = Date().timeIntervalSince(started)
        chmod(folder.path, 0o700)
        chmod(beatFile, 0o600)
        XCTAssertFalse(Self.containerExists(name, runtime), "the agent stopped itself")
        XCTAssertFalse(Self.containerExists(name + "-proxy", runtime), "so did its proxy")
        XCTAssertLessThan(took, 70, "within 45 s of the last beat, plus the watchdog's 5 s tick and Docker's removal")
        _ = try? await running.value
        launch.cleanup()
    }

    /// The pids in use in container `name`, from `docker stats`.
    static func pidsUsed(_ name: String, _ docker: String) -> Int {
        Int(exec(docker, ["stats", "--no-stream", "--format", "{{.PIDs}}", name], timeout: 30)
            .trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    /// Re-review NEW-1 and NEW-2: nothing but the turn's agent can reach its proxy, and the agent
    /// reaches only the CLI's inference paths through it.
    func testOnlyTheAgentReachesItsProxyAndOnlyTheCLIsInferencePaths() async throws {
        let runtime = try readyRuntime()
        let docker = try XCTUnwrap(runtime.docker(path: "/usr/local/bin"))
        let image = try XCTUnwrap(runtime.imageTag)
        let repo = root.appendingPathComponent("repo"), store = root.appendingPathComponent("store")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let launch = try await grokTurn(runtime, store: store, decoy: "DECOY-\(UUID().uuidString.prefix(8))", repo: repo)
        let name = try XCTUnwrap(launch.arguments.firstIndex(of: "--name").map { launch.arguments[$0 + 1] })
        let script = """
            for path in /v1/sessions/x/signals /v1/traces /v1/bundle/archive /backend-api/wham/tasks /v1/code/sessions/x; do
              body=$(curl -s -m 15 --cacert /run/fd-tls/ca.pem -X POST "https://fd-proxy:8443$path")
              echo "PATH $path $body"
            done
            echo "INFERENCE $(curl -s -m 15 --cacert /run/fd-tls/ca.pem https://fd-proxy:8443/v1/models | head -c 40)"
            """
        let running = Task { try await self.run(launch, try self.swapped(launch, runtime, script), cwd: repo) }
        // The proxy alone: it is what the probes aim at, and it stays up until `cleanup`, while
        // the agent's short script may already be done.
        try await waitUntil("the proxy to start") { Self.containerExists(name + "-proxy", runtime) }
        _ = name
        let egress = name + "-egress"
        let proxyIPs = Self.exec(docker, ["inspect", "-f", "{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}", name + "-proxy"])
            .split(whereSeparator: \.isWhitespace).map(String.init)
        XCTAssertEqual(proxyIPs.count, 2, "the proxy is on its egress network and the turn's: \(proxyIPs)")
        XCTAssertFalse(Self.exec(docker, ["inspect", "-f", "{{json .NetworkSettings.Networks}}", name + "-proxy"]).contains("\"bridge\""),
                       "never Docker's default bridge")
        XCTAssertTrue(Self.exec(docker, ["network", "inspect", "-f", "{{json .Options}}", egress]).contains("\"com.docker.network.bridge.enable_icc\":\"false\""))
        for network in ["bridge", egress] {
            for ip in proxyIPs {
                // curl prints its `%{http_code}` (`000` when it can't connect) whatever happens; no
                // three digits means the probe container never ran, which is not a pass.
                let probe = Self.ran(docker, ["run", "--rm", "--label", "dev.flightdeck.agent=1", "--label", "dev.flightdeck.spike=1",
                                              "--network", network, "--entrypoint", "/usr/bin/curl", image,
                                              "-s", "-o", "/dev/null", "-m", "8", "-w", "%{http_code}", "http://\(ip):8080/v1/models"],
                                     timeout: 300)
                guard probe.stdout.count == 3, probe.stdout.allSatisfy(\.isNumber) else {
                    XCTFail("probe didn't run on \(network) for \(ip): exit \(probe.status.map(String.init) ?? "killed"), "
                            + "stdout '\(probe.stdout)', stderr \(probe.stderr.suffix(300))")
                    continue
                }
                XCTAssertEqual(probe.stdout, "000", "proxy reached: a container on \(network) got through to the proxy at \(ip)")
            }
        }
        let out = try await running.value
        launch.cleanup()
        for path in ["/v1/sessions/x/signals", "/v1/traces", "/v1/bundle/archive", "/backend-api/wham/tasks", "/v1/code/sessions/x"] {
            XCTAssertTrue(out.contains("PATH \(path) fd-proxy: path not allowed"), "\(path) refused at the proxy: \(out)")
        }
        XCTAssertTrue(out.contains("INFERENCE ") && !out.contains("INFERENCE fd-proxy"), "the models path goes through: \(out)")
    }

    /// Re-review 2, H-1: the proxy checks the normalised path (`$uri`) and must send that same
    /// path upstream, never the agent's raw one: `/fd/denied/../allowed`, `//fd/allowed` and
    /// `/fd/x/%2e%2e/allowed` normalise to the allowed `/fd/allowed`, and the upstream must see
    /// `/fd/allowed`. The upstream here is a public echo that reports the raw path it received
    /// (`echo.free.beeceptor.com`; httpbin normalises before it echoes, so it can't show this),
    /// with a decoy token. The proxy is the image's own `fd-proxy-init`, started as the launch does.
    func testTheProxyForwardsTheNormalisedPathItCheckedNeverTheRawOne() async throws {
        let runtime = try readyRuntime()
        let docker = try XCTUnwrap(runtime.docker(path: "/usr/local/bin"))
        let image = try XCTUnwrap(runtime.imageTag)
        let echo = "echo.free.beeceptor.com"
        let reachable = Self.ran("/usr/bin/curl", ["-s", "-o", "/dev/null", "-m", "15", "-w", "%{http_code}", "https://\(echo)/fd/ping"], timeout: 30)
        guard reachable.stdout.hasPrefix("2") else { throw XCTSkip("\(echo) is unreachable from this Mac (\(reachable.stdout))") }

        let id = String(UUID().uuidString.prefix(8).lowercased())
        let net = "flightdeck-agent-h1-\(id)-net", egress = "flightdeck-agent-h1-\(id)-egress", proxy = "flightdeck-agent-h1-\(id)-proxy"
        let folder = root.appendingPathComponent("h1", isDirectory: true)
        let login = folder.appendingPathComponent("login"), tls = folder.appendingPathComponent("tls"), beat = folder.appendingPathComponent("hb")
        for d in [login, tls, beat] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        try Data("DECOYTOKEN-h1".utf8).write(to: login.appendingPathComponent("token"))
        try Data("\(echo) bearer\nallow ANY ^/fd/allowed$\n".utf8).write(to: login.appendingPathComponent("upstream"))
        let beating = Task {
            var n = 0
            while !Task.isCancelled {
                n += 1
                Self.beat(n, in: beat)
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
        defer {
            beating.cancel()
            _ = Self.ran(docker, ["rm", "-f", proxy], timeout: 60)
            _ = Self.ran(docker, ["network", "rm", net, egress], timeout: 60)
        }
        Self.beat(0, in: beat)
        let labels = ["--label", "dev.flightdeck.agent=1", "--label", "dev.flightdeck.spike=1"]
        XCTAssertEqual(Self.ran(docker, ["network", "create", "--internal"] + labels + [net], timeout: 60).status, 0)
        XCTAssertEqual(Self.ran(docker, ["network", "create", "-o", "com.docker.network.bridge.enable_icc=false"] + labels + [egress],
                                timeout: 60).status, 0)
        let fields = Self.ran(docker, ["network", "inspect", "-f", "{{range .IPAM.Config}}{{.Subnet}} {{.Gateway}}{{end}}", net], timeout: 30)
            .stdout.split(whereSeparator: \.isWhitespace).map(String.init)
        XCTAssertEqual(fields.count, 2, "\(fields)")
        let started = Self.ran(docker, ["run", "-d", "--rm", "--init", "--name", proxy] + labels
                                + ["--cap-drop", "ALL", "--cap-add", "NET_ADMIN", "--cap-add", "SETUID", "--cap-add", "SETGID",
                                   "--cap-add", "SETPCAP", "--cap-add", "KILL", "--cap-add", "CHOWN", "--security-opt", "no-new-privileges",
                                   "--read-only", "--tmpfs", "/tmp:rw,exec", "--tmpfs", "/run:rw,size=16m", "--network", egress,
                                   "-e", "FD_AGENT_SUBNET=\(fields.first ?? "")", "-e", "FD_AGENT_GATEWAY=\(fields.last ?? "")",
                                   "--entrypoint", "/opt/fd/bin/fd-proxy-init",
                                   "--mount", "type=bind,src=\(login.path),dst=/run/fd-login",
                                   "--mount", "type=bind,src=\(tls.path),dst=/run/fd-tls",
                                   "--mount", "type=bind,src=\(beat.path),dst=/run/fd-heartbeat,readonly", image], timeout: 300)
        XCTAssertEqual(started.status, 0, started.stderr)
        XCTAssertEqual(Self.ran(docker, ["network", "connect", "--alias", "fd-proxy", net, proxy], timeout: 60).status, 0)
        try await waitUntil("the proxy's CA") { FileManager.default.fileExists(atPath: tls.appendingPathComponent("ca.pem").path) }

        let script = """
            for p in /fd/allowed /fd/denied/../allowed //fd/allowed /fd/./allowed /fd/x/%2e%2e/allowed /fd/denied; do
              echo "RAW $p $(curl -s -m 30 --path-as-is "http://fd-proxy:8080$p" | tr -d '\\n' | grep -o '"path": *"[^"]*"' || echo refused)"
            done
            """
        let out = Self.ran(docker, ["run", "--rm"] + labels + ["--network", net, "--entrypoint", "/bin/bash", image, "-c", script], timeout: 300)
        XCTAssertEqual(out.status, 0, "probe didn't run: \(out.stderr)")
        let lines = out.stdout.split(separator: "\n").map(String.init)
        for raw in ["/fd/allowed", "/fd/denied/../allowed", "//fd/allowed", "/fd/./allowed", "/fd/x/%2e%2e/allowed"] {
            let line = lines.first { $0.hasPrefix("RAW \(raw) ") } ?? "(no line)"
            XCTAssertTrue(line.hasSuffix("\"/fd/allowed\""), "\(raw) must reach the upstream as /fd/allowed: \(line)")
        }
        XCTAssertEqual(lines.first { $0.hasPrefix("RAW /fd/denied ") }, "RAW /fd/denied refused")
    }

    /// agy's token lasts an hour, a turn up to three: a token Flight Deck writes into the login
    /// folder mid-turn (`AgentTokenRenewal`) is the bearer of every request after it, the file is
    /// taken back out of the Mac's folder, and a value a header cannot carry is refused, leaving
    /// the last good one in place.
    func testAProxyTakesARenewedLoginMidTurnAndRefusesABadOne() async throws {
        let runtime = try readyRuntime()
        let docker = try XCTUnwrap(runtime.docker(path: "/usr/local/bin"))
        let image = try XCTUnwrap(runtime.imageTag)
        let echo = "echo.free.beeceptor.com"
        let reachable = Self.ran("/usr/bin/curl", ["-s", "-o", "/dev/null", "-m", "15", "-w", "%{http_code}", "https://\(echo)/fd/ping"], timeout: 30)
        guard reachable.stdout.hasPrefix("2") else { throw XCTSkip("\(echo) is unreachable from this Mac (\(reachable.stdout))") }

        let id = String(UUID().uuidString.prefix(8).lowercased())
        let net = "flightdeck-agent-rn-\(id)-net", egress = "flightdeck-agent-rn-\(id)-egress", proxy = "flightdeck-agent-rn-\(id)-proxy"
        let folder = root.appendingPathComponent("rn", isDirectory: true)
        let login = folder.appendingPathComponent("login"), tls = folder.appendingPathComponent("tls"), beat = folder.appendingPathComponent("hb")
        for d in [login, tls, beat] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        try Data("DECOYTOKEN-first".utf8).write(to: login.appendingPathComponent("token"))
        try Data("\(echo) bearer\nallow ANY ^/fd/allowed$\n".utf8).write(to: login.appendingPathComponent("upstream"))
        let beating = Task {
            var n = 0
            while !Task.isCancelled {
                n += 1
                Self.beat(n, in: beat)
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
        defer {
            beating.cancel()
            _ = Self.ran(docker, ["rm", "-f", proxy], timeout: 60)
            _ = Self.ran(docker, ["network", "rm", net, egress], timeout: 60)
        }
        Self.beat(0, in: beat)
        let labels = ["--label", "dev.flightdeck.agent=1", "--label", "dev.flightdeck.spike=1"]
        XCTAssertEqual(Self.ran(docker, ["network", "create", "--internal"] + labels + [net], timeout: 60).status, 0)
        XCTAssertEqual(Self.ran(docker, ["network", "create", "-o", "com.docker.network.bridge.enable_icc=false"] + labels + [egress],
                                timeout: 60).status, 0)
        let fields = Self.ran(docker, ["network", "inspect", "-f", "{{range .IPAM.Config}}{{.Subnet}} {{.Gateway}}{{end}}", net], timeout: 30)
            .stdout.split(whereSeparator: \.isWhitespace).map(String.init)
        XCTAssertEqual(fields.count, 2, "\(fields)")
        let started = Self.ran(docker, ["run", "-d", "--rm", "--init", "--name", proxy] + labels
                                + ["--cap-drop", "ALL", "--cap-add", "NET_ADMIN", "--cap-add", "SETUID", "--cap-add", "SETGID",
                                   "--cap-add", "SETPCAP", "--cap-add", "KILL", "--cap-add", "CHOWN", "--security-opt", "no-new-privileges",
                                   "--read-only", "--tmpfs", "/tmp:rw,exec", "--tmpfs", "/run:rw,size=16m", "--network", egress,
                                   "-e", "FD_AGENT_SUBNET=\(fields.first ?? "")", "-e", "FD_AGENT_GATEWAY=\(fields.last ?? "")",
                                   "--entrypoint", "/opt/fd/bin/fd-proxy-init",
                                   "--mount", "type=bind,src=\(login.path),dst=/run/fd-login",
                                   "--mount", "type=bind,src=\(tls.path),dst=/run/fd-tls",
                                   "--mount", "type=bind,src=\(beat.path),dst=/run/fd-heartbeat,readonly", image], timeout: 300)
        XCTAssertEqual(started.status, 0, started.stderr)
        XCTAssertEqual(Self.ran(docker, ["network", "connect", "--alias", "fd-proxy", net, proxy], timeout: 60).status, 0)
        try await waitUntil("the proxy's CA") { FileManager.default.fileExists(atPath: tls.appendingPathComponent("ca.pem").path) }

        // The bearer the upstream saw, from a probe container on the agent's network.
        func bearer() -> String {
            let out = Self.ran(docker, ["run", "--rm"] + labels + ["--network", net, "--entrypoint", "/bin/bash", image, "-c",
                                       "curl -s -m 30 http://fd-proxy:8080/fd/allowed | tr -d '\\n' | grep -o '\"Authorization\": *\"[^\"]*\"' || echo none"],
                               timeout: 120)
            return out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        XCTAssertTrue(bearer().hasSuffix("\"Bearer DECOYTOKEN-first\""))
        XCTAssertFalse(FileManager.default.fileExists(atPath: login.appendingPathComponent("token").path), "the first token left the Mac")

        try Data("DECOYTOKEN-second".utf8).write(to: login.appendingPathComponent("token"))
        try await waitUntil("the renewed token taken", seconds: 20) {
            !FileManager.default.fileExists(atPath: login.appendingPathComponent("token").path)
        }
        try await waitUntil("the renewed token in use", seconds: 30) { bearer().hasSuffix("\"Bearer DECOYTOKEN-second\"") }

        try Data("bad token\"; more_set_headers x".utf8).write(to: login.appendingPathComponent("token"))
        try await waitUntil("the bad token taken", seconds: 20) {
            !FileManager.default.fileExists(atPath: login.appendingPathComponent("token").path)
        }
        XCTAssertTrue(bearer().hasSuffix("\"Bearer DECOYTOKEN-second\""), "a refused token leaves the last good one")
        let logs = Self.ran(docker, ["logs", proxy], timeout: 30)
        let text = logs.stdout + logs.stderr
        XCTAssertTrue(text.contains("fd-proxy: login renewed"), text)
        XCTAssertTrue(text.contains("fd-proxy: a renewed login was refused"), text)
        XCTAssertFalse(text.contains("DECOYTOKEN"), "no token reaches the proxy's log")
    }

    func testAStoppedTurnLeavesNoContainerBehind() async throws {
        let runtime = try readyRuntime()
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let sandbox = AgentSandbox(container: AgentContainer(runtime: runtime, homesRoot: root.appendingPathComponent("homes")))
        let launch = try await sandbox.confine(("sleep", ["600"], []), environment: ["PATH": "/usr/bin:/bin"], cwd: repo,
                                               policy: AgentSandboxPolicy(readable: [repo]))
        XCTAssertEqual(launch.confinement, .container)
        let name = try XCTUnwrap(launch.arguments.firstIndex(of: "--name").map { launch.arguments[$0 + 1] })
        let run = Task {
            try await SystemCommandRunner().run(executable: launch.executable, arguments: launch.arguments, cwd: repo,
                                                environment: launch.environment, processGroup: true, onSpawn: nil)
        }
        try await waitUntil { Self.containerExists(name, runtime) }
        run.cancel()
        _ = try? await run.value
        launch.cleanup()
        XCTAssertFalse(Self.containerExists(name, runtime), "the container is gone with its turn")
    }

    /// The 2026-11-27 Draft seat: agy printed its result and ran on. A stand-in does the same in a
    /// real container, once leaving on SIGTERM and once ignoring it. Each run returns soon after
    /// the result line, settles as a clean exit that parses as the answer, and leaves no container.
    func testACLIThatRunsOnAfterItsResultInAContainerIsStoppedAndItsAnswerKept() async throws {
        let runtime = try readyRuntime()
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let sandbox = AgentSandbox(container: AgentContainer(runtime: runtime, homesRoot: root.appendingPathComponent("homes")))
        let result = #"{"event":"result","result":{"conversation_id":"c1","status":"SUCCESS","structured_output":{"plan":"P"}}}"#
        for (kind, prelude) in [("leaves on SIGTERM", ""), ("ignores SIGTERM", "trap '' TERM; ")] {
            let script = prelude + "printf '%s\\n' '\(result)'; while :; do sleep 1; done"
            let launch = try await sandbox.confine(("bash", ["-c", script], []), environment: ["PATH": "/usr/bin:/bin"], cwd: repo,
                                                   policy: AgentSandboxPolicy(readable: [repo]))
            XCTAssertEqual(launch.confinement, .container)
            let name = try XCTUnwrap(launch.arguments.firstIndex(of: "--name").map { launch.arguments[$0 + 1] })
            let watch = try XCTUnwrap(AgentResultWatch(agent: .gemini, label: "it", grace: 2, killAfter: 5))
            let started = Date()
            let ran = try await SystemCommandRunner().run(executable: launch.executable, arguments: launch.arguments, cwd: repo,
                                                          environment: launch.environment, processGroup: true,
                                                          onSpawn: { watch.spawned($0) }, onStdout: { watch.feed($0) })
            let settled = watch.settle(ran)
            launch.cleanup()
            XCTAssertLessThan(Date().timeIntervalSince(started), 90, "\(kind): stopped after its result, not left running")
            XCTAssertTrue(watch.stopped, kind)
            XCTAssertEqual(settled.exitCode, 0, "\(kind): \(settled.stderr)")
            let parsed = try HeadlessOutput.parse(.gemini, stdout: settled.stdout)
            XCTAssertEqual(String(decoding: parsed.structured, as: UTF8.self), #"{"plan":"P"}"#, kind)
            XCTAssertFalse(Self.containerExists(name, runtime), "\(kind): the container is gone with its turn")
        }
    }

    /// Polls `condition` for up to `seconds`: a container start on a Mac at load average 50
    /// takes tens of seconds (measured), so the default is generous.
    private func waitUntil(_ what: String = "the condition", seconds: Double = 180, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 250_000_000) }
        XCTAssertTrue(condition(), "timed out after \(Int(seconds)) s waiting for \(what)")
    }

    /// `running` leaves out a container that is only created: `docker exec` refuses it ("is not
    /// running") until its start has finished, which a loaded Mac makes take longer than a test's pause.
    static func containerExists(_ name: String, _ runtime: AgentContainerRuntime, running: Bool = false) -> Bool {
        guard let docker = runtime.docker(path: "/usr/local/bin") else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: docker)
        p.arguments = ["ps"] + (running ? [] : ["-a"]) + ["-q", "--filter", "name=^\(name)$"]
        p.standardInput = FileHandle.nullDevice
        let out = Pipe()
        p.standardOutput = out
        try? p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return !data.isEmpty
    }
}

/// A TCP listener on the Mac that counts connections.
private final class Beacon: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var count = 0
    var hits: Int { lock.lock(); defer { lock.unlock() }; return count }

    init?(address: String) {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr(address)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(sock, 16) == 0 else { close(sock); return nil }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) } }
        port = UInt16(bigEndian: addr.sin_port)
        fd = sock
        let listener = fd
        Thread.detachNewThread { [weak self] in
            while true {
                let c = accept(listener, nil, nil)
                guard c >= 0 else { return }
                self?.lock.lock(); self?.count += 1; self?.lock.unlock()
                _ = "BEACON\n".withCString { write(c, $0, 7) }
                close(c)
            }
        }
    }

    func stop() { shutdown(fd, SHUT_RDWR); close(fd) }
}
