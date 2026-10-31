import Foundation
import WebKit

// The isolated project web adapter: a SEPARATE WKWebView that runs the project's own prebuilt components.
//
// What it is: its own non-persistent data store and web process, no script message handlers, no user scripts,
// no bridge, token or control socket. It loads only from `fdproject://app/`, whose handler reads a
// read-only, bounded, authorized project build folder through `CanvasProjectAccess` (no symlink following,
// no secrets, size and count caps). The network is denied: every response carries a content security policy,
// a content rule list blocks http(s), websockets and ftp, and every navigation outside the scheme is
// cancelled. The only network the page sees is fixture responses the adapter manifest declares.
//
// Native code never interprets what the page returns. The shell drives the view through a schema-checked,
// size-bounded envelope bound to the canvas, the engine lease and this instance, and validates every reply
// itself. Nothing here builds or installs anything.
let canvasAdapterScheme = "fdproject"

struct CanvasAdapterFixture: Equatable { let path: String; let status: Int; let contentType: String; let file: String }
/// The two things native code needs from `fd-adapter.json`: the entry document and the fixture routes.
/// Capabilities and everything else are interpreted by TypeScript.
struct CanvasAdapterNativeManifest: Equatable {
    let entry: String
    let fixtures: [CanvasAdapterFixture]
    static func parse(_ data: Data) throws -> CanvasAdapterNativeManifest {
        func bad(_ why: String) -> CanvasControlError { CanvasControlError(code: "adapter_manifest", message: "fd-adapter.json: " + why) }
        guard let json = try? CanvasJSON.parse(data, maxBytes: 64 * 1024), case .object = json, json["schemaVersion"]?.integer == 1 else { throw bad("expected an object with schemaVersion 1 (at most 64 KiB)") }
        func relative(_ value: String) -> Bool {
            !value.isEmpty && value.utf8.count <= 256 && !value.hasPrefix("/") && !value.contains("\\") && !value.utf8.contains(0)
                && value.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
        }
        let entry = json["entry"]?.text ?? "index.html"
        guard relative(entry) else { throw bad("entry must be a relative path") }
        var fixtures: [CanvasAdapterFixture] = []
        if let list = json["fixtures"] {
            guard let items = list.list, items.count <= 32 else { throw bad("at most 32 fixtures") }
            for item in items {
                guard let path = item["path"]?.text, path.hasPrefix("/"), path.utf8.count <= 256, !path.contains("?"), !path.contains("#"),
                      relative(String(path.dropFirst())), let status = item["status"]?.integer, (100...599).contains(Int(status)),
                      let type = item["contentType"]?.text, type.utf8.count <= 100, type.range(of: #"^[A-Za-z0-9.+-]+/[A-Za-z0-9.+-]+(;[ -~]*)?$"#, options: .regularExpression) != nil,
                      let file = item["file"]?.text, relative(file) else { throw bad("each fixture needs path, status, contentType and file") }
                guard !fixtures.contains(where: { $0.path == path }) else { throw bad("duplicate fixture path " + path) }
                fixtures.append(CanvasAdapterFixture(path: path, status: Int(status), contentType: type, file: file))
            }
        }
        return CanvasAdapterNativeManifest(entry: entry, fixtures: fixtures)
    }
}

struct CanvasAdapterReply: Equatable { let status: Int; let headers: [String: String]; let body: Data }

/// Every response, including errors, carries this policy. Scripts and styles come from the build output only,
/// there are no frames, plugins, forms or network connections, and `connect-src` reaches only the scheme's own
/// (fixture) responses.
let canvasAdapterPolicy = "default-src 'none'; script-src 'self' fdproject:; style-src 'self' fdproject: 'unsafe-inline'; img-src 'self' fdproject: data: blob:; font-src 'self' fdproject: data:; media-src 'self' fdproject:; connect-src 'self' fdproject:; worker-src 'self' fdproject: blob:; frame-src 'none'; object-src 'none'; base-uri 'self'; form-action 'none'"

/// The selected build, pinned: every file's SHA-256 and size as TypeScript recorded them at selection. Only
/// these files are ever served, and only while their bytes still match, so the build that runs is the build
/// that was selected, on first load and on every remount. A rebuilt, edited or added file is refused.
struct CanvasAdapterPin: Equatable {
    struct File: Equatable { let sha256: String; let bytes: Int }
    static let maxFiles = 400
    let hash: String
    let files: [String: File]
    static func parse(hash: String?, files list: CanvasJSON?) throws -> CanvasAdapterPin {
        func bad(_ why: String) -> CanvasControlError { CanvasControlError(code: "adapter_request", message: "Adapter pin: " + why) }
        guard let hash, CanvasBlobStore.validHash(hash), let items = list?.list, !items.isEmpty, items.count <= maxFiles else { throw bad("a bundle hash and at most \(maxFiles) files are required") }
        var files: [String: File] = [:], canonical: [CanvasJSON] = []
        for item in items {
            guard let path = item["path"]?.text, !path.isEmpty, path.utf8.count <= 256, !path.hasPrefix("/"), !path.contains("\\"), !path.utf8.contains(0),
                  path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  let sha = item["sha256"]?.text, CanvasBlobStore.validHash(sha), let bytes = item["bytes"]?.integer, bytes <= 8 << 20, files[path] == nil else { throw bad("each file needs a unique relative path, sha256 and size") }
            files[path] = File(sha256: sha, bytes: Int(bytes))
            canonical.append(.object([("path", .string(path)), ("sha256", .string(sha)), ("bytes", .number(Double(bytes)))]))
        }
        guard files["fd-adapter.json"] != nil else { throw bad("the adapter manifest must be pinned") }
        guard CanvasJSON.array(canonical).hash == hash else { throw bad("the file list does not match its bundle hash") }
        return CanvasAdapterPin(hash: hash, files: files)
    }
    /// Reads a pinned file and refuses it unless it still has the pinned size and bytes.
    @MainActor func read(_ path: String, from access: CanvasProjectAccess) throws -> Data {
        func changed(_ why: String) -> CanvasControlError { CanvasControlError(code: "adapter_bundle_changed", message: "\(path) \(why) since this build was selected; select it again.") }
        guard let pinned = files[path] else { throw CanvasControlError(code: "adapter_bundle_unpinned", message: "\(path) is not part of the selected build.") }
        let bytes: Data
        do { bytes = try access.read(path) } catch let error as CanvasControlError where error.code == "project_not_found" { throw changed("is gone") }
        guard bytes.count == pinned.bytes, CanvasBlobStore.hash(bytes) == pinned.sha256 else { throw changed("changed") }
        return bytes
    }
    /// Every pinned file, before anything runs. A differing build never mounts under an old selection.
    @MainActor func verifyAll(with access: CanvasProjectAccess) throws { for path in files.keys.sorted() { _ = try read(path, from: access) } }
}

@MainActor final class CanvasProjectSchemeHandler: NSObject, WKURLSchemeHandler {
    let access: CanvasProjectAccess
    let manifest: CanvasAdapterNativeManifest
    let pin: CanvasAdapterPin
    init(access: CanvasProjectAccess, manifest: CanvasAdapterNativeManifest, pin: CanvasAdapterPin) { self.access = access; self.manifest = manifest; self.pin = pin }
    static func mime(_ path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json", "map": return "application/json; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "ico": return "image/x-icon"
        case "woff2": return "font/woff2"
        case "woff": return "font/woff"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "wasm": return "application/wasm"
        case "txt": return "text/plain; charset=utf-8"
        default: return "application/octet-stream"
        }
    }
    private static func headers(_ type: String, count: Int) -> [String: String] {
        ["Content-Type": type, "Content-Length": String(count), "Content-Security-Policy": canvasAdapterPolicy, "X-Content-Type-Options": "nosniff",
         "Cache-Control": "no-store", "Referrer-Policy": "no-referrer", "Cross-Origin-Resource-Policy": "same-origin"]
    }
    private static func failure(_ status: Int, _ code: String) -> CanvasAdapterReply {
        let body = Data("refused: \(code)".utf8)
        return CanvasAdapterReply(status: status, headers: headers("text/plain; charset=utf-8", count: body.count), body: body)
    }
    /// The whole policy in one pure function: method, scheme and host, then declared fixtures, then confined
    /// build files. A request the manifest does not declare and the build does not contain is a 404, never a
    /// network fetch.
    /// Counts requests the handler has answered, so tests can prove that nothing loaded before consent.
    static var served = 0
    func reply(method: String, url: URL) -> CanvasAdapterReply {
        Self.served += 1
        guard method == "GET" || method == "HEAD" else { return Self.failure(405, "method") }
        guard url.scheme == canvasAdapterScheme, url.host == "app", url.port == nil, url.user == nil, url.password == nil else { return Self.failure(400, "origin") }
        let path = url.path.isEmpty ? "/" : url.path
        do {
            let (file, type, status): (String, String, Int)
            if let fixture = manifest.fixtures.first(where: { $0.path == path }) { (file, type, status) = (fixture.file, fixture.contentType, fixture.status) }
            else { let name = path == "/" ? manifest.entry : String(path.dropFirst()); (file, type, status) = (name, Self.mime(name), 200) }
            let bytes = try pin.read(file, from: access)
            return CanvasAdapterReply(status: status, headers: Self.headers(type, count: bytes.count), body: method == "HEAD" ? Data() : bytes)
        } catch let error as CanvasControlError {
            switch error.code {
            case "project_not_found", "project_not_regular": return Self.failure(404, error.code)
            case "adapter_bundle_unpinned", "adapter_bundle_changed": return Self.failure(403, error.code)
            case "project_too_large": return Self.failure(413, error.code)
            case "project_limit": return Self.failure(503, error.code)
            case "canvas_disabled", "project_foreign", "project_unavailable": return Self.failure(503, error.code)
            default: return Self.failure(403, error.code)
            }
        } catch { return Self.failure(500, "read") }
    }
    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else { urlSchemeTask.didFailWithError(CanvasControlError(code: "adapter_request", message: "no URL")); return }
        let result = reply(method: urlSchemeTask.request.httpMethod ?? "GET", url: url)
        guard let response = HTTPURLResponse(url: url, statusCode: result.status, httpVersion: "HTTP/1.1", headerFields: result.headers) else { urlSchemeTask.didFailWithError(CanvasControlError(code: "adapter_response", message: "response")); return }
        urlSchemeTask.didReceive(response); urlSchemeTask.didReceive(result.body); urlSchemeTask.didFinish()
    }
    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

