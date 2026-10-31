import XCTest
@testable import FlightDeck

/// The adapter's native policy without a web view: manifest bounds, the scheme handler's whole routing
/// and refusal table, navigation, the envelope check, and bridge gating. The real view is exercised by
/// the WebKit harness (`test-canvas-webkit.sh`).
@MainActor
final class CanvasProjectAdapterTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-adapter-" + UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("project/dist/fixtures"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("outside"), withIntermediateDirectories: true)
        try Data("<html></html>".utf8).write(to: root.appendingPathComponent("project/dist/index.html"))
        try Data("console.log(1)".utf8).write(to: root.appendingPathComponent("project/dist/app.js"))
        try Data("[1,2]".utf8).write(to: root.appendingPathComponent("project/dist/fixtures/orders.json"))
        try Data("SECRET".utf8).write(to: root.appendingPathComponent("outside/secret.txt"))
        try Data("KEY=1".utf8).write(to: root.appendingPathComponent("project/dist/.env"))
        try Data("outside".utf8).write(to: root.appendingPathComponent("project/secret.txt"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("project/dist/leak.js"), withDestinationURL: root.appendingPathComponent("outside/secret.txt"))
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }
    private let manifestJSON = #"{"schemaVersion":1,"name":"x","entry":"index.html","fixtures":[{"path":"/api/orders","status":201,"contentType":"application/json","file":"fixtures/orders.json"},{"path":"/api/gone","status":200,"contentType":"text/plain","file":"fixtures/missing.json"}]}"#
    private func handler(limits: CanvasProjectAccess.Limits = .adapter) throws -> CanvasProjectSchemeHandler {
        let access = CanvasProjectAccess(root: { self.root.appendingPathComponent("project") }, limits: limits, prefix: "dist", authorize: {})
        return CanvasProjectSchemeHandler(access: access, manifest: try CanvasAdapterNativeManifest.parse(Data(manifestJSON.utf8)))
    }
    private func get(_ handler: CanvasProjectSchemeHandler, _ path: String, method: String = "GET", host: String = "app", scheme: String = "fdproject") throws -> CanvasAdapterReply {
        handler.reply(method: method, url: try XCTUnwrap(URL(string: "\(scheme)://\(host)\(path)")))
    }
    func testManifestKeepsOnlyBoundedRoutesAndAnEntryInsideTheBuild() throws {
        let manifest = try CanvasAdapterNativeManifest.parse(Data(manifestJSON.utf8))
        XCTAssertEqual(manifest.entry, "index.html"); XCTAssertEqual(manifest.fixtures.map(\.path), ["/api/orders", "/api/gone"]); XCTAssertEqual(manifest.fixtures[0].status, 201)
        XCTAssertEqual(try CanvasAdapterNativeManifest.parse(Data(#"{"schemaVersion":1}"#.utf8)).entry, "index.html")
        func code(_ json: String) -> String? { do { _ = try CanvasAdapterNativeManifest.parse(Data(json.utf8)); return nil } catch let e as CanvasControlError { return e.code } catch { return "other" } }
        let fixture = #"{"path":"/a","status":200,"contentType":"text/plain","file":"a.txt"}"#
        for bad in [#"{"schemaVersion":2}"#, "[]", "not json", #"{"schemaVersion":1,"entry":"/abs"}"#, #"{"schemaVersion":1,"entry":"../up"}"#, #"{"schemaVersion":1,"entry":"a//b"}"#,
                    #"{"schemaVersion":1,"fixtures":[{"path":"a","status":200,"contentType":"text/plain","file":"a"}]}"#, #"{"schemaVersion":1,"fixtures":[{"path":"/a?x","status":200,"contentType":"text/plain","file":"a"}]}"#,
                    #"{"schemaVersion":1,"fixtures":[{"path":"/../a","status":200,"contentType":"text/plain","file":"a"}]}"#, #"{"schemaVersion":1,"fixtures":[{"path":"/a","status":200,"contentType":"text/plain","file":"../a"}]}"#,
                    #"{"schemaVersion":1,"fixtures":[{"path":"/a","status":99,"contentType":"text/plain","file":"a"}]}"#, #"{"schemaVersion":1,"fixtures":[{"path":"/a","status":200,"contentType":"nope","file":"a"}]}"#,
                    #"{"schemaVersion":1,"fixtures":[\#(fixture),\#(fixture)]}"#,
                    #"{"schemaVersion":1,"fixtures":[\#((0..<33).map { #"{"path":"/a\#($0)","status":200,"contentType":"text/plain","file":"a"}"# }.joined(separator: ","))]}"#] {
            XCTAssertEqual(code(bad), "adapter_manifest", bad)
        }
        XCTAssertNotNil(code(String(repeating: " ", count: 70_000)))
    }
    func testBuildFilesAreServedWithAContentSecurityPolicyAndNoNetwork() throws {
        let h = try handler()
        let entry = try get(h, "/"), script = try get(h, "/app.js")
        XCTAssertEqual(entry.status, 200); XCTAssertEqual(entry.body, Data("<html></html>".utf8)); XCTAssertEqual(entry.headers["Content-Type"], "text/html; charset=utf-8")
        XCTAssertEqual(script.headers["Content-Type"], "text/javascript; charset=utf-8")
        for reply in [entry, script, try get(h, "/nope.js")] {
            XCTAssertEqual(reply.headers["Content-Security-Policy"], canvasAdapterPolicy); XCTAssertEqual(reply.headers["X-Content-Type-Options"], "nosniff"); XCTAssertEqual(reply.headers["Cache-Control"], "no-store")
        }
        for directive in ["default-src 'none'", "connect-src 'self' fdproject:", "frame-src 'none'", "object-src 'none'", "form-action 'none'", "base-uri 'self'"] { XCTAssertTrue(canvasAdapterPolicy.contains(directive), directive) }
        XCTAssertFalse(canvasAdapterPolicy.contains("http"), "no network source appears in the policy")
        XCTAssertEqual(try get(h, "/app.js", method: "HEAD").body.count, 0)
    }
    func testOnlyDeclaredFixturesAnswerAsAPIsAndEverythingElseIsRefusedNotFetched() throws {
        let h = try handler()
        let fixture = try get(h, "/api/orders")
        XCTAssertEqual(fixture.status, 201); XCTAssertEqual(fixture.body, Data("[1,2]".utf8)); XCTAssertEqual(fixture.headers["Content-Type"], "application/json")
        XCTAssertEqual(try get(h, "/api/orders?page=2").status, 201, "a query does not change the route")
        XCTAssertEqual(try get(h, "/api/secret").status, 404); XCTAssertEqual(try get(h, "/api/gone").status, 404, "a declared fixture whose file is missing is still a 404")
        XCTAssertEqual(try get(h, "/api/orders", method: "POST").status, 405); XCTAssertEqual(try get(h, "/app.js", method: "PUT").status, 405)
        XCTAssertEqual(try get(h, "/app.js", host: "evil.example").status, 400); XCTAssertEqual(try get(h, "/app.js", scheme: "https").status, 400)
        XCTAssertEqual(h.reply(method: "GET", url: try XCTUnwrap(URL(string: "fdproject://user@app/app.js"))).status, 400)
    }
    func testTraversalLinksSecretsAndOversizeFilesAreRefused() throws {
        let h = try handler()
        for path in ["/../secret.txt", "/%2e%2e/secret.txt", "/../../outside/secret.txt", "/%2e%2e%2f%2e%2e%2foutside/secret.txt", "/fixtures/../../secret.txt", "//etc/passwd", "/app.js%00.png"] {
            let reply = try get(h, path)
            XCTAssertTrue([403, 404].contains(reply.status) && !String(decoding: reply.body, as: UTF8.self).contains("SECRET") && reply.body != Data("outside".utf8), "\(path) -> \(reply.status)")
        }
        XCTAssertEqual(try get(h, "/leak.js").status, 403, "a symbolic link in the build is never followed")
        XCTAssertEqual(try get(h, "/.env").status, 403)
        let small = try handler(limits: .init(maxFileBytes: 5, maxListEntries: 10, maxReads: 100, maxTotalBytes: 1000))
        XCTAssertEqual(try get(small, "/app.js").status, 413)
        let few = try handler(limits: .init(maxFileBytes: 100, maxListEntries: 10, maxReads: 1, maxTotalBytes: 1000))
        XCTAssertEqual(try get(few, "/app.js").status, 200); XCTAssertEqual(try get(few, "/index.html").status, 503, "the read budget is bounded")
    }
    func testNavigationIsLimitedToTheAdapterScheme() {
        func ok(_ url: String) -> Bool { CanvasProjectAdapterInstance.allowsNavigation(url: URL(string: url)) }
        XCTAssertTrue(ok("fdproject://app/index.html")); XCTAssertTrue(ok("fdproject://app/"))
        for url in ["https://example.com/", "http://127.0.0.1:1/", "file:///etc/hosts", "about:blank", "about:srcdoc", "data:text/html,x", "javascript:alert(1)", "canvas://app/index.html", "fdproject://evil/x", "fdproject://app:8080/x", "fdproject://user@app/x", "blob:fdproject://app/x"] {
            XCTAssertFalse(ok(url), url)
        }
        XCTAssertFalse(CanvasProjectAdapterInstance.allowsNavigation(url: nil))
    }
    func testEnvelopeChecksPrecedeAnyRoutingAndAnUnmountedHostAnswersStale() async throws {
        var valid = true
        let host = CanvasProjectAdapterHost(makeAccess: { _ in nil }, validate: { if !valid { throw CanvasControlError(code: "revoked_engine", message: "revoked") } })
        func code(_ envelope: String) async -> String { do { _ = try await host.call(envelope); return "accepted" } catch let e as CanvasControlError { return e.code } catch { return "other" } }
        let good = #"{"channel":"canvas-project-1","nonce":"n","instance":"i","id":1,"kind":"apply","payload":{}}"#
        let malformed = ["not json", "[]", #"{"channel":"x","nonce":"n","instance":"i","id":1,"kind":"apply"}"#, #"{"channel":"canvas-project-1","instance":"i","id":1,"kind":"apply"}"#,
                         #"{"channel":"canvas-project-1","nonce":"n","instance":"i","id":-1,"kind":"apply"}"#, #"{"channel":"canvas-project-1","nonce":"n","instance":"i","id":1}"#, String(repeating: "x", count: 5 * 1024 * 1024)]
        for bad in malformed { let outcome = await code(bad); XCTAssertEqual(outcome, "adapter_request", String(bad.prefix(60))) }
        let stale = await code(good); XCTAssertEqual(stale, "adapter_stale_instance", "nothing is mounted, so no instance is current")
        valid = false
        let revoked = await code(good); XCTAssertEqual(revoked, "revoked_engine", "a revoked engine lease ends adapter access")
        let mounted = await refusal { _ = try await host.mount(buildDir: "dist") }
        XCTAssertEqual(mounted, "revoked_engine")
        valid = true
        let unavailable = await refusal { _ = try await host.mount(buildDir: "dist") }
        XCTAssertEqual(unavailable, "project_unavailable", "no project access, no adapter")
        let current = await refusal { _ = try await host.currentInfo() }
        XCTAssertEqual(current, "adapter_unavailable")
        XCTAssertNil(host.info)
    }
    private func refusal(_ work: () async throws -> Void) async -> String { do { try await work(); return "accepted" } catch let e as CanvasControlError { return e.code } catch { return "other" } }
    func testBridgeAdapterMethodsNeedAReadyEngineAndAHost() async throws {
        let state = root.appendingPathComponent("store")
        let binding = CanvasStorageAuthority(canvasId: "canvas", documentId: "document", sessionId: "session", lease: .init(instanceId: "i", generation: "g"))
        let storage = try CanvasStorage(root: state, authority: binding, canRead: { true }, canWrite: { true })
        var ready = false
        let bridge = CanvasBridge(binding: binding, storage: storage, validateAuthority: {}, didLoad: {}, canMutate: { ready })
        let before = try await bridge.adapterRequest("adapterInfo", .null)
        XCTAssertEqual(try CanvasJSON.parse(Data(before.utf8))["available"].map { if case .bool(false) = $0 { return true }; return false }, true, "a build without a host says so, even while the engine boots")
        do { _ = try await bridge.adapterRequest("adapterMount", .object([("buildDir", .string("dist"))])); XCTFail("mounted before ready") } catch let e as CanvasControlError { XCTAssertEqual(e.code, "engine_not_ready") }
        ready = true
        do { _ = try await bridge.adapterRequest("adapterMount", .object([("buildDir", .string("dist"))])); XCTFail("mounted without a host") } catch let e as CanvasControlError { XCTAssertEqual(e.code, "adapter_unavailable") }
        let host = CanvasProjectAdapterHost(makeAccess: { _ in nil }, validate: {})
        bridge.adapterHost = host
        for (method, payload) in [("adapterMount", CanvasJSON.object([])), ("adapterMount", .object([("buildDir", .number(1))])), ("adapterCall", .number(1)), ("adapterRegion", .object([("x", .number(0))])),
                                  ("adapterRegion", .object([("x", .number(0)), ("y", .number(0)), ("width", .number(-1)), ("height", .number(1))])), ("adapterRegion", .object([("x", .number(1e9)), ("y", .number(0)), ("width", .number(1)), ("height", .number(1))])), ("adapterNope", .null)] as [(String, CanvasJSON)] {
            do { _ = try await bridge.adapterRequest(method, payload); XCTFail("accepted \(method)") } catch let e as CanvasControlError { XCTAssertEqual(e.code, "adapter_request", method) }
        }
        var placed: CGRect?
        bridge.adapterRegion = { placed = $0 }
        _ = try await bridge.adapterRequest("adapterRegion", .object([("x", .number(300)), ("y", .number(45)), ("width", .number(600)), ("height", .number(400))]))
        XCTAssertEqual(placed, CGRect(x: 300, y: 45, width: 600, height: 400))
        let after = try await bridge.adapterRequest("adapterInfo", .null)
        XCTAssertEqual(try CanvasJSON.parse(Data(after.utf8))["instanceId"]?.text, nil, "available, but nothing mounted")
    }
}
