import AppKit
import WebKit

@MainActor final class CanvasWebView: NSObject, CanvasEngineRuntime, WKNavigationDelegate {
    private(set) var information: String?
    let view: WKWebView
    let bridge: CanvasBridge
    let bootstrap: String
    var onProcessLoss: () -> Void
    /// Called when this runtime stops, so anything it hosts (the adapter view) stops with it.
    var onStop: (() -> Void)?
    private weak var adapterView: WKWebView?
    /// Where the shell said the preview area is; a replacement adapter view is placed there again.
    private var adapterRect: CGRect?
    private var panel: CanvasWindow?
    private var navigation: CheckedContinuation<Void, Error>?
    private var timeout: Task<Void, Never>?
    private var stopped = false
    private var evaluation: (UUID, CheckedContinuation<String, Error>)?
    private var evaluationTimeout: Task<Void, Never>?
    /// Recovery is the one evaluation judged by progress: the engine heartbeats through the bridge while it replays, and only silence is fatal.
    static let commandTimeoutNanos: UInt64 = 20_000_000_000, recoveryStallNanos: UInt64 = 20_000_000_000
    private var evaluationStalls = false
    init(binding: CanvasStorageAuthority, storage: CanvasStorage, resources: URL,
         validate: @escaping () throws -> Void, canMutate: @escaping () -> Bool = { true }, replaying: @escaping () throws -> Void, processLoss: @escaping () -> Void) throws {
        bridge = CanvasBridge(binding: binding, storage: storage, validateAuthority: validate, didLoad: replaying, canMutate: canMutate)
        onProcessLoss = processLoss
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let resourceHandler = try CanvasResourceHandler(root: resources)
        bridge.readBundledResource = { name in
            guard CanvasResourceHandler.names.contains(name) else { throw CanvasStorageError.authority }
            return try resourceHandler.resource(URL(string: "canvas://app/" + name)!).0
        }
        config.setURLSchemeHandler(resourceHandler, forURLScheme: "canvas")
        config.userContentController.addScriptMessageHandler(bridge, contentWorld: .page, name: "canvas")
        view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 720), configuration: config)
        bootstrap = CanvasJSON.object([("canvasId", .string(binding.canvasId)), ("documentId", .string(binding.documentId)), ("sessionId", .string(binding.sessionId)), ("lease", try CanvasJSON.parse(JSONEncoder().encode(binding.lease)))]).json
        super.init(); bridge.webView = view; view.navigationDelegate = self
        bridge.adapterRegion = { [weak self] rect in self?.placeAdapter(rect) }
        bridge.onActivity = { [weak self] in self?.touchEvaluation() }
    }
    func boot() async throws {
        try await withCheckedThrowingContinuation { continuation in
            navigation = continuation
            timeout = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled else { return }
                self?.finishNavigation(CanvasControlError(code: "engine_timeout", message: "Canvas shell did not load."))
            }
            view.load(URLRequest(url: URL(string: "canvas://app/index.html")!))
        }
        let json = try await evaluate("return await window.flightdeckCanvas.boot(JSON.parse(input));", input: bootstrap, stallsOnly: true)
        information = json
        let value = try CanvasJSON.parse(Data(json.utf8))
        guard case .bool(true)? = value["validated"], value["seq"]?.integer != nil else { throw CanvasControlError.notReady }
    }
    func submit(_ command: String) async throws -> String {
        let reply = try await evaluate("return await window.flightdeckCanvas.apply(input);", input: command)
        let value = try CanvasJSON.parse(Data(reply.utf8))
        if let code = value["refusal"]?["code"]?.text { throw CanvasControlError(code: code, message: value["refusal"]?["message"]?.text ?? "Command refused") }
        information = reply
        return reply
    }
    func afterReady() async {
        // Returns at once; the shell queues the snapshot behind its own commands. A refusal or a busy view just leaves it to the next commit.
        _ = try? await evaluate("return window.flightdeckCanvas.ready();", input: "")
    }
    func stream(_ envelope: String) async throws -> String {
        let reply = try await evaluate("return await window.flightdeckCanvas.stream(input);", input: envelope)
        let value = try CanvasJSON.parse(Data(reply.utf8))
        if let code = value["refusal"]?["code"]?.text { throw CanvasControlError(code: code, message: value["refusal"]?["message"]?.text ?? "Stream refused") }
        // Status reports the latest acknowledged head, as after apply.
        if let head = value["engine"] { information = head.json }
        return reply
    }
    private func evaluate(_ script: String, input: String, stallsOnly: Bool = false) async throws -> String {
        guard !stopped else { throw CanvasControlError.notReady }
        // Opaque JSON crosses as a String argument and reply, never a Swift keyed dictionary.
        guard evaluation == nil else { throw CanvasControlError.notReady }
        return try await withCheckedThrowingContinuation { continuation in
            let id = UUID(); evaluation = (id, continuation); evaluationStalls = stallsOnly
            armEvaluationTimeout(id)
            view.callAsyncJavaScript(script, arguments: ["input": input], in: nil, in: .page) { [weak self] result in
                self?.finishEvaluation(id, result.flatMap { value in
                    guard let text = value as? String else { return .failure(CanvasControlError.notReady) }
                    return .success(text)
                })
            }
        }
    }
    private func armEvaluationTimeout(_ id: UUID) {
        evaluationTimeout?.cancel()
        let nanos = evaluationStalls ? Self.recoveryStallNanos : Self.commandTimeoutNanos
        evaluationTimeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled else { return }
            self?.finishEvaluation(id, .failure(CanvasControlError(code: "engine_timeout", message: evaluationStallsMessage(self?.evaluationStalls == true))))
        }
    }
    /// A recovery that is making progress is never cut off; this restarts its stall window on every bridge call.
    private func touchEvaluation() { if evaluationStalls, let id = evaluation?.0 { armEvaluationTimeout(id) } }
    private func finishEvaluation(_ id: UUID, _ result: Result<String, Error>) {
        guard let active = evaluation, active.0 == id else { return }
        evaluation = nil; evaluationStalls = false; evaluationTimeout?.cancel(); evaluationTimeout = nil
        active.1.resume(with: result)
    }

    var isVisible: Bool { panel?.window?.isVisible == true }
    func show() {
        if panel == nil { panel = CanvasWindow(content: view) }
        panel?.showWindow(nil); panel?.window?.makeKeyAndOrderFront(nil)
    }
    func closeView() { panel?.window?.orderOut(nil) }
    /// The isolated adapter's view is a sibling subview at the preview's place. It is a separate web view with
    /// its own process; the shell only reports where the preview area is.
    func attachAdapter(_ adapter: WKWebView?) {
        adapterView?.removeFromSuperview(); adapterView = adapter
        if let adapter { view.addSubview(adapter); if let adapterRect { placeAdapter(adapterRect) } }
    }
    func placeAdapter(_ rect: CGRect) {
        adapterRect = rect
        guard let adapter = adapterView else { return }
        let bounds = view.bounds, clamped = rect.intersection(CGRect(origin: .zero, size: bounds.size))
        guard !clamped.isNull else { adapter.frame = .zero; return }
        adapter.frame = view.isFlipped ? clamped : NSRect(x: clamped.minX, y: bounds.height - clamped.maxY, width: clamped.width, height: clamped.height)
    }
    func stop() {
        onStop?(); onStop = nil
        stopped = true; finishNavigation(CanvasControlError.notReady)
        if let id = evaluation?.0 { finishEvaluation(id, .failure(CanvasControlError.notReady)) }
        view.configuration.userContentController.removeScriptMessageHandler(forName: "canvas", contentWorld: .page)
        view.stopLoading(); panel?.close(); panel = nil
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finishNavigation(nil) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finishNavigation(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finishNavigation(error) }
    private func finishNavigation(_ error: Error?) {
        timeout?.cancel(); timeout = nil
        guard let pending = navigation else { return }; navigation = nil
        if let error { pending.resume(throwing: error) } else { pending.resume() }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finishNavigation(CanvasControlError.notReady)
        if let id = evaluation?.0 { finishEvaluation(id, .failure(CanvasControlError.notReady)) }
        onProcessLoss()
    }
    /// The shell may load only the bundled shell and preview documents. The one other navigation is
    /// the preview's own `about:srcdoc` frame for a ManagedHTML node: markup in a sandbox with no
    /// script permission, and no network under its content security policy.
    static func allowsNavigation(url: URL?, targetIsMainFrame: Bool?) -> Bool {
        if url?.absoluteString == "about:srcdoc" { return targetIsMainFrame == false }
        guard url?.scheme == "canvas", url?.host == "app" else { return false }
        return (targetIsMainFrame == true && url?.path == "/index.html") || (targetIsMainFrame == false && url?.path == "/preview.html")
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(Self.allowsNavigation(url: navigationAction.request.url, targetIsMainFrame: navigationAction.targetFrame?.isMainFrame) ? .allow : .cancel)
    }
}

private func evaluationStallsMessage(_ recovery: Bool) -> String {
    recovery ? "Canvas recovery made no progress for 20 s. The journal is intact; open the canvas again to retry." : "Canvas engine did not reply. Retry the same event ID after recovery."
}
