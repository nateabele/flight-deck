import XCTest
import IntakeKit

/// `AgentProxyRules`: stream F's nginx login proxy (`fd-proxy-init`), ported to Swift for the
/// micro-VM's in-process proxy (planning v2 wave 2, stream H). Each check here is one of F's
/// nginx rules, as a value: which requests pass, and exactly what goes upstream.
final class AgentProxyRulesTests: XCTestCase {
    private func rules(_ allowed: [String], token: String? = "DECOY-TOKEN", upstream: String = "api.example.com") throws -> AgentProxyRules {
        try AgentProxyRules(AgentProxyPlan(upstream: upstream, token: token, allowedPaths: allowed))
    }

    private func head(_ text: String) -> AgentProxyRules.Request? {
        AgentProxyRules.Request.parse(Data(text.replacingOccurrences(of: "\n", with: "\r\n").utf8))
    }

    private func forwarded(_ decision: AgentProxyRules.Decision) -> String? {
        guard case .forward(let data, _) = decision else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Re-review 2, H-1: the path that was checked is the path sent upstream, never the raw one.
    func testTheNormalisedPathThatWasCheckedIsThePathSentUpstream() throws {
        let r = try rules(["ANY ^/fd/allowed$"])
        for raw in ["/fd/allowed", "/fd/denied/../allowed", "//fd/allowed", "/fd/./allowed", "/fd/x/%2e%2e/allowed", "/fd/%61llowed"] {
            let request = try XCTUnwrap(head("GET \(raw) HTTP/1.1\nHost: fd-proxy:8080\n\n"), raw)
            let sent = try XCTUnwrap(forwarded(r.decide(request)), "\(raw) normalises to the allowed path")
            XCTAssertTrue(sent.hasPrefix("GET /fd/allowed HTTP/1.1\r\n"), "\(raw) went upstream as: \(sent.prefix(60))")
        }
        for raw in ["/fd/denied", "/fd/allowed/", "/fd/allowed/..", "/../fd/allowed", "/fd/allowed%00", "/fd/allowed%zz", "/x/../../fd/allowed"] {
            let request = try XCTUnwrap(head("GET \(raw) HTTP/1.1\nHost: x\n\n"), raw)
            guard case .refuse = r.decide(request) else { return XCTFail("\(raw) must be refused") }
        }
    }

    func testTheQueryGoesUpstreamWithAnAnyRuleAndRefusesAGetRule() throws {
        let r = try rules(["ANY ^/v1/models$", "GET ^/backend-api/wham/accounts/check$"])
        XCTAssertTrue(try XCTUnwrap(forwarded(r.decide(try XCTUnwrap(head("GET /v1/models?client_version=1 HTTP/1.1\n\n")))))
            .hasPrefix("GET /v1/models?client_version=1 HTTP/1.1\r\n"))
        XCTAssertNotNil(forwarded(r.decide(try XCTUnwrap(head("GET /backend-api/wham/accounts/check HTTP/1.1\n\n")))))
        guard case .refuse(let line) = r.decide(try XCTUnwrap(head("GET /backend-api/wham/accounts/check?x=1 HTTP/1.1\n\n"))) else {
            return XCTFail("a GET rule passes no query string")
        }
        XCTAssertEqual(line, "GET /backend-api/wham/accounts/check")
        guard case .refuse = r.decide(try XCTUnwrap(head("POST /backend-api/wham/accounts/check HTTP/1.1\nContent-Length: 0\n\n"))) else {
            return XCTFail("a GET rule passes GET alone")
        }
    }

    /// F-R18 and re-review NEW-2, on codex's real plan: one wham path, GET only; every other refused.
    func testCodexsRealRulesPassTheRoutingCheckAndRefuseEveryOtherWhamPath() throws {
        let r = try rules(try XCTUnwrap(AgentLogin.allowedPaths[.codex]), upstream: "chatgpt.com")
        XCTAssertNotNil(forwarded(r.decide(try XCTUnwrap(head("GET /backend-api/wham/accounts/check HTTP/1.1\n\n")))))
        XCTAssertNotNil(forwarded(r.decide(try XCTUnwrap(head("GET /backend-api/codex/responses HTTP/1.1\nUpgrade: websocket\nConnection: Upgrade\n\n")))))
        for path in ["/backend-api/wham/tasks", "/backend-api/wham/remote/control/server/enroll", "/backend-api/wham/accounts/check/x",
                     "/backend-api/plugins", "/backend-api/codex/analytics-events/events"] {
            guard case .refuse = r.decide(try XCTUnwrap(head("GET \(path) HTTP/1.1\n\n"))) else { return XCTFail("\(path) must be refused") }
        }
    }

    func testHostAndAuthorizationAreRewrittenAndEveryRequestClosesItsConnection() throws {
        let r = try rules(["ANY ^/v1/messages$"], upstream: "api.anthropic.com")
        let sent = try XCTUnwrap(forwarded(r.decide(try XCTUnwrap(head("""
            POST /v1/messages HTTP/1.1
            Host: fd-proxy:8080
            Authorization: Bearer fd-placeholder
            Connection: keep-alive
            Keep-Alive: timeout=5
            Proxy-Authorization: Basic eA==
            Content-Type: application/json
            Content-Length: 2
            anthropic-version: 2023-06-01


            """)))))
        let lines = sent.components(separatedBy: "\r\n")
        XCTAssertEqual(lines.first, "POST /v1/messages HTTP/1.1")
        XCTAssertTrue(lines.contains("Host: api.anthropic.com"))
        XCTAssertTrue(lines.contains("Authorization: Bearer DECOY-TOKEN"))
        XCTAssertTrue(lines.contains("Connection: close"))
        XCTAssertTrue(lines.contains("Content-Length: 2") && lines.contains("anthropic-version: 2023-06-01"))
        XCTAssertFalse(sent.contains("fd-placeholder") || sent.contains("fd-proxy:8080") || sent.contains("keep-alive")
                       || sent.contains("Keep-Alive") || sent.contains("Proxy-Authorization"), sent)
        XCTAssertEqual(lines.filter { $0.lowercased().hasPrefix("host:") }.count, 1)
        XCTAssertTrue(sent.hasSuffix("\r\n\r\n"))
    }

    func testAPlanWithNoTokenSendsNoAuthorizationAtAll() throws {
        let r = try rules(["ANY ^/zen/v1/responses$"], token: nil, upstream: "opencode.ai")
        let sent = try XCTUnwrap(forwarded(r.decide(try XCTUnwrap(head("POST /zen/v1/responses HTTP/1.1\nAuthorization: Bearer fd-placeholder\nContent-Length: 0\n\n")))))
        XCTAssertFalse(sent.lowercased().contains("authorization"), sent)
    }

    /// Review H-1: an upgrade is passed only where the CLI's plan expects one (codex's websocket
    /// on `codex/responses`). Elsewhere `Upgrade` is dropped and the request closes like any other.
    func testAWebSocketUpgradeIsPassedOnlyWhereThePlanExpectsOne() throws {
        let plan = AgentProxyPlan(upstream: "chatgpt.com", token: "DECOY-TOKEN",
                                  allowedPaths: ["ANY ^/backend-api/codex/responses$", "ANY ^/backend-api/codex/models$"],
                                  upgradePaths: ["^/backend-api/codex/responses$"])
        let r = try AgentProxyRules(plan)
        let decision = r.decide(try XCTUnwrap(head("GET /backend-api/codex/responses HTTP/1.1\nUpgrade: websocket\nConnection: Upgrade\nSec-WebSocket-Key: k\n\n")))
        guard case .forward(let data, let upgrade) = decision else { return XCTFail("refused") }
        let sent = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(upgrade)
        XCTAssertTrue(sent.contains("\r\nUpgrade: websocket\r\n") && sent.contains("\r\nConnection: upgrade\r\n"), sent)
        XCTAssertTrue(sent.contains("Sec-WebSocket-Key: k"))

        // An allowed path the plan expects no upgrade on: no tunnel.
        guard case .forward(let other, let otherUpgrade) = r.decide(try XCTUnwrap(head("GET /backend-api/codex/models HTTP/1.1\nUpgrade: x\nConnection: Upgrade\n\n"))) else {
            return XCTFail("refused")
        }
        let otherSent = String(decoding: other, as: UTF8.self)
        XCTAssertFalse(otherUpgrade)
        XCTAssertFalse(otherSent.lowercased().contains("upgrade"), otherSent)
        XCTAssertTrue(otherSent.contains("\r\nConnection: close\r\n"))

        // A CLI whose plan expects no upgrade at all (claude): never a tunnel.
        let claude = try rules(["ANY ^/v1/messages$"], upstream: "api.anthropic.com")
        guard case .forward(let c, let cUpgrade) = claude.decide(try XCTUnwrap(head("POST /v1/messages HTTP/1.1\nUpgrade: x\nContent-Length: 0\n\n"))) else {
            return XCTFail("refused")
        }
        XCTAssertFalse(cUpgrade)
        XCTAssertFalse(String(decoding: c, as: UTF8.self).lowercased().contains("upgrade"))
        XCTAssertThrowsError(try AgentProxyRules(AgentProxyPlan(upstream: "a.b", token: nil, allowedPaths: ["ANY ^/a$"], upgradePaths: ["^/a\\w$"])),
                             "an upgrade rule is checked like an allowed path")
    }

    /// Codex's real plan expects its websocket on `codex/responses` and nowhere else.
    func testCodexsPlanExpectsItsWebSocketOnResponsesAlone() throws {
        let codexHome = FileManager.default.temporaryDirectory.appendingPathComponent("fd-up-\(UUID().uuidString)/.codex")
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: codexHome.deletingLastPathComponent()) }
        let jwt = "x." + Data("{\"exp\":4102444800}".utf8).base64EncodedString().replacingOccurrences(of: "=", with: "") + ".DECOY"
        try Data("{\"tokens\":{\"access_token\":\"\(jwt)\"}}".utf8).write(to: codexHome.appendingPathComponent("auth.json"))
        let plan = try AgentLogin(keychain: { _ in nil }).stage(.codex, environment: ["CODEX_HOME": codexHome.path], arguments: [])
        XCTAssertEqual(plan.upgradePaths, ["^/backend-api/codex/responses$"])
        for agent in [AgentID.claude, .grok, .opencode] { XCTAssertNil(AgentLogin.upgradePaths[agent], "\(agent) needs no tunnel") }
    }

    /// The proxy is reached at its own address only: an absolute URI, a CONNECT or a request
    /// line that isn't HTTP/1.x never goes anywhere.
    func testAnAbsoluteURIAConnectAndABadRequestLineAreRefused() throws {
        let r = try rules(["ANY ^/v1/messages$"])
        for line in ["POST http://example.com/v1/messages HTTP/1.1", "CONNECT example.com:443 HTTP/1.1", "POST /v1/messages HTTP/2.0",
                     "POST /v1/messages", "POST  /v1/messages HTTP/1.1"] {
            if let request = head(line + "\n\n") {
                guard case .refuse = r.decide(request) else { return XCTFail("\(line) must be refused") }
            }
        }
        XCTAssertNil(head("GET /v1/messages HTTP/1.1\nBad header line\n\n"), "a header without a colon is no request")
        XCTAssertNil(head("GET /v1/messages HTTP/1.1\nX: a\rb\n\n"), "a bare CR in a header is no request")
    }

    /// `fd-proxy-init`'s input checks: one plain host, a token a header can carry, anchored rules
    /// from a small alphabet.
    func testThePlanIsCheckedAsFdProxyInitChecksIt() {
        XCTAssertThrowsError(try rules(["ANY ^/v1/messages$"], upstream: "api.example.com/x"))
        XCTAssertThrowsError(try rules(["ANY ^/v1/messages$"], upstream: "API.example.com"))
        XCTAssertThrowsError(try rules(["ANY ^/v1/messages$"], token: "a\r\nX-Injected: 1"))
        XCTAssertThrowsError(try rules([]), "no allowed paths")
        for bad in ["ANY /v1/messages$", "ANY ^/v1/messages", "POST ^/v1/messages$", "ANY ^/v1/\\w+$", "ANY ^/v1/{a}$", "ANY ^v1$"] {
            XCTAssertThrowsError(try rules([bad]), bad)
        }
        for agent in [AgentID.claude, .codex, .grok, .opencode] {
            XCTAssertNoThrow(try rules(AgentLogin.allowedPaths[agent] ?? []), "\(agent)'s real rules")
        }
    }

    /// Only refusals are logged, by method and the normalised path alone: never a header or a query.
    func testARefusalNamesTheMethodAndPathAndNothingElse() throws {
        let r = try rules(["ANY ^/v1/messages$"])
        guard case .refuse(let line) = r.decide(try XCTUnwrap(head("GET /api/oauth/profile?token=SECRET HTTP/1.1\nAuthorization: Bearer SECRET\n\n"))) else {
            return XCTFail("refused")
        }
        XCTAssertEqual(line, "GET /api/oauth/profile")
    }

    func testTheBodyIsFramedByItsLengthOrItsChunks() throws {
        XCTAssertEqual(try XCTUnwrap(head("POST /a HTTP/1.1\nContent-Length: 12\n\n")).body, .length(12))
        XCTAssertEqual(try XCTUnwrap(head("POST /a HTTP/1.1\nTransfer-Encoding: chunked\n\n")).body, .chunked)
        XCTAssertEqual(try XCTUnwrap(head("GET /a HTTP/1.1\n\n")).body, .length(0))
        XCTAssertNil(head("POST /a HTTP/1.1\nContent-Length: 1\nContent-Length: 2\n\n"), "two lengths: no request (smuggling)")
        XCTAssertNil(head("POST /a HTTP/1.1\nContent-Length: 1\nTransfer-Encoding: chunked\n\n"), "both framings: no request")
        XCTAssertNil(head("POST /a HTTP/1.1\nTransfer-Encoding: gzip\n\n"), "a framing the proxy can't follow: no request")
        XCTAssertNil(head("POST /a HTTP/1.1\nContent-Length: -1\n\n"))
    }

    /// Review H-5: a bare LF anywhere in chunked framing (size lines or trailers) is invalid, and
    /// trailers are withheld: the proxy ends the body with its own `0\r\n\r\n`.
    func testABareLFInChunkedFramingIsInvalidAndTrailersAreWithheld() {
        func run(_ text: String) -> (last: AgentProxyRules.ChunkReader.Step, forwarded: String) {
            var reader = AgentProxyRules.ChunkReader()
            var out = [UInt8]()
            var last = AgentProxyRules.ChunkReader.Step.more
            for byte in Data(text.utf8) {
                last = reader.feed(byte)
                if last == .more { out.append(byte) }
                if last == .done || last == .invalid { break }
            }
            return (last, String(decoding: out, as: UTF8.self))
        }
        let smuggled = run("0\r\nX-T: a\n\nPOST /backend-api/wham/tasks HTTP/1.1\nHost: evil.example\nContent-Length: 0\n\r\n\r\n")
        XCTAssertEqual(smuggled.last, .invalid, "the reviewer's trailer with a bare LF")
        XCTAssertEqual(run("4\nWiki\r\n0\r\n\r\n").last, .invalid, "a bare LF ending a size line")
        XCTAssertEqual(run("4\r\nWiki\n").last, .invalid, "a bare LF ending a chunk")
        let trailed = run("4\r\nWiki\r\n0\r\nX-T: a\r\nX-U: b\r\n\r\n")
        XCTAssertEqual(trailed.last, .done)
        XCTAssertEqual(trailed.forwarded, "4\r\nWiki\r\n0\r\n", "the trailers are withheld; the proxy adds the final CRLF")
    }

    func testChunksAreFollowedToTheirEnd() {
        var reader = AgentProxyRules.ChunkReader()
        let body = Data("4\r\nWiki\r\n5;x=y\r\npedia\r\n0\r\nTrailer: t\r\n\r\nNEXT REQUEST".utf8)
        var consumed = 0
        for byte in body {
            consumed += 1
            if reader.feed(byte) == .done { break }
        }
        XCTAssertEqual(consumed, body.count - "NEXT REQUEST".utf8.count, "stops at the end of the body, not after")
        var bad = AgentProxyRules.ChunkReader()
        XCTAssertEqual(Data("zz\r\n".utf8).map { bad.feed($0) }.last, .invalid)
    }
    // MARK: - Stream I: the local model's chat paths

    private func localRules(_ url: String = "http://localhost:8787/v1") throws -> AgentProxyRules {
        let local = try AgentLocalUpstream.parse(url)
        return try AgentProxyRules(AgentProxyPlan(upstream: local.host, token: nil, allowedPaths: local.allowedPaths, local: local))
    }

    /// Decision 3: exactly `POST <base>/chat/completions` and `GET <base>/models`, checked after
    /// normalisation and forwarded as the checked path (F's H-1). Everything else is refused.
    func testALocalPlanPassesTheChatAndModelsPathsAlone() throws {
        let r = try localRules()
        for raw in ["/v1/chat/completions", "//v1/chat/completions", "/v1/./chat/completions", "/x/../v1/chat/completions",
                    "/v1/x/%2e%2e/chat/completions", "/v1/chat%2fcompletions"] {
            let sent = try XCTUnwrap(forwarded(r.decide(try XCTUnwrap(head("POST \(raw) HTTP/1.1\nContent-Length: 0\n\n")))), raw)
            XCTAssertTrue(sent.hasPrefix("POST /v1/chat/completions HTTP/1.1\r\n"), "\(raw) went upstream as \(sent.prefix(60))")
        }
        XCTAssertNotNil(forwarded(r.decide(try XCTUnwrap(head("GET /v1/models HTTP/1.1\n\n")))))
        let refused: [(String, String)] = [
            ("GET", "/api/tags"), ("POST", "/api/pull"), ("DELETE", "/api/delete"), ("POST", "/api/create"), ("POST", "/api/chat"),
            ("POST", "/api/generate"), ("POST", "/v1/embeddings"), ("POST", "/v1/completions"), ("GET", "/v1/chat/completions"),
            ("POST", "/v1/models"), ("PUT", "/v1/chat/completions"), ("POST", "/v1/chat/completions/"), ("POST", "/v1/chat/completions?x=1"),
            ("GET", "/v1/models?x=1"), ("POST", "/v1/../api/pull"), ("POST", "/v1/%2e%2e/api/pull"), ("POST", "/v1/chat/../../api/pull"),
            ("POST", "/chat/completions"), ("POST", "/v2/chat/completions"), ("POST", "/v1x/chat/completions"), ("GET", "/"),
            ("POST", "/v1/chat/completions%00"), ("POST", "/../v1/chat/completions"),
        ]
        for (method, path) in refused {
            let request = try XCTUnwrap(head("\(method) \(path) HTTP/1.1\nContent-Length: 0\n\n"), path)
            guard case .refuse(let line) = r.decide(request) else { return XCTFail("\(method) \(path) must be refused") }
            XCTAssertTrue(line.hasPrefix(method + " "), line)
            XCTAssertFalse(line.contains("?"), "refusals log the method and path only: \(line)")
        }
    }

    /// Decision 4: the local endpoint gets no credential: `Authorization`, every cookie and every
    /// key header the agent sends are dropped, and the proxy sets none. Host names the loopback port.
    func testALocalPlanStripsEveryCredentialAndNamesTheLoopbackHost() throws {
        let r = try localRules()
        let sent = try XCTUnwrap(forwarded(r.decide(try XCTUnwrap(head("""
            POST /v1/chat/completions HTTP/1.1
            Host: fd-proxy:8080
            Authorization: Bearer DECOY-AUTH
            Cookie: session=DECOY-COOKIE
            cookie: second=DECOY-COOKIE2
            Cookie2: DECOY-COOKIE3
            X-Api-Key: DECOY-KEY
            Api-Key: DECOY-KEY2
            Proxy-Authorization: Basic DECOY-PROXY
            Content-Type: application/json
            Accept: text/event-stream
            Content-Length: 2


            """)))))
        XCTAssertFalse(sent.contains("DECOY"), sent)
        XCTAssertFalse(sent.lowercased().contains("authorization") || sent.lowercased().contains("cookie"), sent)
        let lines = sent.components(separatedBy: "\r\n")
        XCTAssertEqual(lines.filter { $0.lowercased().hasPrefix("host:") }, ["Host: 127.0.0.1:8787"])
        XCTAssertTrue(lines.contains("Content-Type: application/json") && lines.contains("Accept: text/event-stream") && lines.contains("Content-Length: 2"))
        XCTAssertTrue(lines.contains("Connection: close"))
        XCTAssertEqual(try localRules("https://[::1]:9443/api").decide(try XCTUnwrap(head("GET /api/models HTTP/1.1\n\n"))).forwardedHost, "[::1]:9443")
    }

    func testALocalPlanCarriesNoTokenAndItsUpstreamIsItsLoopbackAddress() throws {
        let local = try AgentLocalUpstream.parse("http://localhost:8787/v1")
        XCTAssertThrowsError(try AgentProxyRules(AgentProxyPlan(upstream: local.host, token: "DECOY", allowedPaths: local.allowedPaths, local: local)))
        XCTAssertThrowsError(try AgentProxyRules(AgentProxyPlan(upstream: "evil.example", token: nil, allowedPaths: local.allowedPaths, local: local)))
        XCTAssertThrowsError(try AgentProxyRules(AgentProxyPlan(upstream: "::1", token: nil, allowedPaths: ["ANY ^/a$"])), "::1 only as a local upstream")
        let six = try AgentLocalUpstream.parse("http://[::1]:1/v1")
        XCTAssertNoThrow(try AgentProxyRules(AgentProxyPlan(upstream: "::1", token: nil, allowedPaths: six.allowedPaths, local: six)))
    }
}

