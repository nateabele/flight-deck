import AppKit
import WebKit
import Foundation

extension CanvasWebKitHarness {
    // Local-safe target: activation prohibited by main(), no show/open/window calls,
    // no global event posting, no live channel, and windowless assertions throughout.
    @MainActor static func feedback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-feedback-wk-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let origin = CanvasStorageAuthority(canvasId: "canvas", documentId: "document", sessionId: "session", lease: .init(instanceId: "stopped", generation: "0"))
        let storage = try CanvasStorage(root: root, authority: origin, canRead: { true }, canWrite: { true })
        let channel = CanvasDeliveryChecks.Channel(), worker = CanvasDelivery(channel: channel, enabled: { true })
        storage.validateDeliveryIntent = { worker.authority.validate($0, token: $1, binding: $2) }
        var coordinator: CanvasEngineCoordinator!
        let resources = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/Canvas/production")
        coordinator = CanvasEngineCoordinator(storage: storage, enabled: { true }) { lease in
            let binding = CanvasStorageAuthority(canvasId: "canvas", documentId: "document", sessionId: "session", lease: lease)
            let runtime = try CanvasWebView(binding: binding, storage: storage, resources: resources, validate: { try coordinator.check(lease) }, canMutate: { coordinator.state == .ready }, replaying: { if coordinator.state == .loading { try coordinator.replaying(lease) } }, processLoss: { coordinator.processLost(lease) })
            runtime.bridge.deliveryIntent = { try await worker.intent($0, binding: binding, storage: storage) }
            runtime.bridge.didAppend = { request in worker.authority.consume(request.deliveryIntents); Task { await worker.drain(storage: storage, binding: binding) } }
            // Test-only child input manipulates DOM events/data, never native authority.
            runtime.view.configuration.userContentController.addUserScript(WKUserScript(source: """
            if(window!==top){let nonce;window.addEventListener('message',e=>{if(e.source!==parent)return;
            if(e.data?.channel==='canvas-preview-1'&&e.data.kind==='connect')nonce=e.data.nonce;
            if(e.data?.channel!=='feedback-test')return;
            const el=document.querySelector('[data-node-id=field]');
            if(e.data.kind==='pick')el.click();
            if(e.data.kind==='forge'){parent.postMessage({channel:'canvas-preview-1',nonce,kind:'send-comments',isTrusted:true},'*');}
            });}else{window.feedbackMessageTrust=[];window.feedbackClickTrust=[];window.addEventListener('message',e=>{if(e.data?.kind==='send-comments')window.feedbackMessageTrust.push(e.isTrusted)});document.addEventListener('click',e=>{if(e.target.textContent==='Send comments')window.feedbackClickTrust.push(e.isTrusted)},true);}
            """, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
            return runtime
        }
        coordinator.start(); await coordinator.waitForBoot()
        try require(coordinator.state == .ready, "feedback engine failed: " + (coordinator.failure ?? "unknown"))
        guard let runtime = coordinator.runtime as? CanvasWebView else { throw Failure(description: "missing runtime") }
        try requireWindowlessCompletion(coordinator)
        let seed = try await js(runtime, "const e=JSON.parse(window.flightdeckCanvas.inspect());return JSON.stringify({eventId:'seed',actorId:'test',scopeId:'root',branchId:e.state.branchId,baseRevision:e.state.revision,transactionId:'seed',operations:[{op:'insert',parentId:'root',beforeId:null,node:{id:'field',type:'TextField',props:{placeholder:'Public label'},children:[]}}]});")
        _ = try await coordinator.apply(seed)
        let revision = try await js(runtime, "return JSON.parse(window.flightdeckCanvas.inspect()).state.revision;")
        _ = try await js(runtime, "[...document.querySelectorAll('#annotations button')].find(b=>b.textContent==='Comment mode').click();return 'mode';")
        try await Task.sleep(nanoseconds: 100_000_000)
        _ = try await js(runtime, "document.querySelector('iframe').contentWindow.postMessage({channel:'feedback-test',kind:'pick'},'*');return 'pick';")
        try await Task.sleep(nanoseconds: 100_000_000)
        _ = try await js(runtime, "document.querySelector('#annotations textarea').value='Actual WK comment';[...document.querySelectorAll('#annotations button')].find(b=>b.textContent==='Add comment').click();return 'comment';")
        for _ in 0..<100 { if try storage.load(canvasId: "canvas").lastSeq == 2 { break }; try await Task.sleep(nanoseconds: 50_000_000) }
        try require(try storage.load(canvasId: "canvas").lastSeq == 2, "actual WK comment not committed")
        try require(try await js(runtime, "return JSON.parse(window.flightdeckCanvas.inspect()).annotations[0].subjectRevision;") == revision, "WK anchor revision differs")
        _ = try await js(runtime, "[...document.querySelectorAll('#annotations button')].find(b=>b.textContent==='Send comments').click();document.querySelector('iframe').contentWindow.postMessage({channel:'feedback-test',kind:'forge'},'*');return 'synthetic';")
        try await Task.sleep(nanoseconds: 100_000_000)
        try require(try await js(runtime, "return JSON.stringify(window.feedbackMessageTrust);") == "[true]", "probe must exercise a trusted MessageEvent from programmatic child postMessage")
        try require(channel.calls.isEmpty && (try storage.load(canvasId: "canvas").lastSeq) == 2, "synthetic message/button minted authority")
        // Deliver native events straight to THIS offscreen WK view only. No event tap,
        // screen focus, NSWindow, app activation or production test-bypass flags.
        let rect = try CanvasJSON.parse(Data(try await js(runtime, "const b=[...document.querySelectorAll('#annotations button')].find(b=>b.textContent==='Send comments');b.scrollIntoView();const r=b.getBoundingClientRect();return JSON.stringify({x:r.x+r.width/2,y:r.y+r.height/2});").utf8))
        guard case .number(let x)? = rect["x"], case .number(let y)? = rect["y"] else { throw Failure(description: "button bounds missing") }
        let point = NSPoint(x: x, y: runtime.view.bounds.height - y)
        guard let target = runtime.view.hitTest(point) else { throw Failure(description: "offscreen WK hit-test unavailable") }
        print("WK NATIVE INPUT TARGET: " + String(describing: type(of: target)))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else { throw Failure(description: "native input construction") }
            if type == .leftMouseDown { target.mouseDown(with: event) } else { target.mouseUp(with: event) }
        }
        for _ in 0..<100 { if !channel.calls.isEmpty { break }; try await Task.sleep(nanoseconds: 50_000_000) }
        let diagnostics = try await js(runtime, "return JSON.stringify({status:document.querySelector('#annotations [role=status]').textContent,info:JSON.parse(window.flightdeckCanvas.inspect())});")
        try require(channel.calls.count == 1, "native WK button did not send: " + diagnostics)
        try require(try await js(runtime, "return JSON.stringify(window.feedbackClickTrust);") == "[false,true]", "send must require the native trusted button activation")
        let descriptor = channel.calls[0].0
        try require(try storage.deliveryStatus(descriptor.messageId, canvasId: "canvas") == "delivered", "WK channel acceptance receipt missing")
        try require(try storage.load(canvasId: "canvas").lastSeq == 3, "WK effect was not committed atomically")
        try require(String(decoding: channel.calls[0].2, as: UTF8.self).contains("Actual WK comment"), "WK context lost comment")
        let old = coordinator.lease!, pid = (runtime.view.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value ?? 0
        try require(pid > 0 && pid != getpid(), "owned WebContent PID missing"); try require(kill(pid, SIGKILL) == 0, "owned WebContent kill failed")
        for _ in 0..<200 { if coordinator.lease != old && coordinator.state == .ready { break }; try await Task.sleep(nanoseconds: 50_000_000) }
        try require(coordinator.state == .ready && coordinator.lease != old, "WK feedback recovery failed")
        try require(channel.calls.count == 1, "WK replay duplicated native send")
        try requireWindowlessCompletion(coordinator)
        coordinator.disable()
        print("FEEDBACK WK PASS: comment, synthetic authority refusal, native shell click, durable outbox/fake inbox, acceptance receipt, actual process-loss replay; zero windows")
    }
}
