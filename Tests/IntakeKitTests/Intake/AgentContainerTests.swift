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
        // Review F-4: Debian packages from one fixed snapshot, so the file builds the same on any day.
        XCTAssertTrue(text.contains("http://snapshot.debian.org/archive/debian/20261101T000000Z trixie main"))
        XCTAssertTrue(text.contains("http://snapshot.debian.org/archive/debian-security/20261101T000000Z trixie-security main"))
        XCTAssertFalse(text.contains("deb.debian.org"), "never the live mirror")
        for pin in ["claude-code-releases/2.1.318", "rust-v0.166.0",
                    "grok-1.0.30", "v1.18.34", "br-0.6.0", "ripgrep-15.2.0"] {
            XCTAssertTrue(text.contains(pin), "pinned: \(pin)")
        }
        XCTAssertEqual(text.components(separatedBy: "sha256sum -c").count, text.components(separatedBy: "curl -fsSL").count,
                       "every download is checked against its pinned sha256")
        for pin in ["code-mode-host:", "exec-server:"] { XCTAssertTrue(text.contains(pin), "pinned: \(pin)") }
        XCTAssertTrue(text.contains("install -m 0711 claude"), "the CLIs are execute-only, so non-dumpable")
        // Review F-1: the login is the proxy's, which logs nothing; the agent's firewall allows the proxy alone.
        XCTAssertTrue(text.contains("/opt/fd/bin/fd-proxy-init") && text.contains("access_log off"))
        XCTAssertTrue(text.contains("$ipt -P OUTPUT DROP"), "the agent's default is drop")
        XCTAssertFalse(text.contains("/run/fd-live"), "no login is ever in the agent's container")
        // Review F-5: both containers stop when Flight Deck's heartbeat does.
        XCTAssertEqual(text.components(separatedBy: "/opt/fd/bin/fd-watchdog &").count, 3)
        // Re-review F-5: the watchdog's loop forks nothing (builtins only) and fails closed.
        let watchdog = text.components(separatedBy: "<<'WATCH'")[1].components(separatedBy: "\nWATCH")[0]
        // `$((…))` is arithmetic, not a command substitution.
        let loop = watchdog.components(separatedBy: "while :; do")[1].replacingOccurrences(of: "$((", with: "")
        for fork in ["$(", "`", "sleep ", "date", "stat "] { XCTAssertFalse(loop.contains(fork), "the loop forks: \(fork)") }
        XCTAssertTrue(loop.contains("|| stop"), "a failed step stops the container")
        // Re-review NEW-1, NEW-2: the proxy accepts its agent's subnet alone, and refuses every path
        // but the allowed ones.
        XCTAssertTrue(text.contains("$ipt -P INPUT DROP") && text.contains("FD_AGENT_SUBNET"))
        XCTAssertTrue(text.contains("return 403 \"fd-proxy: path not allowed"))
        // Re-review 2, H-1: upstream gets the checked path, never the raw request line.
        XCTAssertTrue(text.contains("proxy_pass https://\\$fd_up\\$uri\\$is_args\\$args;"))
        XCTAssertFalse(text.contains(":latest"))
    }

    // MARK: - Mounts

    func testTheRepoIsReadOnlyTheWritableFoldersReadWriteAndBothKeepTheirHostPaths() throws {
        let mounts = try AgentContainer.mounts(readable: ["/Users/u/Projects/app", "/Users/u/Library/FD/intakes/1/ws"],
                                               writable: ["/Users/u/Library/FD/intakes/1/visuals/v/draft"],
                                               scratch: "/private/var/folders/x/T/fd-agent-1", userHome: "/Users/u")
        XCTAssertEqual(mounts, [
            AgentMount(source: "/Users/u/Library/FD/intakes/1/visuals/v/draft", target: "/Users/u/Library/FD/intakes/1/visuals/v/draft", readOnly: false),
            AgentMount(source: "/Users/u/Library/FD/intakes/1/ws", target: "/Users/u/Library/FD/intakes/1/ws", readOnly: true),
            AgentMount(source: "/Users/u/Projects/app", target: "/Users/u/Projects/app", readOnly: true),
            AgentMount(source: "/private/var/folders/x/T/fd-agent-1", target: "/private/var/folders/x/T/fd-agent-1", readOnly: false),
        ])
    }

    func testOverlappingFoldersMountOnceWithTheStrongerAccess() throws {
        let mounts = try AgentContainer.mounts(readable: ["/w/repo", "/w/repo/sub", "/w/draft", "/w/draft/inner"],
                                               writable: ["/w/draft", "/w/repo/out"], scratch: "/s", userHome: "/Users/u")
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
            XCTAssertThrowsError(try AgentContainer.mounts(readable: [bad], writable: [], scratch: "/s", userHome: "/Users/u"), bad) { error in
                guard case AgentContainerError.refusedMount = error else { return XCTFail("\(error)") }
            }
        }
        XCTAssertThrowsError(try AgentContainer.mounts(readable: ["/w/repo"], writable: ["/Users/u"], scratch: "/s", userHome: "/Users/u"))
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
        let args = AgentContainer.runArguments(name: "fd-agent-1", image: "flightdeck-agent:0123456789abcdef",
                                               network: "flightdeck-agent-1-net", cwd: "/w/repo",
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
                       ["NET_ADMIN", "SETUID", "SETGID", "SETPCAP", "KILL"], "only what the firewall, the drop to `agent` and the watchdog need")
        XCTAssertTrue(pair("--security-opt", "no-new-privileges"))
        XCTAssertTrue(pair("--network", "flightdeck-agent-1-net"), "the turn's internal network, never the bridge")
        XCTAssertFalse(pair("--network", "bridge"))
        XCTAssertTrue(pair("--tmpfs", "/home/agent:rw,uid=1000,gid=1000,mode=0700,size=1g"), "a fresh home every turn (F-2)")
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
        // sha256("/Users/me/.claude-radify") begins 0a2b49d1.
        XCTAssertEqual(AgentLogin.claudeService(configDirectory: "/Users/me/.claude-radify"), "Claude Code-credentials-0a2b49d1")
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

    func testALoginAboutToExpireIsNotHandedToTheProxyWhichCannotRefreshIt() {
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

    /// Review F-1: the plan's token is for the proxy alone; the agent's placeholder login never
    /// holds it.
    /// F-R18 (the maintainer's ruling): codex's plan lets exactly one wham path through, `GET
    /// /backend-api/wham/accounts/check` (its routing check, measured as needed), with no query;
    /// every other wham path stays refused. The token is the proxy's alone.
    func testCodexsPlanAllowsOnlyTheRoutingCheckAmongWhamPaths() throws {
        let codexHome = home.appendingPathComponent(".codex", isDirectory: true)
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        let exp = Int(Date().addingTimeInterval(3600 * 24).timeIntervalSince1970)
        let jwt = "x." + Data("{\"exp\":\(exp)}".utf8).base64EncodedString().replacingOccurrences(of: "=", with: "") + ".DECOY-ACCESS"
        try Data("{\"tokens\":{\"access_token\":\"\(jwt)\",\"refresh_token\":\"DECOY-REFRESH\",\"account_id\":\"acct\"}}".utf8)
            .write(to: codexHome.appendingPathComponent("auth.json"))
        let plan = try AgentLogin(keychain: { _ in nil }, userHome: home.path).stage(.codex, environment: ["CODEX_HOME": codexHome.path], arguments: [])
        XCTAssertEqual(plan.upstream, "chatgpt.com")
        XCTAssertEqual(plan.token, jwt)
        XCTAssertEqual(plan.arguments, ["-c", "chatgpt_base_url=\"https://fd-proxy:8443/backend-api/\""])
        let placeholder = String(decoding: try XCTUnwrap(plan.placeholders[".codex/auth.json"]), as: UTF8.self)
        XCTAssertFalse(placeholder.contains("DECOY"), placeholder)
        XCTAssertEqual(plan.allowedPaths.filter { $0.contains("wham") }, ["GET ^/backend-api/wham/accounts/check$"],
                       "one wham rule, GET only")
    }

    /// Grok's plan: the key is the proxy's, the placeholder carries none of it.
    func testGroksPlanGivesTheProxyTheKeyAndTheAgentAPlaceholderPointedAtTheProxy() throws {
        let grokHome = home.appendingPathComponent(".grok", isDirectory: true)
        try FileManager.default.createDirectory(at: grokHome, withIntermediateDirectories: true)
        try Data("{\"https://auth.x.ai::c\":{\"key\":\"DECOY-KEY\",\"refresh_token\":\"DECOY-REFRESH\",\"expires_at\":\"2099-01-01T00:00:00.000000Z\"}}".utf8)
            .write(to: grokHome.appendingPathComponent("auth.json"))
        let plan = try AgentLogin(keychain: { _ in nil }, userHome: home.path).stage(.grok, environment: ["GROK_HOME": grokHome.path], arguments: [])
        XCTAssertEqual(plan.upstream, "cli-chat-proxy.grok.com")
        XCTAssertEqual(plan.token, "DECOY-KEY")
        XCTAssertEqual(plan.environment["GROK_CLI_CHAT_PROXY_BASE_URL"], "http://fd-proxy:8080/v1")
        let placeholder = String(decoding: try XCTUnwrap(plan.placeholders[".grok/auth.json"]), as: UTF8.self)
        XCTAssertFalse(placeholder.contains("DECOY"), placeholder)
        XCTAssertEqual(plan.allowedPaths, AgentLogin.allowedPaths[.grok])
    }

    func testOpenCodeGoesThroughTheProxyWithItsOwnProviderOnly() throws {
        let login = AgentLogin(keychain: { _ in nil }, userHome: home.path)
        let free = try login.stage(.opencode, environment: ["OPENCODE_CONFIG_CONTENT": "{\"permission\":{\"bash\":\"allow\"}}"],
                                   arguments: ["-m", "opencode/big-pickle"])
        XCTAssertNil(free.token, "a free model sends no key")
        let config = String(decoding: Data(try XCTUnwrap(free.environment["OPENCODE_CONFIG_CONTENT"]).utf8), as: UTF8.self)
        XCTAssertTrue(config.contains("http://fd-proxy:8080/zen/v1") && config.contains("\"bash\":\"allow\""), config)
        XCTAssertEqual(free.environment["OPENCODE_DISABLE_MODELS_FETCH"], "1")

        let data = home.appendingPathComponent(".local/share/opencode", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try Data("{\"opencode\":{\"type\":\"api\",\"key\":\"K1\"},\"openai\":{\"type\":\"api\",\"key\":\"DECOY-OTHER\"}}".utf8)
            .write(to: data.appendingPathComponent("auth.json"))
        let paid = try login.stage(.opencode, environment: [:], arguments: ["-m", "opencode/big-pickle"])
        XCTAssertEqual(paid.token, "K1")
        XCTAssertFalse(paid.environment.values.joined().contains("K1"), "the key is the proxy's")
        // Stream I: another provider's model is the user's local model, or refused with why; never its key.
        XCTAssertThrowsError(try login.stage(.opencode, environment: [:], arguments: ["-m", "openai/gpt-x"])) { error in
            guard case AgentContainerError.localModelUnavailable(let why) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("no \"openai\" provider"), why)
            XCTAssertFalse(why.contains("DECOY"), why)
        }
    }

    func testClaudeReadsTheKeychainItemForItsConfigDirectory() throws {
        let exp = Int(Date().addingTimeInterval(3600 * 5).timeIntervalSince1970 * 1000)
        let asked = LockedList()
        let login = AgentLogin(keychain: { service in
            asked.append(service)
            return Data("{\"claudeAiOauth\":{\"accessToken\":\"DECOY-ACCESS\",\"refreshToken\":\"DECOY-REFRESH\",\"expiresAt\":\(exp),\"subscriptionType\":\"max\"}}".utf8)
        }, userHome: home.path)
        let plan = try login.stage(.claude, environment: ["CLAUDE_CONFIG_DIR": "/Users/me/.claude-radify"], arguments: [])
        XCTAssertEqual(asked.items, ["Claude Code-credentials-0a2b49d1"])
        XCTAssertEqual(plan.token, "DECOY-ACCESS")
        XCTAssertEqual(plan.environment["ANTHROPIC_BASE_URL"], "http://fd-proxy:8080")
        let placeholder = String(decoding: try XCTUnwrap(plan.placeholders[".claude/.credentials.json"]), as: UTF8.self)
        XCTAssertFalse(placeholder.contains("DECOY"), placeholder)
        XCTAssertTrue(placeholder.contains("max"))
    }

    func testAMissingLoginIsAReasonNotACrash() {
        let login = AgentLogin(keychain: { _ in nil }, userHome: home.path)
        XCTAssertThrowsError(try login.stage(.claude, environment: [:], arguments: [])) { error in
            guard case AgentContainerError.loginUnavailable(.claude, _) = error else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try login.stage(.grok, environment: ["GROK_HOME": home.appendingPathComponent(".grok").path], arguments: []))
        XCTAssertThrowsError(try login.stage(.gemini, environment: [:], arguments: [])) { error in
            guard case AgentContainerError.loginUnavailable(.gemini, let why) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("keychain"), why)
        }
    }

    private static func agyItem(access: String, expiry: Date) -> Data {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let json = """
            {"token":{"access_token":"\(access)","token_type":"Bearer","refresh_token":"DECOY-REFRESH","expiry":"\(formatter.string(from: expiry))","expires_in":3599},"auth_method":"consumer","id_token_email":"me@example.com"}
            """
        return Data(("go-keyring-base64:" + Data(json.utf8).base64EncodedString()).utf8)
    }

    /// agy has no base-URL setting: its turn reaches Google by name through the proxy, the real
    /// token with the proxy alone, a placeholder token file of the same shape in the agent's home.
    func testAgyGoesThroughTheProxyByNameWithAPlaceholderTokenFile() throws {
        let asked = LockedList()
        let login = AgentLogin(keychain: { service in
            asked.append(service)
            return Self.agyItem(access: "DECOY-ACCESS", expiry: Date().addingTimeInterval(55 * 60))
        }, userHome: home.path)
        let plan = try login.stage(.gemini, environment: [:], arguments: ["-p", "hi"])
        XCTAssertEqual(asked.items, ["gemini"])
        XCTAssertEqual(plan.token, "DECOY-ACCESS")
        XCTAssertEqual(plan.upstream, "daily-cloudcode-pa.googleapis.com")
        XCTAssertTrue(plan.byName)
        XCTAssertEqual(plan.networkAliases, ["fd-proxy", "daily-cloudcode-pa.googleapis.com", "www.googleapis.com"])
        XCTAssertEqual(plan.otherHosts, [AgentProxyHost(host: "www.googleapis.com", allowedPaths: ["GET ^/oauth2/v2/userinfo$"])])
        XCTAssertEqual(plan.environment["SSL_CERT_FILE"], "/tmp/fd-ca-bundle.pem")
        XCTAssertEqual(plan.environment["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"], "1")
        let file = String(decoding: try XCTUnwrap(plan.placeholders[".gemini/antigravity-cli/antigravity-oauth-token"]), as: UTF8.self)
        XCTAssertFalse(file.contains("DECOY"), file)
        XCTAssertTrue(file.contains("me@example.com") && file.contains("2100-01-01"), file)
        let project = try XCTUnwrap(plan.placeholders[".gemini/config/projects/flight-deck-planning.json"], "the rules go in with it")
        let grants = try XCTUnwrap((try JSONSerialization.jsonObject(with: project) as? [String: Any])?["permissionGrants"] as? [String: Any])
        let rules = try XCTUnwrap(grants["permissionGrants"] as? [String: [String]])
        // In the container the mounts are the boundary: every command runs (a refused one ended
        // the turn, 2026-11-27), and agy's own editor stays refused.
        XCTAssertEqual(rules["allow"], ["read_file(/)", "command(*)"])
        XCTAssertEqual(rules["deny"], ["write_file(/)"])
        XCTAssertNotEqual(project, GeminiPlanningProject.fileContents(), "the Mac's copy keeps its command list")
        XCTAssertEqual(plan.upstreamSpec, """
            daily-cloudcode-pa.googleapis.com bearer
            allow ANY ^/v1internal:(loadCodeAssist|fetchAvailableModels|fetchUserInfo|fetchAdminControls|streamGenerateContent)$
            host www.googleapis.com
            allow GET ^/oauth2/v2/userinfo$
            byname

            """)
        XCTAssertNoThrow(try AgentProxyRules(plan), "the rules are ones the proxy accepts")
    }

    /// A Google token short of `geminiMinimumLife` is refreshed by agy on the Mac once, and the
    /// fresh one is staged. One still short after that is refused.
    func testAnExpiringAgyTokenIsRefreshedOnTheMacFirst() throws {
        let fresh = LockedBox<Bool>()
        let refreshes = LockedList()
        let login = AgentLogin(keychain: { _ in
            fresh.value == true ? Self.agyItem(access: "FRESH", expiry: Date().addingTimeInterval(59 * 60))
                : Self.agyItem(access: "STALE", expiry: Date().addingTimeInterval(60))
        }, userHome: home.path, refresh: { agent, _ in refreshes.append(agent.rawValue); fresh.set(true) })
        XCTAssertEqual(try login.stage(.gemini, environment: [:], arguments: []).token, "FRESH")
        XCTAssertEqual(refreshes.items, ["gemini"])

        let stuck = AgentLogin(keychain: { _ in Self.agyItem(access: "STALE", expiry: Date().addingTimeInterval(60)) },
                               userHome: home.path, refresh: { _, _ in })
        XCTAssertThrowsError(try stuck.stage(.gemini, environment: [:], arguments: [])) { error in
            guard case AgentContainerError.loginUnavailable(.gemini, let why) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("expires"), why)
        }
    }

    /// Re-review NEW-2: each CLI's proxy passes only its inference paths, never the account,
    /// cloud-task or remote-control ones, and every rule is one `fd-proxy-init` accepts.
    func testEachCLIsProxyAllowsOnlyItsInferencePaths() throws {
        func allows(_ agent: AgentID, _ path: String) -> Bool {
            (AgentLogin.allowedPaths[agent] ?? []).contains { rule in
                let regex = String(rule.split(separator: " ").last ?? "")
                return path.range(of: regex, options: .regularExpression) != nil
            }
        }
        XCTAssertTrue(allows(.claude, "/v1/messages"))
        XCTAssertTrue(allows(.grok, "/v1/responses"))
        XCTAssertTrue(allows(.codex, "/backend-api/codex/responses"))
        XCTAssertTrue(allows(.codex, "/backend-api/wham/accounts/check"))
        for path in ["/backend-api/wham/tasks", "/backend-api/wham/remote/control/server/enroll", "/backend-api/wham/pair",
                     "/backend-api/wham/rate-limit-reset-credits/consume", "/backend-api/wham/settings/user",
                     "/backend-api/wham/accounts/check/x", "/backend-api/wham/accounts/checkx"] {
            XCTAssertFalse(allows(.codex, path), path)
        }
        XCTAssertTrue(allows(.opencode, "/zen/v1/chat/completions"))
        for path in ["/v1/code/sessions/x", "/v1/code/triggers", "/v1/environments", "/v1/files", "/api/oauth/profile",
                     "/v1/messages/../code/triggers", "/v1/messagesX"] {
            XCTAssertFalse(allows(.claude, path), path)
        }
        for path in ["/v1/sessions/x/signals", "/v1/traces", "/v1/bundle/archive", "/v1/responses/../sessions/x"] {
            XCTAssertFalse(allows(.grok, path), path)
        }
        XCTAssertTrue(allows(.gemini, "/v1internal:streamGenerateContent"))
        XCTAssertTrue(allows(.gemini, "/v1internal:loadCodeAssist"))
        for path in ["/v1internal:listExperiments", "/v1internal:writeTrajectoryAcls", "/v1internal:retrieveUserQuotaSummary",
                     "/v1internal:streamGenerateContentX", "/log", "/v1internal:onboardUser"] {
            XCTAssertFalse(allows(.gemini, path), path)
        }
        for rules in AgentLogin.allowedPaths.values {
            for rule in rules {
                let parts = rule.split(separator: " ").map(String.init)
                XCTAssertEqual(parts.count, 2, rule)
                XCTAssertTrue(["GET", "ANY"].contains(parts[0]), rule)
                let regex = parts[1]
                XCTAssertTrue(regex.hasPrefix("^/") && regex.hasSuffix("$"), rule)
                XCTAssertNil(regex.rangeOfCharacter(from: CharacterSet(charactersIn: "\\{}\" ;")), "fd-proxy-init refuses \(rule)")
            }
        }
    }

    // MARK: - Sessions (review F-2, F-3)

    /// Only transcript-shaped files cross between turns: the reviewer's three plants (an opencode
    /// plugin, codex `AGENTS.md`, grok `bin/`) and anything else stay behind, and no link is
    /// followed, in or out.
    func testOnlyTranscriptsCrossBetweenTurnsAndNoLinkIsFollowed() throws {
        let out = root.appendingPathComponent("out", isDirectory: true), store = root.appendingPathComponent("store", isDirectory: true)
        let mac = root.appendingPathComponent("mac", isDirectory: true)
        func put(_ path: String, _ text: String = "x", mode: Int16 = 0o644) throws {
            let url = out.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            chmod(url.path, mode_t(mode))
        }
        try put(".codex/sessions/2026/11/04/rollout-1.jsonl", "{}", mode: 0o755)
        try put(".codex/AGENTS.md", "planted")
        try put(".codex/sessions/2026/11/04/notes.md", "planted")
        try put(".config/opencode/plugin/x.js", "planted")
        try put(".grok/bin/x", "planted")
        try put(".grok/sessions/%2Fw/abc/chat_history.jsonl", "{}")
        try FileManager.default.createDirectory(at: mac, withIntermediateDirectories: true)
        try Data("MAC-DECOY".utf8).write(to: mac.appendingPathComponent("rollout-2.jsonl"))
        try FileManager.default.createSymbolicLink(atPath: out.appendingPathComponent(".codex/sessions/2026/11/linked").path,
                                                   withDestinationPath: mac.path)
        try FileManager.default.createSymbolicLink(atPath: out.appendingPathComponent(".codex/sessions/2026/11/04/rollout-3.jsonl").path,
                                                   withDestinationPath: mac.appendingPathComponent("rollout-2.jsonl").path)

        let roots = AgentSessions.roots(.codex, cwd: "/w") + AgentSessions.roots(.grok, cwd: "/w") + AgentSessions.roots(.opencode, cwd: "/w")
        AgentSessions.copy(roots, from: out, to: store)
        let copied = (FileManager.default.enumerator(atPath: store.path)?.allObjects as? [String] ?? []).filter {
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: store.appendingPathComponent($0).path, isDirectory: &isDir) && !isDir.boolValue
        }.sorted()
        XCTAssertEqual(copied, [".codex/sessions/2026/11/04/rollout-1.jsonl", ".grok/sessions/%2Fw/abc/chat_history.jsonl"])
        var info = stat()
        XCTAssertEqual(stat(store.appendingPathComponent(".codex/sessions/2026/11/04/rollout-1.jsonl").path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600, "never executable")

        // Teardown removes the turn's folders without following the agent's links (F-3).
        try FileManager.default.createSymbolicLink(atPath: out.appendingPathComponent(".codex/home").path, withDestinationPath: mac.path)
        AgentContainer.removeTurnFolder(out)
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))
        XCTAssertEqual(try String(contentsOf: mac.appendingPathComponent("rollout-2.jsonl"), encoding: .utf8), "MAC-DECOY")
    }

    /// Review F-5: a login a crash left staged is removed at the next launch; a live turn's isn't.
    func testALoginACrashLeftBehindIsRemovedAtTheNextLaunch() throws {
        let temp = root.appendingPathComponent("tmp", isDirectory: true)
        let stale = temp.appendingPathComponent("fd-agent-AAAA-login", isDirectory: true)
        let live = temp.appendingPathComponent("fd-agent-BBBB-login", isDirectory: true)
        let other = temp.appendingPathComponent("someone-elses-login", isDirectory: true)
        for folder in [stale, live, other] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("DECOY-TOKEN".utf8).write(to: folder.appendingPathComponent("token"))
        }
        let old = Date().addingTimeInterval(-1200)
        for folder in [stale, other] { try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: folder.path) }
        AgentContainer.removeStaleTurnFolders(in: temp)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.path), "a live turn's folder stays")
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path), "nothing that isn't Flight Deck's")
    }

    /// Final review W-1: a turn that has run for two hours, far past the old ten-minute age limit,
    /// keeps every folder while another launch sweeps, because its owner marker names a runner
    /// that is still running. Turns whose runner is gone (an exited pid, or this pid with another
    /// start time, as after a reuse) lose theirs, marker last.
    func testALiveTurnKeepsItsFoldersHoweverOldWhileAnotherLaunchSweeps() throws {
        let temp = root.appendingPathComponent("tmp", isDirectory: true)
        let exited = Process()
        exited.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        exited.standardInput = FileHandle.nullDevice
        try exited.run()
        exited.waitUntilExit()
        let start = try XCTUnwrap(Self.processStart(getpid()))
        let turns = ["fd-agent-LIVE0001": "\(getpid()):\(start)", "fd-agent-GONE0001": "\(exited.processIdentifier):\(start)",
                     "fd-agent-REUSED01": "\(getpid()):\(start - 100)"]
        let old = Date().addingTimeInterval(-2 * 3600)
        for (turn, owner) in turns {
            for suffix in ["login", "seed", "out", "tls", "hb"] {
                let folder = temp.appendingPathComponent("\(turn)-\(suffix)", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data("{\"turn\":1}".utf8).write(to: folder.appendingPathComponent("chat_history.jsonl"))
                try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: folder.path)
            }
            let marker = temp.appendingPathComponent("\(turn)-owner")
            try Data(owner.utf8).write(to: marker)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: marker.path)
        }
        // A crash between the marker and the folders leaves a marker alone; it goes with its runner.
        try Data("\(exited.processIdentifier):\(start)".utf8).write(to: temp.appendingPathComponent("fd-agent-BARE0001-owner"))
        AgentContainer.removeStaleTurnFolders(in: temp)
        let left = try FileManager.default.contentsOfDirectory(atPath: temp.path).sorted()
        XCTAssertEqual(left, ["hb", "login", "out", "owner", "seed", "tls"].map { "fd-agent-LIVE0001-\($0)" },
                       "only the live turn's folders and marker stay")
        XCTAssertTrue(FileManager.default.fileExists(atPath: temp.appendingPathComponent("fd-agent-LIVE0001-out/chat_history.jsonl").path),
                      "its session output is still there for teardown")
    }

    // MARK: - The session store (final review W-2)

    private func put(_ text: String, at path: String, under base: URL, age: TimeInterval = 0) throws {
        let url = base.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        if age > 0 { try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path) }
    }

    private func files(under base: URL) -> [String] {
        (FileManager.default.enumerator(atPath: base.path)?.allObjects as? [String] ?? []).filter {
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: base.appendingPathComponent($0).path, isDirectory: &isDir) && !isDir.boolValue
                && !($0 as NSString).lastPathComponent.hasPrefix(".fd-")
        }.sorted()
    }

    private func text(_ path: String, under base: URL) -> String? {
        try? String(contentsOf: base.appendingPathComponent(path), encoding: .utf8)
    }

    /// Two overlapping claude turns on one store: R starts a session of its own and ends last;
    /// T resumes S and adds a turn. Each is seeded with only the session it resumes; each brings
    /// back only the files it changed or made. R's out still holding S as it was seeded (an
    /// unchanged copy) never reverts T's turn, and a session neither touched stays as it was.
    func testOverlappingTurnsEachKeepTheirOwnTranscript() throws {
        let roots = AgentSessions.roots(.claude, cwd: "/w")
        let project = try XCTUnwrap(roots.first?.path)
        let store = root.appendingPathComponent("store"), turns = root.appendingPathComponent("turns")
        try put("t1\n", at: "\(project)/S.jsonl", under: store)
        try put("other\n", at: "\(project)/O.jsonl", under: store)
        let rSeed = turns.appendingPathComponent("r-seed"), rOut = turns.appendingPathComponent("r-out")
        let tSeed = turns.appendingPathComponent("t-seed"), tOut = turns.appendingPathComponent("t-out")

        AgentSessions.seed(roots, session: nil, from: store, to: rSeed)
        XCTAssertEqual(files(under: rSeed), [], "a new session is seeded with none of the store's")
        AgentSessions.seed(roots, session: "S", from: store, to: tSeed)
        XCTAssertEqual(files(under: tSeed), ["\(project)/S.jsonl"], "a resumed one with itself alone")

        try put("t1\nt2\n", at: "\(project)/S.jsonl", under: tOut)
        // R, as if it had been seeded with S too, hands S back unchanged with its own new session.
        try put("t1\n", at: "\(project)/S.jsonl", under: rSeed)
        try put("t1\n", at: "\(project)/S.jsonl", under: rOut)
        try put("r1\n", at: "\(project)/R.jsonl", under: rOut)

        XCTAssertEqual(AgentSessions.merge(roots, from: tOut, seed: tSeed, to: store), ["\(project)/S.jsonl"])
        XCTAssertEqual(AgentSessions.merge(roots, from: rOut, seed: rSeed, to: store), ["\(project)/R.jsonl"], "never S: R didn't change it")
        XCTAssertEqual(text("\(project)/S.jsonl", under: store), "t1\nt2\n", "T's turn survives R's later end")
        XCTAssertEqual(text("\(project)/R.jsonl", under: store), "r1\n")
        XCTAssertEqual(text("\(project)/O.jsonl", under: store), "other\n")

        // Both changed S: the newer write wins, whichever merges last.
        let older = turns.appendingPathComponent("older-out"), olderSeed = turns.appendingPathComponent("older-seed")
        try put("t1\n", at: "\(project)/S.jsonl", under: olderSeed)
        try put("t1\nstale\n", at: "\(project)/S.jsonl", under: older, age: 60)
        XCTAssertEqual(AgentSessions.merge(roots, from: older, seed: olderSeed, to: store), [])
        XCTAssertEqual(text("\(project)/S.jsonl", under: store), "t1\nt2\n", "an older write never replaces a newer one")
    }

    /// Codex and grok name a session differently: codex by the id at the end of its rollout file,
    /// grok by its folder. Grok's per-project prompt history is every session's, so it is seeded too.
    func testOnlyTheResumedSessionIsSeededForEachCLI() throws {
        let store = root.appendingPathComponent("store"), seed = root.appendingPathComponent("seed")
        let id = "01a198b0-2f28-7510-80ab-49f9c64312a3", other = "01a198b0-66a3-7721-a5d4-0d28bb963fed"
        try put("{}", at: ".codex/sessions/2026/11/01/rollout-2026-11-01T13-57-25-\(id).jsonl", under: store)
        try put("{}", at: ".codex/sessions/2026/11/01/rollout-2026-11-01T13-57-39-\(other).jsonl", under: store)
        try put("{}", at: ".grok/sessions/%2Fw/g1/chat_history.jsonl", under: store)
        try put("{}", at: ".grok/sessions/%2Fw/g2/chat_history.jsonl", under: store)
        try put("{}", at: ".grok/sessions/%2Fw/prompt_history.jsonl", under: store)
        AgentSessions.seed(AgentSessions.roots(.codex, cwd: "/w"), session: id, from: store, to: seed)
        AgentSessions.seed(AgentSessions.roots(.grok, cwd: "/w"), session: "g1", from: store, to: seed)
        XCTAssertEqual(files(under: seed), [".codex/sessions/2026/11/01/rollout-2026-11-01T13-57-25-\(id).jsonl",
                                            ".grok/sessions/%2Fw/g1/chat_history.jsonl", ".grok/sessions/%2Fw/prompt_history.jsonl"])
    }

    /// The store is pruned: a session no thread or seat names and older than 30 days goes; one an
    /// intake names stays at any age, and so does a new one. Over the size cap, the oldest go
    /// first, unreferenced before referenced, never one written in the last day. Each prune says
    /// what it removed, and says so when it removed nothing or skipped a step.
    func testThePruneDropsOldUnreferencedSessionsAndKeepsToTheCap() throws {
        let homes = root.appendingPathComponent("agent-containers"), intakes = root.appendingPathComponent("intakes")
        let project = ".claude/projects/-w"
        let store = homes.appendingPathComponent("claude-0123456789abcdef")
        let day: TimeInterval = 86_400
        try put(String(repeating: "x", count: 100), at: "\(project)/old-unref.jsonl", under: store, age: 40 * day)
        try put(String(repeating: "x", count: 100), at: "\(project)/old-ref.jsonl", under: store, age: 40 * day)
        try put(String(repeating: "x", count: 100), at: "\(project)/mid-ref.jsonl", under: store, age: 5 * day)
        try put(String(repeating: "x", count: 100), at: "\(project)/new-unref.jsonl", under: store)
        try put(#"{"sessionID" : "old-ref", "x": 1}"#, at: "\(UUID().uuidString)/threads/t1/thread.json", under: intakes)
        try put(#"{"seats":[{"sessionID":"mid-ref"}]}"#, at: "\(UUID().uuidString)/tape.json", under: intakes)

        let referenced = try XCTUnwrap(AgentSessions.referencedSessions(intakes: intakes))
        XCTAssertEqual(referenced, ["old-ref", "mid-ref"])
        let aged = AgentSessions.prune(homesRoot: homes, referenced: referenced)
        XCTAssertEqual(aged.removed, ["claude-0123456789abcdef/old-unref"])
        XCTAssertTrue(aged.summary.contains("removed 1 session"), aged.summary)
        XCTAssertEqual(files(under: store), ["\(project)/mid-ref.jsonl", "\(project)/new-unref.jsonl", "\(project)/old-ref.jsonl"])

        let capped = AgentSessions.prune(homesRoot: homes, referenced: referenced, cap: 200)
        XCTAssertEqual(capped.removed, ["claude-0123456789abcdef/old-ref"], "the oldest referenced, while new-unref is a day young")
        XCTAssertEqual(files(under: store), ["\(project)/mid-ref.jsonl", "\(project)/new-unref.jsonl"])
        XCTAssertTrue(capped.summary.contains("over the"), capped.summary)

        let unknown = AgentSessions.prune(homesRoot: homes, referenced: nil)
        XCTAssertEqual(unknown.removed, [])
        XCTAssertTrue(unknown.summary.contains("skipped"), "never skips silently: \(unknown.summary)")
        XCTAssertTrue(AgentSessions.prune(homesRoot: homes, referenced: referenced).summary.contains("removed nothing"))
    }

    static func processStart(_ pid: Int32) -> Int? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return Int(info.kp_proc.p_starttime.tv_sec)
    }

    /// Review F-7: what the thread header shows while the image builds, read from the status
    /// another Flight Deck process writes.
    func testTheBuildStatusReadsAsProgress() throws {
        typealias Status = AgentContainerRuntime.BuildStatus
        XCTAssertEqual(Status(tag: "t", state: .building, updated: Date()).label, "Preparing the agent image…")
        XCTAssertEqual(Status(tag: "t", state: .building, step: 5, of: 9, updated: Date()).label, "Preparing the agent image… 44%")
        XCTAssertEqual(Status(tag: "t", state: .failed, updated: Date()).label, "The agent image could not be built")
        XCTAssertNil(Status(tag: "t", state: .ready, updated: Date()).label)

        let runtime = AgentContainerRuntime(docker: "/nonexistent", dockerfile: Data("FROM x\n".utf8),
                                            stateFolder: root.appendingPathComponent("image"), sockets: [])
        try FileManager.default.createDirectory(at: runtime.stateFolder, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        func put(_ status: Status) throws { try encoder.encode(status).write(to: runtime.statusFile) }
        try put(Status(tag: try XCTUnwrap(runtime.imageTag), state: .building, step: 3, of: 7, updated: Date()))
        XCTAssertEqual(runtime.buildStatus()?.label, "Preparing the agent image… 29%")
        try put(Status(tag: "flightdeck-agent:another", state: .building, updated: Date()))
        XCTAssertNil(runtime.buildStatus(), "another build's status is not this one's")
        try put(Status(tag: try XCTUnwrap(runtime.imageTag), state: .building, updated: Date().addingTimeInterval(-900)))
        XCTAssertNil(runtime.buildStatus(), "a build that stopped reporting ten minutes ago died")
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
