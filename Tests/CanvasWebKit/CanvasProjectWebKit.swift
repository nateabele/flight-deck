import AppKit
import WebKit
import Foundation

extension CanvasWebKitHarness {
    /// Real WebKit, windowless: streamed records, bounded project access through the real bridge, and
    /// the managed HTML sandbox. Test-only user scripts relay messages between frames. They add no
    /// native authority and the shipped shell and preview code are served unchanged.
    @MainActor static func project() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-project-wk-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let projectDir = base.appendingPathComponent("project"), outside = base.appendingPathComponent("outside")
        for dir in [projectDir.appendingPathComponent("src"), outside] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        try Data("TOP-SECRET-OUTSIDE".utf8).write(to: outside.appendingPathComponent("secret.txt"))
        try Data(":root{--color-primary:#0a84ff;--space-2:8px}".utf8).write(to: projectDir.appendingPathComponent("src/theme.css"))
        try Data("API_KEY=TOP-SECRET-ENV".utf8).write(to: projectDir.appendingPathComponent(".env"))
        try FileManager.default.createSymbolicLink(at: projectDir.appendingPathComponent("src/leak.css"), withDestinationURL: outside.appendingPathComponent("secret.txt"))
        let authority = CanvasStorageAuthority(canvasId: "canvas", documentId: "document", sessionId: "session", lease: .init(instanceId: "stopped", generation: "0"))
        let storage = try CanvasStorage(root: base.appendingPathComponent("store"), authority: authority, canRead: { true }, canWrite: { true })
        let resources = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/Canvas/production")
        var coordinator: CanvasEngineCoordinator!
        coordinator = CanvasEngineCoordinator(storage: storage, enabled: { true }) { lease in
            let binding = CanvasStorageAuthority(canvasId: "canvas", documentId: "document", sessionId: "session", lease: lease)
            let runtime = try CanvasWebView(binding: binding, storage: storage, resources: resources, validate: { try coordinator.check(lease) }, canMutate: { coordinator.state == .ready }, replaying: { if coordinator.state == .loading { try coordinator.replaying(lease) } }, processLoss: { coordinator.processLost(lease) })
            runtime.bridge.projectAccess = CanvasProjectAccess(root: { projectDir }, authorize: {})
            runtime.view.configuration.userContentController.addUserScript(WKUserScript(source: """
            if(window===top){window.managedProbe=[];window.addEventListener('message',e=>{if(e.data?.channel==='managed-relay')window.managedProbe.push(e.data.data)})}
            else if(location.pathname==='/preview.html'){
              document.addEventListener('securitypolicyviolation',e=>parent.postMessage({channel:'managed-relay',data:{kind:'csp',directive:e.violatedDirective,blocked:e.blockedURI}},'*'));
              document.addEventListener('load',e=>{if(e.target instanceof HTMLIFrameElement)parent.postMessage({channel:'managed-relay',data:{kind:'frame-load',id:e.target.dataset.nodeId}},'*')},true);
              window.addEventListener('message',e=>{
              if(e.data?.channel==='managed-probe')parent.postMessage({channel:'managed-relay',data:e.data},'*');
              if(e.source!==parent||e.data?.channel!=='managed-test')return;
              if(e.data.kind==='control')window.postMessage({channel:'managed-probe',control:true},'*');
              if(e.data.kind==='inspect'){const f=document.querySelector('[data-node-id='+e.data.nodeId+']');parent.postMessage({channel:'managed-relay',data:{kind:'inspect',sandbox:f?.getAttribute('sandbox'),scripts:f?.dataset.managedScripts,mode:f?.dataset.managedMode,srcdoc:f?.srcdoc?.length,rect:(()=>{const r=f.getBoundingClientRect();return {x:r.x,y:r.y,width:r.width,height:r.height}})()}},'*')}
              if(e.data.kind==='bridge'){const h=window.webkit?.messageHandlers?.canvas;Promise.resolve(h?h.postMessage(e.data.payload).then(r=>String(r),x=>'rejected:'+String(x)):'no-handler').then(result=>parent.postMessage({channel:'managed-relay',data:{kind:'bridge',result}},'*'))}
            })}
            """, injectionTime: .atDocumentStart, forMainFrameOnly: false))
            return runtime
        }
        coordinator.start(); await coordinator.waitForBoot()
        try require(coordinator.state == .ready, "project engine failed: " + (coordinator.failure ?? "unknown"))
        guard let runtime = coordinator.runtime as? CanvasWebView else { throw Failure(description: "missing runtime") }
        try requireWindowlessCompletion(coordinator)
        func records(_ lines: [String]) -> Data { Data((lines.joined(separator: "\n")).utf8) }
        func record(_ id: String, _ text: String) -> String { #"{"id":"\#(id)","ops":[{"op":"add","to":"root","id":"n-\#(id)","type":"Text","props":{"text":"\#(text)"}}]}"# }
        func envelope(_ seq: Int, _ action: String) -> String { #"{"v":1,"stream":"wk-1","seq":\#(seq),\#(action)}"# }
        func results(_ reply: String) throws -> [CanvasJSON] {
            guard let lines = try CanvasJSON.parse(Data(reply.utf8))["lines"]?.list else { throw Failure(description: "stream reply has no lines: " + reply) }
            return try lines.map { try CanvasJSON.parse(Data(($0.text ?? "").utf8)) }
        }
        // 1. Streamed records are durable and rendered while the stream is open; a partial record waits.
        let whole = records([record("a", "one"), record("b", "two é 😀")]) + Data("\n".utf8), partial = Data(record("c", "three").utf8.prefix(25))
        let first = try results(try await coordinator.stream(envelope(1, #""data":"\#((whole + partial).base64EncodedString())""#)))
        try require(first.map { $0["status"]?.text } == ["committed", "committed"], "stream did not commit both whole records: " + first.map(\.json).joined())
        try require(try storage.load(canvasId: "canvas").lastSeq == 2, "records were not durable before the stream ended")
        let status = try await js(runtime, "return document.querySelector('#status').textContent;")
        try require(status.contains("Committed 2"), "committed records were not rendered before end: " + status)
        let ended = try results(try await coordinator.stream(envelope(2, #""end":true"#)))
        try require(ended.map { $0["code"]?.text } == ["incomplete"], "partial record at end was not rejected: " + ended.map(\.json).joined())
        try require(try storage.load(canvasId: "canvas").lastSeq == 2, "a partial record changed the journal")
        // 2. Discovery runs through the real bounded native reader. Nothing outside the project or secret leaks.
        let discovered = try CanvasJSON.parse(Data(try await coordinator.apply(#"{"kind":"project.discover"}"#).utf8))
        try require(discovered["compact"]?.text?.contains("0 components") == true && discovered["platform"]?.text == "web", "discovery summary missing: " + discovered.json)
        try require(!discovered.json.contains("TOP-SECRET"), "discovery leaked a secret")
        try require(discovered["diagnostics"]?.list?.contains { $0["code"]?.text == "symlink_skipped" } == true, "symlink was not reported: " + discovered.json)
        let tokens = try await coordinator.apply(#"{"kind":"project.tokens"}"#)
        try require(tokens.contains("color-primary") && tokens.contains("#0a84ff") && !tokens.contains("TOP-SECRET"), "token query wrong: " + tokens)
        // 3. The trusted shell's bridge refuses traversal, links and secrets with native codes.
        func bridge(_ method: String, _ path: String) -> String {
            let lease = coordinator.lease!
            return CanvasJSON.object([("transportVersion", .number(1)), ("canvasId", .string("canvas")), ("lease", .object([("instanceId", .string(lease.instanceId)), ("generation", .string(lease.generation))])), ("method", .string(method)), ("payload", .string(path))]).json
        }
        for (path, code) in [("../outside/secret.txt", "project_path"), ("src/leak.css", "project_symlink"), (".env", "project_denied"), ("src/missing.css", "project_not_found")] {
            let reply = try await js(runtime, "return String(await window.webkit.messageHandlers.canvas.postMessage(" + CanvasJSON.string(bridge("projectRead", path)).json + "));")
            try require(reply.contains(code) && !reply.contains("TOP-SECRET") && !reply.contains("VE9QLVNFQ1JFVA"), "bridge did not refuse \(path) with \(code): " + reply)
        }
        // 4. The sandboxed preview frame has no route to project files.
        _ = try await js(runtime, "document.querySelector('iframe').contentWindow.postMessage({channel:'managed-test',kind:'bridge',payload:" + CanvasJSON.string(bridge("projectRead", "src/theme.css")).json + "},'*');return 'sent';")
        for _ in 0..<60 { if try await js(runtime, "return String(window.managedProbe.length);") != "0" { break }; try await Task.sleep(nanoseconds: 50_000_000) }
        let viaPreview = try await js(runtime, "return JSON.stringify(window.managedProbe);")
        try require(!viaPreview.contains("--color-primary") && !viaPreview.contains("OnJvb3Q"), "preview frame read a project file: " + viaPreview)
        try require(viaPreview.contains("bridge_authority") || viaPreview.contains("rejected") || viaPreview.contains("no-handler"), "preview bridge probe gave no refusal: " + viaPreview)
        // 5. Managed HTML: markup renders in a frame that runs no script. A control message proves the relay works.
        let marker = "parent.postMessage({channel:'managed-probe',ran:'script'},'*')"
        let html = "<style>html,body{margin:0;background:#ff00ff}</style><p>managed</p><script>\(marker)</script><img src=\\\"x\\\" onerror=\\\"\(marker.replacingOccurrences(of: "script", with: "handler"))\\\">"
        let head = try await js(runtime, "const e=JSON.parse(window.flightdeckCanvas.inspect());return e.state.revision;")
        let insert = #"{"eventId":"managed-1","actorId":"test","scopeId":"root","branchId":"main","baseRevision":"\#(head)","transactionId":"managed-1","operations":[{"op":"insert","parentId":"root","beforeId":null,"node":{"id":"managed","type":"ManagedHTML","props":{"html":"\#(html)","mode":"fragment","height":120},"children":[]}}]}"#
        let ack = try CanvasJSON.parse(Data(try await coordinator.apply(insert).utf8))
        try require(ack["rendered"]?["error"] == nil, "managed HTML render refused: " + ack.json)
        _ = try await js(runtime, "document.querySelector('iframe').contentWindow.postMessage({channel:'managed-test',kind:'inspect',nodeId:'managed'},'*');document.querySelector('iframe').contentWindow.postMessage({channel:'managed-test',kind:'control'},'*');return 'sent';")
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let probes = try CanvasJSON.parse(Data(try await js(runtime, "return JSON.stringify(window.managedProbe);").utf8))
        let all = probes.list ?? []
        let inspected = all.first { $0["kind"]?.text == "inspect" }
        try require(inspected?["sandbox"]?.text == "" && inspected?["scripts"]?.text == "blocked" && inspected?["mode"]?.text == "fragment" && (inspected?["srcdoc"]?.integer ?? 0) > 100, "managed frame attributes wrong: " + probes.json)
        try require(all.contains { $0["control"] != nil }, "relay control message never arrived, so the probe proves nothing: " + probes.json)
        try require(!all.contains { $0["ran"] != nil }, "managed HTML ran a script or handler in WebKit: " + probes.json)
        // Positive proof the sandboxed frame really loaded and painted: sample its background in a snapshot.
        guard let rect = inspected?["rect"], case .number(let rx)? = rect["x"], case .number(let ry)? = rect["y"], case .number(let rw)? = rect["width"], case .number(let rh)? = rect["height"] else { throw Failure(description: "managed frame bounds missing") }
        let outer = try CanvasJSON.parse(Data(try await js(runtime, "const r=document.querySelector('iframe').getBoundingClientRect();return JSON.stringify({x:r.x,y:r.y});").utf8))
        guard case .number(let ox)? = outer["x"], case .number(let oy)? = outer["y"] else { throw Failure(description: "preview bounds missing") }
        let image = try await runtime.view.takeSnapshot(configuration: nil)
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { throw Failure(description: "snapshot has no bitmap") }
        let scale = Double(cg.width) / Double(runtime.view.bounds.width)
        let px = Int((ox + rx + rw / 2) * scale), py = Int((oy + ry + rh - 10) * scale)
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(cg, in: CGRect(x: -px, y: -(cg.height - 1 - py), width: cg.width, height: cg.height))
                let final = try await js(runtime, "return JSON.stringify(window.managedProbe);")
        try require(pixel[0] > 200 && pixel[1] < 60 && pixel[2] > 200, "managed frame did not paint its own document (pixel \(pixel) at \(px),\(py) scale \(scale), rect \(rect.json) outer \(outer.json)); the sandboxed srcdoc may have been blocked. Probes: " + final)
        try require(try storage.load(canvasId: "canvas").lastSeq == 3, "managed node was not committed")
        try requireWindowlessCompletion(coordinator)
        coordinator.disable()
        print("PROJECT WK PASS: streamed records durable and rendered before end, partial record refused, bounded project reads, traversal/symlink/secret refusals, preview frame denied, managed HTML script-less; zero windows")
    }
}