/// Only used to deliver the user's own clicks to the host while element picking is on.
final class CanvasAdapterWebView: WKWebView {
    var interceptor: ((NSPoint) -> Void)?
    override func mouseDown(with event: NSEvent) {
        if let interceptor { interceptor(convert(event.locationInWindow, from: nil)); return }
        super.mouseDown(with: event)
    }
}

/// One mounted adapter. The instance ID and nonce are native-issued and unguessable; a callback or request
/// naming any other instance is dropped.
@MainActor final class CanvasProjectAdapterInstance: NSObject, WKNavigationDelegate, WKUIDelegate {
    static let envelopeLimit = 4 * 1024 * 1024
    static let replyLimit = 4 * 1024 * 1024
    static let timeout: UInt64 = 10_000_000_000
    static let hostWorld = WKContentWorld.world(name: "flightdeck-adapter-host")
    static let pageKinds: Set<String> = ["mount", "apply", "capture", "restore", "dispose"]
    static let hostKinds: Set<String> = ["resolve", "pick", "highlight", "pickmode", "takepick"]
    let id = UUID().uuidString.lowercased(), nonce = UUID().uuidString.lowercased()
    let buildDir: String
    let pin: CanvasAdapterPin
    let view: CanvasAdapterWebView
    var onTerminate: ((String) -> Void)?
    private var navigation: CheckedContinuation<Void, Error>?
    private(set) var pickMode = false
    private var lastPick: CanvasJSON?
    private var stopped = false

