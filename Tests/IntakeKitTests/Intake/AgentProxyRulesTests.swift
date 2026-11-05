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

    func testAWebSocketUpgradeIsPassedOnAsAnUpgrade() throws {
        let r = try rules(["ANY ^/backend-api/codex/responses$"], upstream: "chatgpt.com")
        let decision = r.decide(try XCTUnwrap(head("GET /backend-api/codex/responses HTTP/1.1\nUpgrade: websocket\nConnection: Upgrade\nSec-WebSocket-Key: k\n\n")))
        guard case .forward(let data, let upgrade) = decision else { return XCTFail("refused") }
        let sent = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(upgrade)
        XCTAssertTrue(sent.contains("\r\nUpgrade: websocket\r\n") && sent.contains("\r\nConnection: upgrade\r\n"), sent)
        XCTAssertTrue(sent.contains("Sec-WebSocket-Key: k"))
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
}