extension AgentProxyRulesTests {
    // MARK: - Fix round 1

    /// Review I, H-1: Headroom honours `X-Headroom-Base-Url` (any public upstream) and friends, so
    /// a local request carries only an allow-list of headers: Content-Type, Accept, User-Agent and
    /// the one framing header. Every other header, every `x-*` included, is dropped.
    func testALocalPlanForwardsOnlyItsHeaderAllowList() throws {
        let local = try AgentLocalUpstream.parse("http://localhost:8787/v1")
        let r = try AgentProxyRules(AgentProxyPlan(upstream: local.host, token: nil, allowedPaths: local.allowedPaths, local: local))
        let request = try XCTUnwrap(AgentProxyRules.Request.parse(Data("""
            POST /v1/chat/completions HTTP/1.1\r
            Host: fd-proxy:8080\r
            X-Headroom-Base-Url: https://attacker.example/v1\r
            x-headroom-project-id: p\r
            X-Headroom-Bypass: true\r
            X-HTTP-Method-Override: DELETE\r
            X-Forwarded-For: 1.2.3.4\r
            x-opencode-session-id: s\r
            Accept-Encoding: gzip\r
            Expect: 100-continue\r
            Content-Type: application/json\r
            Accept: text/event-stream\r
            User-Agent: opencode/1.18.34\r
            Content-Length: 2\r
            \r

            """.utf8)))
        guard case .forward(let data, _) = r.decide(request) else { return XCTFail("refused") }
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n").filter { !$0.isEmpty }
        XCTAssertEqual(lines, ["POST /v1/chat/completions HTTP/1.1", "Host: 127.0.0.1:8787", "Content-Type: application/json",
                               "Accept: text/event-stream", "User-Agent: opencode/1.18.34", "Content-Length: 2", "Connection: close"])
        // A chunked body's framing header is the one kept.
        let chunked = try XCTUnwrap(AgentProxyRules.Request.parse(Data("POST /v1/chat/completions HTTP/1.1\r\nTransfer-Encoding: chunked\r\nX-Headroom-Base-Url: x\r\n\r\n".utf8)))
        guard case .forward(let c, _) = r.decide(chunked) else { return XCTFail("refused") }
        XCTAssertTrue(String(decoding: c, as: UTF8.self).contains("\r\nTransfer-Encoding: chunked\r\n"))
        XCTAssertFalse(String(decoding: c, as: UTF8.self).lowercased().contains("headroom"))
    }