    /// Only the adapter's own scheme. Anything else, including about:blank, file:, http(s): and data:, is cancelled.
    static func allowsNavigation(url: URL?) -> Bool {
        url?.scheme == canvasAdapterScheme && url?.host == "app" && url?.port == nil && url?.user == nil && url?.password == nil
    }
    private static var blockList: WKContentRuleList?
    private static func networkBlockList() async throws -> WKContentRuleList {
        if let blockList { return blockList }
        // WebKit rule lists take a small regular-expression subset (no alternation), so one rule per scheme.
        let rules = #"[{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}},{"trigger":{"url-filter":"^wss?://"},"action":{"type":"block"}},{"trigger":{"url-filter":"^ftp://"},"action":{"type":"block"}}]"#
        guard let list = try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "flightdeck-canvas-adapter-network", encodedContentRuleList: rules) else {
            throw CanvasControlError(code: "adapter_network_policy", message: "The network block list did not compile.")
        }
        blockList = list; return list
    }
    init(buildDir: String, pin: CanvasAdapterPin, access: CanvasProjectAccess, manifest: CanvasAdapterNativeManifest, frame: NSRect) async throws {
        self.buildDir = buildDir; self.pin = pin
        let config = WKWebViewConfiguration()
        // Own non-persistent data store (not shared with the shell; this does not prove every transient storage API is off), own web process, and an EMPTY
        // user content controller: no message handlers, no scripts, only the network block list.
        config.websiteDataStore = .nonPersistent()
        config.userContentController = WKUserContentController()
        config.userContentController.add(try await Self.networkBlockList())
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.setURLSchemeHandler(CanvasProjectSchemeHandler(access: access, manifest: manifest, pin: pin), forURLScheme: canvasAdapterScheme)
        view = CanvasAdapterWebView(frame: frame, configuration: config)
        super.init()
        view.navigationDelegate = self; view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = false
    }
    func load() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            navigation = continuation
            view.load(URLRequest(url: URL(string: "\(canvasAdapterScheme)://app/")!))
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                self?.finishNavigation(CanvasControlError(code: "adapter_timeout", message: "The adapter did not load."))
            }
        }
    }
    private func finishNavigation(_ error: Error?) {
        guard let pending = navigation else { return }; navigation = nil
        if let error { pending.resume(throwing: error) } else { pending.resume() }
    }
    func stop() {
        stopped = true; finishNavigation(CanvasControlError(code: "adapter_stale_instance", message: "The adapter was stopped."))
        view.interceptor = nil; view.stopLoading(); view.navigationDelegate = nil; view.uiDelegate = nil; view.removeFromSuperview()
    }
    // MARK: navigation policy: the scheme only
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(!stopped && Self.allowsNavigation(url: navigationAction.request.url) ? .allow : .cancel)
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(Self.allowsNavigation(url: navigationResponse.response.url) && navigationResponse.canShowMIMEType ? .allow : .cancel)
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finishNavigation(nil) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finishNavigation(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finishNavigation(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finishNavigation(CanvasControlError(code: "adapter_stale_instance", message: "The adapter's web process ended."))
        onTerminate?(id)
    }
    // MARK: driving the page
    /// The page's promise can never settle. The call therefore completes on whichever of the page's answer or the
    /// timeout comes first, and a late answer from the page is ignored; nothing here waits for WebKit to finish.
    private func run(_ script: String, _ args: [String: Any], world: WKContentWorld) async throws -> String {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            var settled = false
            let settle: (Result<String, Error>) -> Void = { result in
                guard !settled else { return }; settled = true; continuation.resume(with: result)
            }
            Task { @MainActor in
                do {
                    let value = try await self.view.callAsyncJavaScript(script, arguments: args, in: nil, contentWorld: world)
                    guard let text = value as? String, text.utf8.count <= Self.replyLimit else { settle(.failure(CanvasControlError(code: "adapter_reply", message: "The adapter returned no bounded text reply."))); return }
                    settle(.success(text))
                } catch { settle(.failure(error)) }
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: Self.timeout)
                settle(.failure(CanvasControlError(code: "adapter_timeout", message: "The adapter did not reply in time.")))
            }
        }
    }
    /// The project's own code, in the page world. Its reply is forwarded to the shell as text and validated there.
    func callPage(_ envelope: String) async throws -> String {
        try await run("return await window.flightdeckAdapter.handle(request);", ["request": envelope], world: .page)
    }
    private func scalar(_ value: CanvasJSON?) -> Double? { if case .number(let n)? = value, n.isFinite { return n }; return nil }
    /// Element mapping and picking run in an isolated content world: they read the shared DOM but cannot be
    /// influenced by page-world prototypes or globals, and they hold no native handler.
    func callHost(kind: String, payload: CanvasJSON?) async throws -> CanvasJSON {
        switch kind {
        case "resolve":
            guard let nodeId = payload?["nodeId"]?.text, nodeId.utf8.count <= 256 else { throw CanvasControlError(code: "adapter_request", message: "resolve needs a nodeId.") }
            let text = try await run("const el=document.querySelector('[data-fd-node=\"'+CSS.escape(id)+'\"]');if(!el)return JSON.stringify(null);const r=el.getBoundingClientRect();return JSON.stringify({x:r.x,y:r.y,width:r.width,height:r.height});", ["id": nodeId], world: Self.hostWorld)
            return .object([("nodeId", .string(nodeId)), ("bounds", try CanvasJSON.parse(Data(text.utf8)))])
        case "pick":
            guard let x = scalar(payload?["x"]), let y = scalar(payload?["y"]) else { throw CanvasControlError(code: "adapter_request", message: "pick needs x and y.") }
            return try await pick(x: x, y: y)
        case "highlight":
            let nodeId = payload?["nodeId"]?.text
            _ = try await run("""
            document.getElementById('flightdeck-highlight')?.remove();
            if(id){const el=document.querySelector('[data-fd-node="'+CSS.escape(id)+'"]');if(el){const r=el.getBoundingClientRect(),o=document.createElement('div');o.id='flightdeck-highlight';
            o.style.cssText='position:fixed;pointer-events:none;z-index:2147483647;outline:2px solid #007aff;outline-offset:1px;left:'+r.x+'px;top:'+r.y+'px;width:'+r.width+'px;height:'+r.height+'px';document.body.appendChild(o)}}
            return 'ok';
            """, ["id": nodeId ?? NSNull()], world: Self.hostWorld)
            return .object([])
        case "pickmode":
            pickMode = { if case .bool(true)? = payload?["enabled"] { return true }; return false }()
            view.interceptor = pickMode ? { [weak self] point in self?.nativePick(point) } : nil
            if !pickMode { lastPick = nil }
            return .object([("enabled", .bool(pickMode))])
        case "takepick":
            defer { lastPick = nil }
            return lastPick ?? .object([("nodeId", .null), ("bounds", .null)])
        default: throw CanvasControlError(code: "adapter_request", message: "unknown host request.")
        }
    }
    private func pick(x: Double, y: Double) async throws -> CanvasJSON {
        let text = try await run("const el=document.elementFromPoint(x,y)?.closest('[data-fd-node]');if(!el)return JSON.stringify({nodeId:null,bounds:null});const r=el.getBoundingClientRect();return JSON.stringify({nodeId:el.getAttribute('data-fd-node'),bounds:{x:r.x,y:r.y,width:r.width,height:r.height}});", ["x": x, "y": y], world: Self.hostWorld)
        return try CanvasJSON.parse(Data(text.utf8))
    }
    /// The user's click while picking. Recorded for the shell to take; it never reaches the page.
    func nativePick(_ point: NSPoint) {
        Task { [weak self] in
            guard let self, let found = try? await self.pick(x: Double(point.x), y: Double(point.y)) else { return }
            self.lastPick = found
        }
    }
}

