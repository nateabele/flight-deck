import Darwin
import XCTest
@testable import IntakeKit

/// `AgentLocalModel` (planning v2 wave 2, stream I): an opencode turn on a provider other than
/// `opencode` reaches the user's local model through Flight Deck's login proxy, chat paths only.
/// These pin which config opencode really reads (measured on 1.18.34: `config.json`, then
/// `opencode.json`, then `opencode.jsonc` in the config folder, then `OPENCODE_CONFIG`, each
/// deep-merged over the last), the loopback-only upstream, and the plan `AgentLogin.stage` makes.
final class AgentLocalModelTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("fdlm-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ text: String, _ relative: String) throws {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func provider(_ base: String, npm: String = "@ai-sdk/openai-compatible", extra: String = "") -> String {
        #"{"provider":{"ollama":{"npm":"\#(npm)","name":"Ollama (local)","options":{"baseURL":"\#(base)"\#(extra)},"models":{"llama3.2:latest":{"name":"llama3.2:latest","tool_call":true}}}}}"#
    }

    // MARK: - Config

    func testJSONCCommentsAndTrailingCommasParseAndStringsKeepTheirSlashes() throws {
        let text = """
            // a comment
            { "a": "http://x//y", /* block, with "quotes" */ "b": [1, 2,], "c": "/* not a comment */",
              "d": { "e": "\\"//\\"", }, }
            """
        let object = try XCTUnwrap(AgentLocalModel.jsonc(Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(object["a"] as? String, "http://x//y")
        XCTAssertEqual(object["b"] as? [Int], [1, 2])
        XCTAssertEqual(object["c"] as? String, "/* not a comment */")
        XCTAssertEqual((object["d"] as? [String: Any])?["e"] as? String, "\"//\"")
        XCTAssertNil(AgentLocalModel.jsonc(Data("{ not json".utf8)))
    }

    /// Measured on opencode 1.18.34 with five stand-in servers: each later file wins, key by key.
    func testTheConfigFilesMergeInOpencodesOrderUnderXDGConfigHomeThenOPENCODECONFIG() throws {
        try write(provider("http://127.0.0.1:1/v1"), "xdg/opencode/config.json")
        try write(#"{"provider":{"ollama":{"options":{"baseURL":"http://127.0.0.1:2/v1"}}}}"#, "xdg/opencode/opencode.json")
        try write("// jsonc\n{\"provider\":{\"ollama\":{\"options\":{\"baseURL\":\"http://127.0.0.1:3/v1\",},},},}", "xdg/opencode/opencode.jsonc")
        try write(#"{"model":"ollama/llama3.2:latest"}"#, "custom.json")
        let env = ["XDG_CONFIG_HOME": root.appendingPathComponent("xdg").path, "OPENCODE_CONFIG": root.appendingPathComponent("custom.json").path]
        let config = AgentLocalModel.userConfig(environment: env, userHome: "/nonexistent")
        let ollama = try XCTUnwrap((config.merged["provider"] as? [String: Any])?["ollama"] as? [String: Any])
        XCTAssertEqual((ollama["options"] as? [String: Any])?["baseURL"] as? String, "http://127.0.0.1:3/v1", "opencode.jsonc wins over opencode.json")
        XCTAssertEqual(ollama["npm"] as? String, "@ai-sdk/openai-compatible", "config.json's keys stay where nothing overrides them")
        XCTAssertEqual(config.merged["model"] as? String, "ollama/llama3.2:latest", "OPENCODE_CONFIG is merged last")
        XCTAssertEqual(config.files.map { URL(fileURLWithPath: $0).lastPathComponent }, ["config.json", "opencode.json", "opencode.jsonc", "custom.json"])
    }

    func testWithoutXDGConfigHomeTheConfigIsUnderTheHomesDotConfig() throws {
        try write(provider("http://localhost:8787/v1"), "home/.config/opencode/opencode.json")
        let config = AgentLocalModel.userConfig(environment: [:], userHome: root.appendingPathComponent("home").path)
        XCTAssertNotNil((config.merged["provider"] as? [String: Any])?["ollama"])
        XCTAssertEqual(config.files, [root.appendingPathComponent("home/.config/opencode/opencode.json").path])
    }

    func testTheModelArgumentOrTheConfigsDefaultPicksTheProvider() throws {
        try write(provider("http://localhost:8787/v1") .replacingOccurrences(of: #"{"provider""#, with: #"{"model":"ollama/llama3.2:latest","provider""#),
                  "home/.config/opencode/opencode.json")
        let home = root.appendingPathComponent("home").path
        let chosen = try XCTUnwrap(try AgentLocalModel.provider(model: nil, environment: [:], userHome: home))
        XCTAssertEqual(chosen.name, "ollama")
        XCTAssertEqual(chosen.model, "ollama/llama3.2:latest")
        XCTAssertTrue(chosen.fromConfigDefault)
        XCTAssertEqual(chosen.upstream.url, "http://localhost:8787/v1")
        XCTAssertEqual(chosen.upstream.models, ["llama3.2:latest"])
        let named = try XCTUnwrap(try AgentLocalModel.provider(model: "ollama/qwen3-coder:32k", environment: [:], userHome: home))
        XCTAssertEqual(named.model, "ollama/qwen3-coder:32k")
        XCTAssertFalse(named.fromConfigDefault)
        XCTAssertNil(try AgentLocalModel.provider(model: "opencode/big-pickle", environment: [:], userHome: home), "OpenCode's own models keep the Zen path")
    }

    func testAMissingProviderOrBaseURLIsRefusedWithAReadableReason() throws {
        let home = root.appendingPathComponent("home").path
        try write(provider("http://localhost:8787/v1"), "home/.config/opencode/opencode.json")
        XCTAssertThrowsError(try AgentLocalModel.provider(model: "lmstudio/x", environment: [:], userHome: home)) { error in
            XCTAssertTrue("\(error)".contains("no \"lmstudio\" provider"), "\(error)")
        }
        // The maintainer's config on 2026-11-05: the key is `_baseURL`, which opencode 1.18.34 ignores
        // (measured: "undefined/chat/completions" cannot be parsed as a URL).
        try write(provider("x").replacingOccurrences(of: #""baseURL":"x""#, with: #""_baseURL":"http://localhost:8787/v1""#),
                  "home/.config/opencode/opencode.json")
        XCTAssertThrowsError(try AgentLocalModel.provider(model: "ollama/llama3.2:latest", environment: [:], userHome: home)) { error in
            XCTAssertTrue("\(error)".contains("no options.baseURL") && "\(error)".contains("_baseURL"), "\(error)")
        }
        try write(provider("http://localhost:11434", npm: "ollama-ai-provider"), "home/.config/opencode/opencode.json")
        XCTAssertThrowsError(try AgentLocalModel.provider(model: "ollama/llama3.2:latest", environment: [:], userHome: home)) { error in
            XCTAssertTrue("\(error)".contains("OpenAI-compatible"), "\(error)")
        }
        try write(provider("{env:OLLAMA_URL}/v1"), "home/.config/opencode/opencode.json")
        XCTAssertThrowsError(try AgentLocalModel.provider(model: "ollama/llama3.2:latest", environment: [:], userHome: home))
        XCTAssertThrowsError(try AgentLocalModel.provider(model: nil, environment: [:], userHome: root.appendingPathComponent("nobody").path)) { error in
            XCTAssertTrue("\(error)".contains("no model"), "\(error)")
        }
    }

    /// Review I, L-2: each model keeps only its descriptive fields; a per-model `options` or
    /// `headers` (where a key could sit) never reaches the agent. The upstream knows the model names.
    func testEachModelKeepsOnlyItsDescriptiveFields() throws {
        try write(#"{"provider":{"ollama":{"npm":"@ai-sdk/openai-compatible","options":{"baseURL":"http://localhost:8787/v1"},"models":{"a":{"name":"A","limit":{"context":4096,"output":512},"tool_call":true,"options":{"apiKey":"DECOY-M"},"headers":{"Authorization":"DECOY-H"},"provider":{"npm":"x"}},"b":{}}}}}"#,
                  "home/.config/opencode/opencode.json")
        let chosen = try XCTUnwrap(try AgentLocalModel.provider(model: "ollama/a", environment: [:], userHome: root.appendingPathComponent("home").path))
        let models = try XCTUnwrap(chosen.block["models"] as? [String: [String: Any]])
        XCTAssertEqual(Set(models.keys), ["a", "b"])
        XCTAssertEqual(Set(try XCTUnwrap(models["a"]).keys), ["name", "limit", "tool_call"])
        let text = String(decoding: try JSONSerialization.data(withJSONObject: chosen.block), as: UTF8.self)
        XCTAssertFalse(text.contains("DECOY"), text)
        XCTAssertEqual(chosen.upstream.models, ["a", "b"])
    }

    /// Re-review I, info: opencode 1.18.34 sends a model's `id` as the API name (measured: key
    /// `alias` with `"id":"real-name"` went out as `"model":"real-name"`), so `id` is kept and is
    /// the name a body may carry.
    func testAModelsIDIsKeptAndIsTheNameABodyMayCarry() throws {
        try write(#"{"provider":{"ollama":{"npm":"@ai-sdk/openai-compatible","options":{"baseURL":"http://localhost:8787/v1"},"models":{"alias":{"id":"real-name","name":"A"},"plain":{}}}}}"#,
                  "home/.config/opencode/opencode.json")
        let chosen = try XCTUnwrap(try AgentLocalModel.provider(model: "ollama/alias", environment: [:], userHome: root.appendingPathComponent("home").path))
        XCTAssertEqual((chosen.block["models"] as? [String: [String: Any]])?["alias"]?["id"] as? String, "real-name")
        XCTAssertEqual(chosen.upstream.models, ["plain", "real-name"])
    }

    // MARK: - The upstream: loopback only

    func testOnlyLoopbackHTTPUpstreamsAreAcceptedAndLocalhostIsResolvedHere() throws {
        let local = try AgentLocalUpstream.parse("http://localhost:8787/v1")
        XCTAssertEqual(local.host, "127.0.0.1", "localhost is 127.0.0.1, never DNS's answer")
        XCTAssertEqual(local.port, 8787)
        XCTAssertFalse(local.tls)
        XCTAssertEqual(local.basePath, "/v1")
        XCTAssertEqual(local.hostHeader, "127.0.0.1:8787")
        XCTAssertEqual(local.url, "http://localhost:8787/v1")
        XCTAssertEqual(try AgentLocalUpstream.parse("http://127.0.0.1:11434").basePath, "")
        XCTAssertEqual(try AgentLocalUpstream.parse("HTTP://LOCALHOST/v1/").port, 80)
        XCTAssertEqual(try AgentLocalUpstream.parse("http://LOCALHOST/v1/").basePath, "/v1")
        let six = try AgentLocalUpstream.parse("https://[::1]:9443/api/v1")
        XCTAssertEqual(six.host, "::1"); XCTAssertTrue(six.tls); XCTAssertEqual(six.hostHeader, "[::1]:9443")
        XCTAssertEqual(try AgentLocalUpstream.parse("https://127.0.0.1/v1").port, 443)
        for hostile in ["http://127.0.0.1.nip.io:8787/v1", "http://localhost.evil.com/v1", "http://0.0.0.0:11434/v1",
                        "http://[::ffff:127.0.0.1]:11434/v1", "http://a@evil.com/v1", "http://localhost@evil.com/v1",
                        "http://127.0.0.1:8787@evil.com/v1", "ftp://localhost/v1", "file:///tmp/x", "localhost:8787/v1",
                        "http://192.168.1.10:11434/v1", "https://api.openai.com/v1", "http://127.1:11434/v1", "http://2130706433/v1",
                        "http://localhost.:8787/v1", "http://localhost:0/v1", "http://localhost:99999/v1", "http://localhost:80a/v1",
                        "http://localhost:8787/v1?x=1", "http://localhost:8787/v1#f", "http://localhost:8787/a/../v1",
                        "http://localhost:8787/%761", "http://localhost:8787//v1", "http://[::1/v1", "http://[0:0:0:0:0:0:0:1]/v1",
                        "http://localhost\\@evil.com/v1", "http:// localhost/v1", ""] {
            XCTAssertThrowsError(try AgentLocalUpstream.parse(hostile), "\(hostile) must be refused") { error in
                XCTAssertTrue("\(error)".contains("loopback") || "\(error)".contains("base URL"), "\(hostile): \(error)")
            }
        }
    }

    /// Decision 3: exactly `POST <base>/chat/completions` and `GET <base>/models`.
    func testTheAllowedPathsAreTheChatAndModelsPathsUnderTheBase() throws {
        XCTAssertEqual(try AgentLocalUpstream.parse("http://localhost:8787/v1").allowedPaths,
                       ["POST ^/v1/chat/completions$", "GET ^/v1/models$"])
        XCTAssertEqual(try AgentLocalUpstream.parse("http://localhost:1234/api.v1").allowedPaths,
                       ["POST ^/api[.]v1/chat/completions$", "GET ^/api[.]v1/models$"], "a dot in the base matches a dot alone")
        XCTAssertEqual(try AgentLocalUpstream.parse("http://localhost:11434").allowedPaths, ["POST ^/chat/completions$", "GET ^/models$"])
    }

    // MARK: - The plan

    private func stagedHome(_ base: String = "http://localhost:8787/v1", extra: String = "") throws -> String {
        try write(provider(base, extra: extra), "home/.config/opencode/opencode.json")
        return root.appendingPathComponent("home").path
    }

    func testAnOllamaTurnIsPlannedToTheLoopbackUpstreamWithNoCredentialAndChatPathsOnly() throws {
        let server = try XCTUnwrap(LocalModelListener())
        defer { server.stop() }
        let home = try stagedHome("http://localhost:\(server.port)/v1", extra: #","apiKey":"DECOY-LOCAL-KEY","headers":{"Authorization":"Bearer DECOY-HDR"}"#)
        let login = AgentLogin(keychain: { _ in nil }, userHome: home)
        let plan = try login.stage(.opencode, environment: ["OPENCODE_CONFIG_CONTENT": #"{"permission":{"bash":"allow"}}"#],
                                   arguments: ["run", "-m", "ollama/llama3.2:latest", "--", "hi"])
        XCTAssertEqual(plan.upstream, "127.0.0.1")
        XCTAssertNil(plan.token, "the local endpoint gets no credential")
        var expected = try AgentLocalUpstream.parse("http://localhost:\(server.port)/v1")
        expected.models = ["llama3.2:latest"]
        XCTAssertEqual(plan.local, expected)
        XCTAssertEqual(plan.allowedPaths, ["POST ^/v1/chat/completions$", "GET ^/v1/models$"])
        XCTAssertTrue(plan.placeholders.isEmpty)
        let content = try XCTUnwrap(plan.environment["OPENCODE_CONFIG_CONTENT"])
        XCTAssertFalse(content.contains("DECOY"), "no key or header from the user's provider reaches the agent: \(content)")
        let config = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
        XCTAssertNotNil(config["permission"], "the turn's own settings stay")
        let ollama = try XCTUnwrap((config["provider"] as? [String: Any])?["ollama"] as? [String: Any])
        XCTAssertEqual(ollama["npm"] as? String, "@ai-sdk/openai-compatible")
        XCTAssertEqual(ollama["options"] as? [String: String], ["baseURL": "http://fd-proxy:8080/v1"])
        XCTAssertNotNil((ollama["models"] as? [String: Any])?["llama3.2:latest"])
        XCTAssertNil(config["model"], "-m names the model")
        for key in ["OPENCODE_DISABLE_MODELS_FETCH", "OPENCODE_DISABLE_DEFAULT_PLUGINS", "OPENCODE_DISABLE_LSP_DOWNLOAD", "OPENCODE_DISABLE_SHARE"] {
            XCTAssertEqual(plan.environment[key], "1", key)
        }
        _ = try AgentProxyRules(plan)
    }

    func testWithNoModelArgumentTheConfigsDefaultModelGoesIntoTheTurnsConfig() throws {
        let server = try XCTUnwrap(LocalModelListener())
        defer { server.stop() }
        try write(provider("http://127.0.0.1:\(server.port)/v1").replacingOccurrences(of: #"{"provider""#, with: #"{"model":"ollama/llama3.2:latest","provider""#),
                  "home/.config/opencode/opencode.json")
        let plan = try AgentLogin(keychain: { _ in nil }, userHome: root.appendingPathComponent("home").path)
            .stage(.opencode, environment: [:], arguments: ["run", "--", "hi"])
        let config = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(plan.environment["OPENCODE_CONFIG_CONTENT"]).utf8)) as? [String: Any])
        XCTAssertEqual(config["model"] as? String, "ollama/llama3.2:latest")
    }

    func testALocalEndpointThatIsDownRefusesTheTurnNamingItsURL() throws {
        let port = closedLoopbackPort()
        let home = try stagedHome("http://localhost:\(port)/v1")
        XCTAssertThrowsError(try AgentLogin(keychain: { _ in nil }, userHome: home).stage(.opencode, environment: [:], arguments: ["-m", "ollama/llama3.2:latest"])) { error in
            XCTAssertEqual(error as? AgentContainerError,
                           .localModelUnavailable("the local model at http://localhost:\(port)/v1 (opencode's \"ollama\" provider) is not answering: start it, then try again"))
        }
    }

    func testARemoteProviderIsRefusedAndTheZenPathIsUnchanged() throws {
        let home = try stagedHome("https://api.example.com/v1")
        let login = AgentLogin(keychain: { _ in nil }, userHome: home)
        XCTAssertThrowsError(try login.stage(.opencode, environment: [:], arguments: ["-m", "ollama/llama3.2:latest"])) { error in
            XCTAssertTrue("\(error)".contains("loopback"), "\(error)")
        }
        let zen = try login.stage(.opencode, environment: [:], arguments: ["-m", "opencode/big-pickle"])
        XCTAssertEqual(zen.upstream, "opencode.ai")
        XCTAssertNil(zen.local)
        XCTAssertEqual(zen.allowedPaths, AgentLogin.allowedPaths[.opencode])
    }
}

/// A loopback TCP listener that accepts and closes: "the local model answers". Shared by the
/// stream I tests of each runtime.
final class LocalModelListener: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32

    init?() {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(sock, 16) == 0 else { close(sock); return nil }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) } }
        port = UInt16(bigEndian: addr.sin_port)
        fd = sock
        Thread.detachNewThread {
            while true {
                let c = accept(sock, nil, nil)
                guard c >= 0 else { return }
                close(c)
            }
        }
    }

    func stop() { shutdown(fd, SHUT_RDWR); close(fd) }
}
