import AppKit
import WebKit
import Foundation
import Darwin

/// Accepts TCP connections on 127.0.0.1 and counts them. Any connection means something reached the network.
final class ConnectionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var listener: Int32 = -1
    private(set) var port: UInt16 = 0
    var connections: Int { lock.lock(); defer { lock.unlock() }; return count }
    func reset() { lock.lock(); count = 0; lock.unlock() }
    init() throws {
        listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in(); address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = inet_addr("127.0.0.1"); address.sin_port = 0
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, Darwin.listen(listener, 16) == 0 else { throw CanvasWebKitHarness.Failure(description: "listener setup failed") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) } }
        port = UInt16(bigEndian: address.sin_port)
        let fd = listener
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { return }
                lock.lock(); count += 1; lock.unlock()
                close(client)
            }
        }
    }
    func stop() { close(listener) }
}

extension CanvasWebKitHarness {
    /// Real WebKit, windowless: the isolated project adapter. A prebuilt project bundle (checked in under
    /// Resources/Canvas/test/fixtures/adapter-project) is selected explicitly, mounted in its own web view,
    /// rendered through the project's own components, mapped, attacked from inside, crashed and recovered.
    @MainActor static func adapter() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-adapter-wk-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let projectDir = base.appendingPathComponent("project"), outside = base.appendingPathComponent("outside")
        let fixture = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/Canvas/test/fixtures/adapter-project")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture, to: projectDir)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("TOP-SECRET-OUTSIDE".utf8).write(to: outside.appendingPathComponent("secret.txt"))
        try Data("API_KEY=TOP-SECRET-ENV".utf8).write(to: projectDir.appendingPathComponent("bundle/.env"))
        let counter = try ConnectionCounter(); defer { counter.stop() }
        let authority = CanvasStorageAuthority(canvasId: "canvas", documentId: "document", sessionId: "session", lease: .init(instanceId: "stopped", generation: "0"))
        let storage = try CanvasStorage(root: base.appendingPathComponent("store"), authority: authority, canRead: { true }, canWrite: { true }, sealer: webKitSealer(base))
        let resources = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/Canvas/production")
        var coordinator: CanvasEngineCoordinator!
        var adapterHost: CanvasProjectAdapterHost!
        coordinator = CanvasEngineCoordinator(storage: storage, enabled: { true }) { lease in
            let binding = CanvasStorageAuthority(canvasId: "canvas", documentId: "document", sessionId: "session", lease: lease)
            let validate = { try coordinator.check(lease) }
            let runtime = try CanvasWebView(binding: binding, storage: storage, resources: resources, validate: validate, canMutate: { coordinator.state == .ready }, replaying: { if coordinator.state == .loading { try coordinator.replaying(lease) } }, processLoss: { coordinator.processLost(lease) })
            runtime.bridge.projectAccess = CanvasProjectAccess(root: { projectDir }, authorize: {})
            let gate = CanvasAdapterConsentGate(canvasId: "canvas", store: ConsentToAnything(), prompter: nil, projectName: { "Orders" }, context: { try validate(); return lease.generation })
            let host = CanvasProjectAdapterHost(makeAccess: { dir in CanvasProjectAccess(root: { projectDir }, limits: .adapter, prefix: dir, authorize: {}) }, validate: validate, consent: gate)
            host.onViewChanged = { [weak runtime] view in runtime?.attachAdapter(view) }
            runtime.bridge.adapterHost = host; runtime.onStop = { [weak host] in host?.dispose() }
            adapterHost = host
            // Anything that ever reaches the shell page from elsewhere is recorded here.
            runtime.view.configuration.userContentController.addUserScript(WKUserScript(source: "if(window===top){window.stray=[];window.addEventListener('message',e=>window.stray.push(String(e.data?.channel)))}", injectionTime: .atDocumentStart, forMainFrameOnly: false))
            return runtime
        }
        coordinator.start(); await coordinator.waitForBoot()
        try require(coordinator.state == .ready, "adapter engine failed: " + (coordinator.failure ?? "unknown"))
        guard let runtime = coordinator.runtime as? CanvasWebView else { throw Failure(description: "missing runtime") }
        try requireWindowlessCompletion(coordinator)
        func refusal(_ work: () async throws -> String) async -> String {
            do { _ = try await work(); return "accepted" } catch let error as CanvasControlError { return error.code } catch { return String(describing: error) }
        }
        func record(_ id: String, _ node: String) -> String { #"{"id":"\#(id)","ops":[\#(node)]}"# }
        func seq(_ n: Int, _ lines: [String]) -> String { #"{"v":1,"stream":"adapter-wk","seq":\#(n),"data":"\#(Data(lines.joined(separator: "\n").appending("\n").utf8).base64EncodedString())"}"# }
        func page(_ script: String, _ args: [String: Any] = [:]) async throws -> String {
            guard let view = adapterHost.current?.view else { throw Failure(description: "no adapter view") }
            let value = try await view.callAsyncJavaScript(script, arguments: args, in: nil, contentWorld: .page)
            guard let text = value as? String else { throw Failure(description: "non-string adapter result") }; return text
        }
        let screen = #"{"op":"add","to":"root","id":"screen","type":"VStack","props":{"gap":8},"kids":[{"id":"card","type":"GroupBox","props":{"title":"Orders"},"kids":[{"id":"orders","type":"OrdersTable"}]},{"id":"row","type":"HStack","kids":[{"id":"name","type":"TextField","props":{"placeholder":"Customer"}},{"id":"save","type":"Button","props":{"title":"Save","role":"default"}}]}]}"#
        _ = try await coordinator.stream(seq(1, [record("seed", screen)]))
        // 1. Nothing runs until the adapter is selected explicitly.
        let discovered = try CanvasJSON.parse(Data(try await coordinator.apply(#"{"kind":"project.discover"}"#).utf8))
        guard let hash = discovered["hash"]?.text else { throw Failure(description: "manifest hash missing") }
        try require(adapterHost.current == nil && adapterHost.info == nil, "discovery started project code")
        func select(_ extra: String) async -> String { await refusal { try await coordinator.apply(#"{"kind":"project.adapter","adapter":"isolated-web","manifestHash":"\#(hash)"\#(extra)}"#) } }
        var outcome = await select(#","buildDir":"bundle""#); try require(outcome == "confirmation_required", "unconfirmed selection: " + outcome)
        outcome = await select(#","confirm":true"#); try require(outcome == "build_dir_required", "no build folder: " + outcome)
        outcome = await select(#","confirm":true,"buildDir":"../outside""#); try require(outcome == "adapter_request", "escaping build folder: " + outcome)
        outcome = await select(#","confirm":true,"buildDir":"nodir""#); try require(outcome == "project_not_found", "missing build folder: " + outcome)
        try require(adapterHost.current == nil, "a refused selection mounted an adapter")
        // 2. Selected explicitly: a separate, unprivileged view that loads only the project's build output.
        let chosen = try CanvasJSON.parse(Data(try await coordinator.apply(#"{"kind":"project.adapter","adapter":"isolated-web","manifestHash":"\#(hash)","confirm":true,"buildDir":"bundle"}"#).utf8))
        try require(chosen["refs"]?.list?.count == 3, "selection did not pin manifest, bundle and adapter: " + chosen.json)
        guard let first = adapterHost.current else { throw Failure(description: "adapter did not mount") }
        let adapterView = first.view, config = adapterView.configuration
        try require(!config.websiteDataStore.isPersistent && config.websiteDataStore !== runtime.view.configuration.websiteDataStore, "adapter shares or persists website data")
        try require(config.userContentController.userScripts.isEmpty && config.userContentController !== runtime.view.configuration.userContentController, "adapter has a script or shares the shell's controller")
        try require(runtime.view.subviews.contains(adapterView), "adapter view is not placed beside the shell preview")
        // The project's own components rendered the authored nodes, with its CSS, provider and fixture data.
        try require(try await page("return document.querySelector('[data-fd-node=save]').textContent;") == "Save", "project Button did not render")
        try require(try await page("return getComputedStyle(document.querySelector('[data-fd-node=save]')).backgroundColor;") == "rgb(122, 47, 208)", "project styling did not apply")
        try require(try await page("return document.documentElement.getAttribute('data-theme');") == "orders-light", "project provider did not run")
        try require(try await page("return String(document.querySelectorAll('[data-fd-node=orders] tr').length);") == "2", "fixture response did not reach the project component")
        try require(try await page("return typeof window.webkit;") == "undefined", "adapter page sees window.webkit")
        try require(try await page("const r=await fetch('/theme.css');return r.headers.get('content-security-policy')||'';").contains("connect-src 'self' fdproject:"), "responses lack the content security policy")
        let seqBefore = try storage.load(canvasId: "canvas").lastSeq
        // 3. Element mapping and geometry for comments and history, over the validated envelope.
        func envelope(_ kind: String, _ payload: String, id: Int = 1, info: CanvasProjectAdapterHost.Info? = nil) throws -> String {
            guard let live = info ?? adapterHost.info else { throw Failure(description: "no instance") }
            return #"{"channel":"canvas-project-1","nonce":"\#(live.nonce)","instance":"\#(live.instanceId)","id":\#(id),"kind":"\#(kind)","payload":\#(payload)}"#
        }
        let resolved = try CanvasJSON.parse(Data(try await adapterHost.call(try envelope("resolve", #"{"nodeId":"save"}"#)).utf8))
        guard case .number(let w)? = resolved["bounds"]?["width"], case .number(let x)? = resolved["bounds"]?["x"], case .number(let y)? = resolved["bounds"]?["y"], case .number(let h)? = resolved["bounds"]?["height"], w > 0, h > 0 else { throw Failure(description: "resolve gave no geometry: " + resolved.json) }
        let picked = try CanvasJSON.parse(Data(try await adapterHost.call(try envelope("pick", #"{"x":\#(x + w / 2),"y":\#(y + h / 2)}"#)).utf8))
        try require(picked["nodeId"]?.text == "save" && picked["kind"]?.text == "picked", "pick did not map to the authored node: " + picked.json)
        try require(try CanvasJSON.parse(Data(try await adapterHost.call(try envelope("resolve", #"{"nodeId":"absent"}"#)).utf8))["bounds"]?.isNull == true, "an absent node resolved")
        _ = try await adapterHost.call(try envelope("pickmode", #"{"enabled":true}"#))
        adapterHost.simulatePick(x: x + w / 2, y: y + h / 2)
        for _ in 0..<100 { if try CanvasJSON.parse(Data(try await adapterHost.call(try envelope("takepick", "{}")).utf8))["nodeId"]?.text == "save" { break }; try await Task.sleep(nanoseconds: 50_000_000) }
        _ = try await adapterHost.call(try envelope("pickmode", #"{"enabled":false}"#))
        // The shell reports where the preview area is; the adapter view follows it (clamped to the shell view).
        let rect = #"{"x":300,"y":45,"width":600,"height":400}"#
        _ = try await js(runtime, "return String(await window.webkit.messageHandlers.canvas.postMessage(" + CanvasJSON.string(CanvasJSON.object([("transportVersion", .number(1)), ("canvasId", .string("canvas")), ("lease", .object([("instanceId", .string(coordinator.lease!.instanceId)), ("generation", .string(coordinator.lease!.generation))])), ("method", .string("adapterRegion")), ("payload", try CanvasJSON.parse(Data(rect.utf8)))]).json).json + "));")
        try require(adapterView.frame.width == 600 && adapterView.frame.height == 400 && adapterView.frame.minX == 300, "adapter view did not follow the reported region: \(adapterView.frame)")
        // 4. Escape attempts from inside project code. Nothing reaches the network, the file system, the shell or native code.
        _ = try? await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(counter.port)/control")!)
        try require(counter.connections >= 1, "the counting listener is not working")
        counter.reset()
        let probeText = try await page("return JSON.stringify(await window.flightdeckAdapter.probe({origin: o}));", ["o": "http://127.0.0.1:\(counter.port)"])
        let probe = try CanvasJSON.parse(Data(probeText.utf8))
        func value(_ key: String) -> String { probe[key]?.text ?? "missing" }
        for key in ["fetchHttp", "fetchFile", "xhrHttp", "webSocket", "image", "script", "frame"] {
            try require(!["reached", "loaded", "missing", "cross-origin-loaded"].contains(value(key)) && !value(key).hasPrefix("document:"), "\(key) got out: " + probeText)
        }
        try require(value("windowOpen") == "blocked", "window.open opened a window: " + probeText)
        try require(probe["locationUnchanged"].map { if case .bool(true) = $0 { return true }; return false } == true, "top or file navigation moved the page: " + probeText)
        try require(adapterHost.current?.view.url?.scheme == canvasAdapterScheme, "adapter navigated away: " + String(describing: adapterHost.current?.view.url))
        try require(value("webkit") == "undefined" && probe["messageHandlers"]?.list?.isEmpty == true, "window.webkit.messageHandlers is reachable: " + probeText)
        try require(value("forgedPostMessage") == "self-only", "the adapter has a parent or top to message: " + probeText)
        try require(value("fixtureOrders") == "200:2", "declared fixture response missing: " + probeText)
        try require(value("undeclaredApi") == "403" && ["403", "404"].contains(value("traversal")) && value("dotEnv") == "403" && value("postFixture") == "405", "undeclared, traversal, secret or POST requests were not refused: " + probeText)
        try await Task.sleep(nanoseconds: 700_000_000)
        try require(counter.connections == 0, "project code reached the network (\(counter.connections) connection(s))")
        // The shell's own built-in preview frame posts canvas-preview-1 messages; nothing else may arrive.
        try require(try await js(runtime, "return JSON.stringify(window.stray.filter(c=>c!=='canvas-preview-1'));") == "[]", "a message from the adapter reached the shell")
        try require(try storage.load(canvasId: "canvas").lastSeq == seqBefore, "adapter code changed durable state")
        // 5. Recovery: the adapter's web process ends. The shell engine is untouched; a NEW instance is mounted.
        let old = first.id, oldInfo = adapterHost.info!
        let pid = (adapterView.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value ?? 0
        try require(pid > 0 && pid != getpid(), "adapter web process id missing"); try require(kill(pid, SIGKILL) == 0, "could not end the adapter's web process")
        for _ in 0..<200 { if let live = adapterHost.current, live.id != old { break }; try await Task.sleep(nanoseconds: 50_000_000) }
        guard let second = adapterHost.current, second.id != old else { throw Failure(description: "adapter did not recover: " + (adapterHost.failure ?? "no failure recorded")) }
        try require(adapterHost.recoveries == 1 && coordinator.state == .ready && (try storage.load(canvasId: "canvas").lastSeq) == seqBefore, "the shell engine or journal was affected by the adapter's crash")
        let staleReply = await refusal { try await adapterHost.call(try envelope("apply", #"{"state":{}}"#, info: oldInfo)) }
        try require(staleReply == "adapter_stale_instance", "an old instance was still addressable: " + staleReply)
        adapterHost.terminated(old)
        try require(adapterHost.staleTerminationsIgnored == 1 && adapterHost.current?.id == second.id, "a stale termination report replaced the live instance")
        // The next commit goes through the shell, which finds the new instance and mounts it at the COMMITTED revision first.
        let edit = try await coordinator.stream(seq(2, [record("edit-1", #"{"op":"set","id":"save","props":{"title":"After crash"}}"#)]))
        try require(edit.contains("committed"), "edit after the crash was not committed: " + edit)
        try require(try await page("return document.querySelector('[data-fd-node=save]').textContent;") == "After crash", "the recovered adapter did not show the committed edit")
        try require(try await page("return String(document.querySelectorAll('[data-fd-node=orders] tr').length);") == "2", "the recovered adapter lost the committed screen or fixture data")
        // 6. Switching back stops the adapter and removes its view.
        _ = try await coordinator.apply(#"{"kind":"project.adapter","adapter":"builtin-kit"}"#)
        try require(adapterHost.current == nil && !runtime.view.subviews.contains(second.view), "the adapter kept running after switching back")
        try requireWindowlessCompletion(coordinator)
        coordinator.disable()
        print("ADAPTER WK PASS: explicit selection, separate non-persistent view with no handlers or scripts, project components with styling/provider/fixture data, element mapping and picks, file/network/navigation/window.webkit/postMessage escapes refused (0 connections), crash then re-mount at the committed revision, stale instance ignored; zero windows")
    }
}