/// Owns at most one adapter per canvas. Selection is explicit (the shell asks to mount a named build folder with
/// its pinned file list), the user must have allowed that exact bundle, and nothing mounts on its own.
@MainActor final class CanvasProjectAdapterHost {
    struct Info: Equatable { let instanceId: String; let nonce: String; let buildDir: String }
    typealias AccessFactory = (_ buildDir: String) -> CanvasProjectAccess?
    private let makeAccess: AccessFactory
    private let validate: () throws -> Void
    let consent: CanvasAdapterConsentGate
    private(set) var current: CanvasProjectAdapterInstance?
    private var pending: CanvasProjectAdapterInstance?
    private var generation = 0
    private var remount: Task<Void, Never>?
    private(set) var failure: String?
    private(set) var staleTerminationsIgnored = 0
    private(set) var recoveries = 0
    /// What the shell last asked for, so a replacement instance comes back as it was.
    private var pickModeWanted = false
    var frame = NSRect(x: 0, y: 0, width: 800, height: 600)
    var onViewChanged: ((WKWebView?) -> Void)?
    /// Deterministic seam for lifecycle races: runs after a mount has loaded and before it would be published.
    var beforePublish: (() async -> Void)?
    /// `validate` throws unless Canvas is enabled and the engine lease the shell holds is still current.
    init(makeAccess: @escaping AccessFactory, validate: @escaping () throws -> Void, consent: CanvasAdapterConsentGate) { self.makeAccess = makeAccess; self.validate = validate; self.consent = consent }
    var info: Info? { current.map { Info(instanceId: $0.id, nonce: $0.nonce, buildDir: $0.buildDir) } }
    func region(_ rect: CGRect) { frame = NSRect(origin: .zero, size: rect.size); current?.view.setFrameSize(rect.size) }
    private func begin() -> Int { generation += 1; pending?.stop(); pending = nil; return generation }
    private func stale() -> CanvasControlError { CanvasControlError(code: "adapter_stale_instance", message: "This mount was superseded, disposed or lost its authority before it finished.") }
    /// `ticket` is the generation a queued recovery was scheduled under. A mount that is not the newest thing the
    /// host was asked to do (disposed, or superseded by another selection since) refuses before it touches anything.
    func mount(buildDir: String, pin: CanvasAdapterPin, prompt: Bool = true, ticket: Int? = nil) async throws -> Info {
        if let ticket, ticket != generation || Task.isCancelled { throw stale() }
        try validate()
        guard let access = makeAccess(buildDir), let check = makeAccess(buildDir) else { throw CanvasControlError(code: "project_unavailable", message: "Project files are not available to this canvas.") }
        // The pinned build, before anything of it runs: a changed manifest or file refuses the mount.
        try pin.verifyAll(with: check)
        let manifest = try CanvasAdapterNativeManifest.parse(try pin.read("fd-adapter.json", from: access))
        // The user decides before any page or script of the build loads.
        switch try consent.decide(buildDir: buildDir, bundleHash: pin.hash, prompt: prompt) {
        case .allowed: break
        case .pending: throw CanvasControlError(code: "adapter_consent_required", message: "Flight Deck is asking the user to allow running this build. Select it again after they answer.")
        case .denied: throw CanvasControlError(code: "adapter_consent_denied", message: "The user did not allow running this build.")
        }
        let token = begin()
        let instance = try await CanvasProjectAdapterInstance(buildDir: buildDir, pin: pin, access: access, manifest: manifest, frame: frame)
        guard generation == token else { instance.stop(); throw stale() }
        pending = instance
        do { try await instance.load() } catch { instance.stop(); if pending === instance { pending = nil }; throw error }
        await beforePublish?()
        // Every await above can outlive the situation that started it: disposal, a newer mount, a revoked lease.
        guard generation == token, pending === instance, (try? validate()) != nil else { instance.stop(); if pending === instance { pending = nil }; throw stale() }
        teardown(); pending = nil
        instance.onTerminate = { [weak self] id in self?.terminated(id) }
        current = instance; failure = nil
        onViewChanged?(instance.view)
        if pickModeWanted { _ = try? await instance.callHost(kind: "pickmode", payload: .object([("enabled", .bool(true))])) }
        return Info(instanceId: instance.id, nonce: instance.nonce, buildDir: buildDir)
    }
    /// After a web-process loss the adapter is mounted again, as a NEW instance of the SAME pinned build, and the
    /// shell re-applies the committed revision. A report from any instance other than the current one is stale.
    func terminated(_ id: String) {
        guard let instance = current, instance.id == id else { staleTerminationsIgnored += 1; return }
        let dir = instance.buildDir, pin = instance.pin
        instance.stop(); current = nil; onViewChanged?(nil)
        recoveries += 1
        // Captured now: the task body runs later, and a dispose or newer selection in between has moved the generation on.
        let ticket = generation
        remount = Task { [weak self] in
            guard let self else { return }
            do { _ = try await self.mount(buildDir: dir, pin: pin, prompt: false, ticket: ticket) }
            catch let error as CanvasControlError where error.code == "adapter_stale_instance" { return }
            catch { if self.current == nil { self.failure = (error as? CanvasControlError).map { "\($0.code): \($0.message)" } ?? String(describing: error) } }
        }
    }
    /// The live instance, waiting for a recovery in progress.
    func currentInfo() async throws -> Info {
        await remount?.value
        guard let info else { throw CanvasControlError(code: "adapter_unavailable", message: failure ?? "No adapter is mounted for this canvas.") }
        return info
    }
    /// Stops the live instance AND anything still being mounted or remounted, and drops open consent prompts.
    func dispose() {
        generation += 1
        pending?.stop(); pending = nil
        remount?.cancel(); remount = nil
        consent.cancelAll()
        pickModeWanted = false
        teardown()
    }
    private func teardown() {
        guard let instance = current else { return }
        instance.stop(); current = nil; onViewChanged?(nil)
    }
    /// One request envelope from the shell. Checked against the canvas lease (via `validate`), the live
    /// instance and its nonce, then routed: page kinds to the project's code, host kinds to the isolated world.
    func call(_ envelope: String) async throws -> String {
        try validate()
        guard envelope.utf8.count <= CanvasProjectAdapterInstance.envelopeLimit, let json = try? CanvasJSON.parse(Data(envelope.utf8), maxBytes: CanvasProjectAdapterInstance.envelopeLimit), case .object = json,
              json["channel"]?.text == "canvas-project-1", let instance = json["instance"]?.text, let nonce = json["nonce"]?.text, let kind = json["kind"]?.text, let id = json["id"]?.integer else {
            throw CanvasControlError(code: "adapter_request", message: "Adapter requests are bounded envelopes with channel, instance, nonce, id and kind.")
        }
        guard let live = current, live.id == instance else { throw CanvasControlError(code: "adapter_stale_instance", message: "That adapter instance is no longer current.") }
        guard live.nonce == nonce else { throw CanvasControlError(code: "adapter_request", message: "Adapter nonce mismatch.") }
        if CanvasProjectAdapterInstance.pageKinds.contains(kind) { return try await live.callPage(envelope) }
        guard CanvasProjectAdapterInstance.hostKinds.contains(kind) else { throw CanvasControlError(code: "adapter_request", message: "Unknown adapter request kind.") }
        if kind == "pickmode" { if case .bool(true)? = json["payload"]?["enabled"] { pickModeWanted = true } else { pickModeWanted = false } }
        guard case .object(let pairs) = try await live.callHost(kind: kind, payload: json["payload"]) else { throw CanvasControlError(code: "adapter_reply", message: "Host reply was not an object.") }
        let replyKind = ["resolve": "resolved", "pick": "picked", "takepick": "picked", "highlight": "highlighted", "pickmode": "pickmode"][kind]!
        return CanvasJSON.object([("channel", .string("canvas-project-1")), ("nonce", .string(nonce)), ("instance", .string(instance)), ("id", .number(Double(id))), ("kind", .string(replyKind))] + pairs).json
    }
    /// Test hook for the user's click while picking; production clicks arrive through the web view subclass.
    func simulatePick(x: Double, y: Double) { current?.nativePick(NSPoint(x: x, y: y)) }
}