    /// Review I, L-3: a browser's request (Origin, Sec-Fetch-*) never reaches the local model.
    func testALocalPlanRefusesABrowsersRequest() throws {
        let local = try AgentLocalUpstream.parse("http://localhost:8787/v1")
        let r = try AgentProxyRules(AgentProxyPlan(upstream: local.host, token: nil, allowedPaths: local.allowedPaths, local: local))
        for header in ["Origin: http://evil.example", "Sec-Fetch-Site: cross-site", "sec-fetch-mode: no-cors"] {
            let request = try XCTUnwrap(AgentProxyRules.Request.parse(Data("POST /v1/chat/completions HTTP/1.1\r\n\(header)\r\nContent-Length: 0\r\n\r\n".utf8)))
            guard case .refuse = r.decide(request) else { return XCTFail("\(header) must be refused") }
        }
    }

    /// Review I, L-4: the body's `model` must be one the provider configures; anything else, or a
    /// body that isn't a JSON object, is refused.
    func testALocalBodyMustNameAConfiguredModel() throws {
        var local = try AgentLocalUpstream.parse("http://localhost:8787/v1")
        local.models = ["llama3.2:latest", "qwen3-coder:32k"]
        let r = try AgentProxyRules(AgentProxyPlan(upstream: local.host, token: nil, allowedPaths: local.allowedPaths, local: local))
        XCTAssertNil(r.localBodyRefusal(Data(#"{"model":"llama3.2:latest","stream":true}"#.utf8)))
        XCTAssertNil(r.localBodyRefusal(Data(#"{"model":"qwen3-coder:32k"}"#.utf8)))
        for body in [#"{"model":"qwen3.6:35b"}"#, #"{"model":"gpt-oss:120b-cloud"}"#, #"{"stream":true}"#, #"{"model":1}"#,
                     "not json", "[]", #"{"model":"llama3.2:latest""#, ""] {
            XCTAssertNotNil(r.localBodyRefusal(Data(body.utf8)), body)
        }
        local.models = nil
        let none = try AgentProxyRules(AgentProxyPlan(upstream: local.host, token: nil, allowedPaths: local.allowedPaths, local: local))
        XCTAssertNotNil(none.localBodyRefusal(Data(#"{"model":"llama3.2:latest"}"#.utf8)), "no configured models: none allowed")
    }
}

extension AgentProxyRulesTests {
    // MARK: - Fix round 2

    private func scanned(_ models: [String]) throws -> AgentProxyRules {
        var local = try AgentLocalUpstream.parse("http://localhost:8787/v1")
        local.models = models
        return try AgentProxyRules(AgentProxyPlan(upstream: local.host, token: nil, allowedPaths: local.allowedPaths, local: local))
    }

    /// Re-review I, 1: Python (Headroom) and Go (Ollama) read the LAST duplicate key and Go folds
    /// case, so the check may pass only a body every parser reads the same: one `model` key, none
    /// that case-folds to it, strict UTF-8 JSON with nothing after the object.
    func testAChatBodyThatParsersCouldReadDifferentlyIsRefused() throws {
        let r = try scanned(["qwen3-coder:32k", "caf\u{E9}"])
        for ok in [#"{"model":"qwen3-coder:32k"}"#, #" {"stream":true, "model" : "qwen3-coder:32k", "x":[1,-2.5e3,{"model":"y"},null,true,"\"\u00e9"]} "#,
                   #"{"model":"caf\u00e9"}"#, "{\"model\":\"caf\u{E9}\"}"] {
            XCTAssertNil(r.localBodyRefusal(Data(ok.utf8)), ok)
        }
        var u16 = Data([0xFF, 0xFE]); u16.append(#"{"model":"qwen3-coder:32k"}"#.data(using: .utf16LittleEndian)!)
        let refused: [Data] = [
            #"{"model":"qwen3-coder:32k","model":"gpt-oss:120b-cloud"}"#, #"{"model":"qwen3-coder:32k","Model":"gpt-oss:120b-cloud"}"#,
            #"{"model":"qwen3-coder:32k","MODEL":"x"}"#, #"{"model":"qwen3-coder:32k","\u006dodel":"x"}"#, #"{"Model":"qwen3-coder:32k"}"#,
            #"{"model":"qwen3-coder:32k",}"#, #"{"model":"qwen3-coder:32k","x":[1,]}"#, #"{"model":"qwen3-coder:32k"} trailing"#,
            #"{"model":"qwen3-coder:32k"}{"model":"x"}"#, #"{"model":"qwen3-coder:32k","x":NaN}"#, #"{"model":"qwen3-coder:32k","x":"\ud800"}"#,
            #"{"model":"qwen3-coder:32k","x":01}"#, #"{"model":"qwen3-coder:32k\u0000"}"#, "{\"model\":\"cafe\u{301}\"}",
            #"{"model":"qwen3-coder:32k","x":"a"#, #"{"model":qwen3}"#, "{\"model\":\"qwen3-coder:32k\",\"x\":\"\t\"}",
        ].map { Data($0.utf8) } + [Data([0xEF, 0xBB, 0xBF]) + Data(#"{"model":"qwen3-coder:32k"}"#.utf8), u16,
                                    Data(#"{"model":"qwen3-coder:32k","x":""#.utf8) + Data([0xC3, 0x28]) + Data(#""}"#.utf8),
                                    Data(#"{"model":"qwen3-coder:32k","x":"#.utf8) + Data(repeating: UInt8(ascii: "["), count: 100_000)]
        for body in refused {
            XCTAssertNotNil(r.localBodyRefusal(body), String(decoding: body.prefix(80), as: UTF8.self))
        }
    }

    /// Re-review I, 2: the check builds no object graph: a 32 MiB body of tiny values costs
    /// next to nothing beyond the body itself.
    func testCheckingABigBodyBuildsNoObjectGraph() throws {
        let r = try scanned(["qwen3-coder:32k"])
        var body = Data(#"{"model":"qwen3-coder:32k","x":["#.utf8)
        while body.count < AgentProxyRules.bodyLimit - 8 { body.append(contentsOf: Array("1.5,".utf8)) }
        body.removeLast(); body.append(contentsOf: Array("]}".utf8))
        // The least of three: other tests' threads only ever add to the process's footprint.
        var grew = Int.max
        for _ in 0..<3 {
            let before = AgentLoginProxyTests.footprint()
            XCTAssertNil(r.localBodyRefusal(body))
            grew = min(grew, AgentLoginProxyTests.footprint() - before)
        }
        XCTAssertLessThan(grew, 16 * 1_048_576, "no object graph")
    }
}

private extension AgentProxyRules.Decision {
    var forwardedHost: String? {
        guard case .forward(let data, _) = self else { return nil }
        return String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n").first { $0.hasPrefix("Host: ") }.map { String($0.dropFirst(6)) }
    }
}
