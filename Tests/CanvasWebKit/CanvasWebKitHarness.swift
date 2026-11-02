import AppKit
import WebKit
import Foundation

@main struct CanvasWebKitHarness {
    @MainActor static func main() {
        // Windowless by default; --visible, --consent-ui and --gui-ui (the dedicated GUI Mac only) show real canvas windows.
        let app = NSApplication.shared; app.setActivationPolicy(["--visible", "--consent-ui", "--gui-ui"].contains { CommandLine.arguments.contains($0) } ? .regular : .prohibited)
        Task { @MainActor in
            // The default run (no target flag) also covers streaming, project access and managed HTML.
            do { try await exercise(); if CommandLine.arguments.count == 1 { try await project(); try await adapter(); try await adapterCases(); try await snapshots(); try await attachmentModes(); try await delegates(); try await faults() }; print("CANVAS WEBKIT PASS"); exit(0) }
            catch { fputs("CANVAS WEBKIT FAIL: \(error)\n", stderr); exit(1) }
        }
        app.run()
    }
    struct Failure: Error, CustomStringConvertible { let description: String }
    @MainActor final class AckLossProbe: NSObject, WKScriptMessageHandlerWithReply {
        let bridge: CanvasBridge
        var loseNextAck = false
        init(_ bridge: CanvasBridge) { self.bridge = bridge }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping (Any?, String?) -> Void) {
            bridge.userContentController(controller, didReceive: message) { [self] response, error in
                let method = (message.body as? String).flatMap { try? CanvasJSON.parse(Data($0.utf8)) }?["method"]?.text
                let ack = (response as? String).flatMap { try? CanvasJSON.parse(Data($0.utf8)) }?["firstSeq"]?.integer
                if loseNextAck && method == "append" && ack != nil {
                    loseNextAck = false; replyHandler(nil, "ack-lost")
                } else { replyHandler(response, error) }
            }
        }
    }
    @MainActor static func require(_ condition: Bool, _ message: String) throws { if !condition { throw Failure(description: message) } }
    @MainActor static func requireWindowlessCompletion(_ coordinator: CanvasEngineCoordinator) throws {
        guard let runtime = coordinator.runtime as? CanvasWebView else { throw Failure(description: "missing completed offscreen runtime") }
        // These three synthetic targets may run as a local windowless helper. Check
        // the recovered runtime too, so process-loss reopen cannot silently take focus.
        try require(NSApp.activationPolicy() == .prohibited, "offscreen helper lost prohibited activation policy")
        try require(runtime.view.window == nil && !runtime.isVisible && !NSApp.windows.contains(where: { $0.isVisible }), "offscreen target created a visible or attached window")
        print("WINDOWLESS COMPLETION PASS: " + ProcessInfo.processInfo.operatingSystemVersionString)
    }
    @MainActor static func js(_ runtime: CanvasWebView, _ script: String) async throws -> String {
        let value = try await runtime.view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
        guard let string = value as? String else { throw Failure(description:"non-string JS result") }; return string
    }
    @MainActor static func exercise() async throws {
        if CommandLine.arguments.contains("--feedback") { try await feedback(); return }
        if CommandLine.arguments.contains("--project") { try await project(); return }
        if CommandLine.arguments.contains("--adapter") { try await adapter(); return }
        if CommandLine.arguments.contains("--adapter-cases") { try await adapterCases(); return }
        if CommandLine.arguments.contains("--snapshots") { try await snapshots(); return }
        if CommandLine.arguments.contains("--attachment") { try await attachmentModes(); return }
        if CommandLine.arguments.contains("--delegates") { try await delegates(); return }
        if CommandLine.arguments.contains("--faults") { try await faults(); return }
        if CommandLine.arguments.contains("--f2-hunt") { try await f2Hunt(); return }
        if CommandLine.arguments.contains("--perf") { try await perf(); return }
        if CommandLine.arguments.contains("--long-boot") { try await longBoot(); return }
        if CommandLine.arguments.contains("--reseal-boot") { try await resealBoot(); return }
        if CommandLine.arguments.contains("--idle") { try await idle(); return }
        if CommandLine.arguments.contains("--consent-ui") { try await consentUI(); return }
        if CommandLine.arguments.contains("--gui-ui") { try await guiUI(); return }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-webkit-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try CanvasStorage(root: root, authority: .init(canvasId:"canvas",documentId:"document",sessionId:"session",lease:.init(instanceId:"stopped",generation:"zero")),canRead:{true},canWrite:{true})
        let assets = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/Canvas/production")
        var coordinator: CanvasEngineCoordinator!
        var made = 0
        var lastRuntime: CanvasWebView?
        var ackProbe: AckLossProbe?
        coordinator = CanvasEngineCoordinator(storage: storage, enabled: {true}) { lease in
            made += 1
            let binding = CanvasStorageAuthority(canvasId:"canvas",documentId:"document",sessionId:"session",lease:lease)
            let runtime = try CanvasWebView(binding: binding, storage: storage, resources: assets,
                validate: { try coordinator.check(lease) }, canMutate: { coordinator.state == .ready }, replaying: { if coordinator.state == .loading { try coordinator.replaying(lease) } },
                processLoss: { coordinator.processLost(lease) })
            if CommandLine.arguments.contains("--restore-ack") || CommandLine.arguments.contains("--history") {
                let probe = AckLossProbe(runtime.bridge); ackProbe = probe
                runtime.view.configuration.userContentController.removeScriptMessageHandler(forName: "canvas", contentWorld: .page)
                runtime.view.configuration.userContentController.addScriptMessageHandler(probe, contentWorld: .page, name: "canvas")
            }
            runtime.view.configuration.userContentController.addUserScript(WKUserScript(source: "window.canvasDiagnostics=[];window.addEventListener('message',e=>window.canvasDiagnostics.push({origin:e.origin,channel:e.data?.channel,kind:e.data?.kind,reply:e.data?.reply}));window.addEventListener('error',e=>window.canvasDiagnostics.push({error:e.message}));", injectionTime: .atDocumentStart, forMainFrameOnly: true))
            let probe = CanvasJSON.object([("transportVersion",.number(1)),("canvasId",.string("canvas")),("lease",try CanvasJSON.parse(JSONEncoder().encode(lease))),("method",.string("load")),("payload",.null)]).json
            let probeScript = "if(window!==top && location.pathname==='/preview.html'){const h=window.webkit?.messageHandlers?.canvas;if(h){h.postMessage(" + CanvasJSON.string(probe).json + ").then(reply=>parent.postMessage({channel:'test-bridge-refusal',reply},'*'));}else{parent.postMessage({channel:'test-bridge-refusal',reply:'absent'},'*');}}"
            runtime.view.configuration.userContentController.addUserScript(WKUserScript(source: probeScript, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
            // Test-only data channel drives the opaque frame's actual controls without
            // granting it native storage access or changing the shipped preview code.
            runtime.view.configuration.userContentController.addUserScript(WKUserScript(source: """
            if(window!==top)window.addEventListener('message',e=>{if(e.source!==parent||e.data?.channel!=='task5-test-input')return;const input=document.querySelector('[data-node-id="'+e.data.nodeId+'"]');if(e.data.composition)input.dispatchEvent(new CompositionEvent('compositionstart'));if(e.data.arm){window.r4Trace=[];const listener=event=>{if(event.data?.kind!=='revision'||event.data?.channel!=='canvas-preview-1')return;window.removeEventListener('message',listener);input.dispatchEvent(new CompositionEvent('compositionend'));queueMicrotask(()=>{window.r4Trace.push(input.value);input.value='new local input after IME';input.dispatchEvent(new Event('input'));window.r4Trace.push(input.value);});};window.addEventListener('message',listener);}if(e.data.value!==undefined){input.value=e.data.value;input.dispatchEvent(new Event('input'));}parent.postMessage({channel:'task5-test-input-result',request:e.data.request,value:input.value,trace:window.r4Trace},'*');});
            """, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
            lastRuntime = runtime
            return runtime
        }
        coordinator.start(); await coordinator.waitForBoot()
        if coordinator.state != .ready, let lastRuntime {
            let diagnostics = try? await js(lastRuntime, "let info;try{info=window.flightdeckCanvas.inspect()}catch(e){info=String(e)};return JSON.stringify({messages:window.canvasDiagnostics,status:document.querySelector('#status')?.textContent,frame:document.querySelector('iframe')?.src,engine:info});")
            print("BOOT DIAGNOSTICS: " + (diagnostics ?? "unavailable"))
        }
        try require(coordinator.state == .ready,"offscreen replay never became ready: \(coordinator.failure ?? "none")")
        guard let runtime = coordinator.runtime as? CanvasWebView else { throw Failure(description:"missing WebKit") }
        try require(runtime.view.window == nil, "offscreen boot created a window")
        if CommandLine.arguments.contains("--composition-race") {
            try await compositionRace(coordinator, runtime, storage)
            try requireWindowlessCompletion(coordinator)
            coordinator.disable(); return
        }
        if CommandLine.arguments.contains("--restore-ack") {
            try await ambiguousRestoreAcks(coordinator, runtime, storage, ackProbe!)
            try requireWindowlessCompletion(coordinator)
            coordinator.disable(); return
        }
        if CommandLine.arguments.contains("--history") {
            try await history(coordinator, runtime, storage, ackProbe!)
            try requireWindowlessCompletion(coordinator)
            coordinator.disable(); return
        }
        let resources = try await js(runtime, "return await window.flightdeckCanvas.kitResourceStatus();")
        let resourceStatus = try CanvasJSON.parse(Data(resources.utf8))
        try require(resourceStatus["count"]?.integer == 7, "exact kit byte hook failed: " + resources)
        let refusal = try await js(runtime, "return JSON.stringify(window.canvasDiagnostics.filter(e=>e.channel==='test-bridge-refusal'));" )
        try require(refusal.contains("bridge_authority") || refusal.contains("absent"), "preview frame reached native storage: " + refusal)
        let info = try CanvasJSON.parse(Data(try await js(runtime,"return window.flightdeckCanvas.inspect();").utf8))
        guard let revision = info["state"]?["revision"]?.text else { throw Failure(description:"missing revision") }
        let command = CanvasJSON.object([("eventId",.string("event-1")),("actorId",.string("producer")),("scopeId",.string("root")),("branchId",.string("main")),("baseRevision",.string(revision)),("transactionId",.string("tx-1")),("operations",.array([.object([("op",.string("insert")),("parentId",.string("root")),("beforeId",.null),("node",.object([("id",.string("literal")),("type",.string("text")),("props",.object([("text",.string("$& <script>literal</script>"))])),("children",.array([]))]))])]))])
        let ack = try CanvasJSON.parse(Data(try await coordinator.apply(command.json).utf8))
        try require(ack["lastSeq"]?.integer == 1,"no durable acknowledgment")
        try require(try storage.load(canvasId:"canvas").lastSeq == 1,"ack preceded commit")
        // Fixed preview is opaque. Neither handler access nor shell DOM access is granted.
        let isolated = try await js(runtime,"const f=document.querySelector('iframe'); try { void f.contentWindow.document.body; return 'unsafe'; } catch { return 'isolated'; }")
        try require(isolated == "isolated","preview can access privileged shell origin")
        coordinator.open(); coordinator.closeView(); coordinator.open(); coordinator.closeView()
        try require(made == 1,"view reopening registered another writer")
        let restoreCommand = try await checkpoints(coordinator, runtime, storage)
        let checkpointSequence = try storage.load(canvasId:"canvas").lastSeq
        let old = coordinator.lease!
        // WebKit's intentional _killWebContentProcess suppresses the crash delegate callback.
        // Resolve this view's own process, then kill exactly that PID to exercise real loss.
        let selector = NSSelectorFromString("_webProcessIdentifier")
        try require(runtime.view.responds(to:selector),"WebKit process identifier unavailable")
        let pid = (runtime.view.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value ?? 0
        try require(pid > 0 && pid != getpid(), "invalid owned WebContent PID")
        try require(kill(pid, SIGKILL) == 0, "could not terminate owned WebContent process")
        for _ in 0..<200 {
            if coordinator.lease != old && coordinator.state == .ready { break }
            try await Task.sleep(nanoseconds:100_000_000)
        }
        try require(coordinator.lease != old && coordinator.state == .ready,"process termination did not revoke and replay: \(coordinator.failure ?? coordinator.state.rawValue)")
        let oldProbe = CanvasJSON.object([("transportVersion",.number(1)),("canvasId",.string("canvas")),("lease",try CanvasJSON.parse(JSONEncoder().encode(old))),("method",.string("load")),("payload",.null)]).json
        do { _ = try runtime.bridge.request(oldProbe); throw Failure(description:"old WebKit callback accepted") }
        catch is CanvasControlError { }
        let retry = try CanvasJSON.parse(Data(try await coordinator.apply(command.json).utf8))
        if case .bool(true)? = retry["duplicate"] {} else { throw Failure(description:"retry after process loss not deduplicated") }
        try require(try storage.load(canvasId:"canvas").lastSeq == checkpointSequence,"retry appended twice")
        let restoreRetry = try CanvasJSON.parse(Data(try await coordinator.apply(restoreCommand).utf8))
        if case .bool(true)? = restoreRetry["duplicate"] {} else { throw Failure(description:"checkpoint restore original intent was not recovered") }
        try require(try storage.load(canvasId:"canvas").lastSeq == checkpointSequence,"restore retry appended twice")
        coordinator.disable()
        try require(try storage.load(canvasId:"canvas").lastSeq == checkpointSequence,"disabled history unreadable")
        print("WebKit: offscreen ready; opaque preview; checkpoint/preview/restore through coordinator; exact bytes exported; real process termination/replay; original-intent duplicate retry; disabled read")
    }
    @MainActor static func history(_ coordinator: CanvasEngineCoordinator, _ runtime: CanvasWebView, _ storage: CanvasStorage, _ probe: AckLossProbe) async throws {
        func apply(_ script: String) async throws -> CanvasJSON {
            let command = try await js(runtime, script)
            let reply = try CanvasJSON.parse(Data(try await coordinator.apply(command).utf8))
            if let refusal = reply["refusal"] { throw Failure(description: refusal.json) }
            return reply
        }
        _ = try await apply("const e=JSON.parse(window.flightdeckCanvas.inspect());return JSON.stringify({eventId:'seed-history',actorId:'test',scopeId:'root',branchId:e.state.branchId,baseRevision:e.state.revision,transactionId:'seed',operations:[{op:'insert',parentId:'root',beforeId:null,node:{id:'side',type:'VStack',props:{},children:[]}},{op:'insert',parentId:'side',beforeId:null,node:{id:'field',type:'TextField',props:{value:'C1'},children:[]}},{op:'insert',parentId:'root',beforeId:null,node:{id:'sibling',type:'text',props:{text:'original'},children:[]}}]});")
        _ = try await apply("const e=JSON.parse(window.flightdeckCanvas.inspect());return JSON.stringify({kind:'checkpoint.create',eventId:'cp1',actorId:'test',checkpointId:'C1',scopeId:'root',expectedRevision:e.state.revision,label:'C1',parentCheckpointId:null,capture:null});")
        _ = try await apply("const e=JSON.parse(window.flightdeckCanvas.inspect());return JSON.stringify({eventId:'wide',actorId:'test',scopeId:'root',branchId:e.state.branchId,baseRevision:e.state.revision,transactionId:'wide',operations:[{op:'setProps',nodeId:'field',set:{value:'C2'},unset:[]},{op:'text',nodeId:'sibling',text:'retained sibling'}]});")
        _ = try await apply("const e=JSON.parse(window.flightdeckCanvas.inspect());return JSON.stringify({kind:'checkpoint.create',eventId:'cp2',actorId:'test',checkpointId:'C2',scopeId:'root',expectedRevision:e.state.revision,label:'C2',parentCheckpointId:null,capture:null});")
        let before = try storage.load(canvasId:"canvas").lastSeq
        let restore = try await js(runtime, "const e=JSON.parse(window.flightdeckCanvas.inspect());const request={eventId:'back-history',actorId:'test',scopeId:'side',direction:'back',targetId:null,expectedRevision:e.state.revision,statePolicy:'preserve-compatible',insertion:null};const reply=JSON.parse(await window.flightdeckCanvas.apply(JSON.stringify({kind:'history.preview',request})));if(reply.refusal)throw Error(JSON.stringify(reply));return JSON.stringify({kind:'history.apply',request,planHash:reply.plan.planHash});")
        try require(try storage.load(canvasId:"canvas").lastSeq == before, "history preview committed")
        probe.loseNextAck = true
        do { _ = try await coordinator.apply(restore); throw Failure(description:"history ack loss did not refuse") }
        catch let error as CanvasControlError { try require(error.message.contains("ack-lost"), "unexpected history refusal") }
        try require(try storage.load(canvasId:"canvas").lastSeq == before + 1, "history not durable before lost ack")
        let retry = try CanvasJSON.parse(Data(try await coordinator.apply(restore).utf8))
        if case .bool(true)? = retry["duplicate"] {} else { throw Failure(description:"history original retry not deduplicated") }
        try require(try await js(runtime,"const e=JSON.parse(window.flightdeckCanvas.inspect());return e.state.nodes.field.props.value+'|'+e.state.nodes.sibling.props.text;") == "C1|retained sibling", "scoped history reverted sibling")
        // Drive the persistent trusted-shell controls, with the same native bridge as CLI.
        _ = try await js(runtime,"const scope=document.querySelector('#history select');scope.value='side';scope.dispatchEvent(new Event('change'));document.querySelectorAll('#history button').forEach(b=>{if(b.textContent==='Forward')b.click()});return 'clicked';")
        for _ in 0..<100 {
            if try await js(runtime,"return String([...document.querySelectorAll('#history button')].some(b=>b.textContent==='Apply comparison'&&!b.disabled));") == "true" { break }
            try await Task.sleep(nanoseconds:50_000_000)
        }
        try require(try storage.load(canvasId:"canvas").lastSeq == before + 1,"UI comparison committed before Apply")
        _ = try await js(runtime,"const b=[...document.querySelectorAll('#history button')].find(b=>b.textContent==='Apply comparison');if(b.disabled)throw Error(document.querySelector('#history [role=status]').textContent);b.click();return 'clicked';")
        for _ in 0..<100 {
            if try storage.load(canvasId:"canvas").lastSeq == before + 2 { break }
            try await Task.sleep(nanoseconds:50_000_000)
        }
        try require(try storage.load(canvasId:"canvas").lastSeq == before + 2,"UI Apply did not commit")
        try require(try await js(runtime,"return JSON.parse(window.flightdeckCanvas.inspect()).state.nodes.field.props.value;") == "C2", "UI forward did not reach C2")
        let old = coordinator.lease!
        let pid = (runtime.view.value(forKey:"_webProcessIdentifier") as? NSNumber)?.int32Value ?? 0
        try require(pid > 0 && pid != getpid(),"invalid owned WebContent PID")
        try require(kill(pid,SIGKILL) == 0,"owned history WebContent termination failed")
        for _ in 0..<200 {
            if coordinator.lease != old && coordinator.state == .ready { break }
            try await Task.sleep(nanoseconds:100_000_000)
        }
        try require(coordinator.lease != old && coordinator.state == .ready,"history recovery failed")
        let duplicate = try CanvasJSON.parse(Data(try await coordinator.apply(restore).utf8))
        if case .bool(true)? = duplicate["duplicate"] {} else { throw Failure(description:"history retry after actual process loss not deduplicated") }
        try require(try storage.load(canvasId:"canvas").lastSeq == before + 2,"recovered retry appended")
        guard let recovered = coordinator.runtime as? CanvasWebView else { throw Failure(description:"missing recovered history runtime") }
        try require(try await js(recovered,"const e=JSON.parse(window.flightdeckCanvas.inspect());const h=JSON.parse(await window.flightdeckCanvas.apply(JSON.stringify({kind:'history.list',scopeId:'side'})));return e.state.nodes.field.props.value+'|'+h.branches.find(b=>b.id==='main').tipRevision+'|'+h.forward.length;").hasPrefix("C2|"),"recovered history head differs")
        print("HISTORY PASS: native opaque preview/apply; lost ack/original retry; persistent UI forward/Apply; scoped sibling; retained tips; actual WebContent crash/recovery; no extra append")
    }
    @MainActor static func compositionRace(_ coordinator: CanvasEngineCoordinator, _ runtime: CanvasWebView, _ storage: CanvasStorage) async throws {
        func input(_ extra: String = "") async throws -> CanvasJSON {
            let result = try await js(runtime, """
            return await new Promise((resolve,reject)=>{const request=crypto.randomUUID(),f=document.querySelector('iframe');const listener=e=>{if(e.source===f.contentWindow&&e.data?.channel==='task5-test-input-result'&&e.data.request===request){window.removeEventListener('message',listener);clearTimeout(timer);resolve(JSON.stringify(e.data));}};const timer=setTimeout(()=>reject(Error('input timeout')),3000);window.addEventListener('message',listener);f.contentWindow.postMessage({channel:'task5-test-input',request,nodeId:'search',\(extra)},'*');});
            """)
            return try CanvasJSON.parse(Data(result.utf8))
        }
        let seed = try await js(runtime, "const e=JSON.parse(window.flightdeckCanvas.inspect());return JSON.stringify({eventId:'seed',actorId:'test',scopeId:'root',branchId:e.state.branchId,baseRevision:e.state.revision,transactionId:'seed',operations:[{op:'insert',parentId:'root',beforeId:null,node:{id:'search',type:'TextField',props:{value:'initial'},children:[]}}]});")
        _ = try await coordinator.apply(seed)
        _ = try await input("value:'composing',composition:true")
        var command = ""
        for value in ["first committed", "latest committed"] {
            command = try await js(runtime, "const e=JSON.parse(window.flightdeckCanvas.inspect());return JSON.stringify({eventId:'\(value)',actorId:'test',scopeId:'root',branchId:e.state.branchId,baseRevision:e.state.revision,transactionId:'edit',operations:[{op:'setProps',nodeId:'search',set:{value:'\(value)'},unset:[]}]});")
            let reply = try CanvasJSON.parse(Data(try await coordinator.apply(command).utf8))
            try require(reply["rendered"]?["deferred"]?.json == "true", "composition did not defer")
        }
        _ = try await input("arm:true")
        let retry = try CanvasJSON.parse(Data(try await coordinator.apply(command).utf8))
        let after = try await input()
        try require(after["trace"]?.json == "[\"latest committed\",\"new local input after IME\"]", "race interleaving not reached: " + after.json)
        try require(retry["duplicate"]?.json == "true", "retry not duplicate")
        try require(retry["rendered"]?["resets"]?.json == "[]", "stale catch-up repeated resets: " + retry.json)
        try require(after["value"]?.text == "new local input after IME", "stale batch lost newer input")
        try require(try storage.load(canvasId:"canvas").lastSeq == 3, "duplicate appended")
        print("COMPOSITION RACE PASS: revision reply / IME drain / local input / stale batch; no resets or append")
    }
    @MainActor static func ambiguousRestoreAcks(_ coordinator: CanvasEngineCoordinator, _ runtime: CanvasWebView, _ storage: CanvasStorage, _ probe: AckLossProbe) async throws {
        func input(_ id: String, _ value: String? = nil) async throws -> String {
            let valueJSON = value.map { CanvasJSON.string($0).json } ?? "undefined"
            return try await js(runtime, """
            return await new Promise((resolve,reject)=>{const request=crypto.randomUUID(),f=document.querySelector('iframe');const listener=e=>{if(e.source===f.contentWindow&&e.data?.channel==='task5-test-input-result'&&e.data.request===request){window.removeEventListener('message',listener);clearTimeout(timer);resolve(e.data.value);}};const timer=setTimeout(()=>{window.removeEventListener('message',listener);reject(Error('input probe timeout'));},3000);window.addEventListener('message',listener);f.contentWindow.postMessage({channel:'task5-test-input',request,nodeId:\(CanvasJSON.string(id).json),value:\(valueJSON)},'*');});
            """)
        }
        var failures: [String] = []
        for (index, policy) in ["preserve-compatible", "restore-captured"].enumerated() {
            do {
                let side = "ack-side-\(index)", field = "ack-field-\(index)", cp = "ack-cp-\(index)"
                let ids = "const side='\(side)',field='\(field)',cp='\(cp)';"
                let seed = try await js(runtime, ids + "const e=JSON.parse(window.flightdeckCanvas.inspect());return JSON.stringify({eventId:'seed-'+field,actorId:'test',scopeId:'root',branchId:e.state.branchId,baseRevision:e.state.revision,transactionId:'seed',operations:[{op:'insert',parentId:'root',beforeId:null,node:{id:side,type:'VStack',props:{},children:[]}},{op:'insert',parentId:side,beforeId:null,node:{id:field,type:'TextField',props:{value:'C1 default',captureValue:\(policy == "restore-captured" ? "true" : "false")},children:[]}}]});")
                _ = try await coordinator.apply(seed)
                if policy == "restore-captured" { _ = try await input(field, "captured C1") }
                let capture = try await js(runtime, ids + "const e=JSON.parse(window.flightdeckCanvas.inspect());return JSON.stringify({kind:'checkpoint.create',eventId:'cp-'+field,actorId:'test',checkpointId:cp,scopeId:side,expectedRevision:e.state.revision,label:cp,parentCheckpointId:null,capture:\(policy == "restore-captured" ? "'supported'" : "null")});")
                _ = try await coordinator.apply(capture)
                func edit(_ suffix: String, _ value: String) async throws {
                    let command = try await js(runtime, ids + "const e=JSON.parse(window.flightdeckCanvas.inspect());return JSON.stringify({eventId:'\(suffix)-'+field,actorId:'test',scopeId:side,branchId:e.state.branchId,baseRevision:e.state.revision,transactionId:'edit',operations:[{op:'setProps',nodeId:field,set:{value:\(CanvasJSON.string(value).json)},unset:[]}]});")
                    _ = try await coordinator.apply(command)
                }
                try await edit("C2", "C2 default"); _ = try await input(field, "unsent current")
                let restore = try await js(runtime, ids + "const scope=JSON.parse(await window.flightdeckCanvas.apply(JSON.stringify({kind:'scope.inspect',scopeId:side})));const request={eventId:'restore-'+field,actorId:'test',checkpointId:cp,scopeId:side,expectedRevision:scope.revision,expectedScopeHash:scope.scopeHash,statePolicy:'\(policy)',insertion:null};const preview=JSON.parse(await window.flightdeckCanvas.apply(JSON.stringify({kind:'restore.preview',request})));return JSON.stringify({kind:'restore.apply',request,planHash:preview.plan.planHash});")
                let before = try storage.load(canvasId:"canvas").lastSeq
                probe.loseNextAck = true
                do { _ = try await coordinator.apply(restore); throw Failure(description:"lost ack did not refuse") }
                catch let error as CanvasControlError { try require(error.message.contains("ack-lost"), "unexpected refusal: \(error)") }
                try require(try storage.load(canvasId:"canvas").lastSeq == before + 1, "restore was not durably committed before ack loss")
                try require(try await input(field) == "unsent current", "ack loss mutated private preview")
                let retry = try CanvasJSON.parse(Data(try await coordinator.apply(restore).utf8))
                if case .bool(true)? = retry["duplicate"] {} else { throw Failure(description:"retry not deduplicated") }
                try require(try await input(field) == (policy == "restore-captured" ? "captured C1" : "unsent current"), "\(policy) catch-up discarded committed state policy")
                _ = try await input(field, "newer typing"); _ = try await coordinator.apply(restore)
                try require(try await input(field) == "newer typing", "already-rendered duplicate replayed historical values")
                try await edit("later", "later authored"); _ = try await input(field, "latest typing"); _ = try await coordinator.apply(restore)
                try require(try await input(field) == "latest typing", "old retry after later edit changed current typing")
                try require(try storage.load(canvasId:"canvas").lastSeq == before + 2, "duplicate appended another event")
                print("RESTORE ACK PASS: \(policy); surviving preview catch-up, rendered retry and later-edit retry")
            } catch { failures.append("\(policy): \(error)") }
        }
        try require(failures.isEmpty, failures.joined(separator:"\n"))
    }
    @MainActor static func checkpoints(_ coordinator: CanvasEngineCoordinator, _ runtime: CanvasWebView, _ storage: CanvasStorage) async throws -> String {
        func apply(_ script: String) async throws -> CanvasJSON {
            let command = try await js(runtime, script)
            let reply = try CanvasJSON.parse(Data(try await coordinator.apply(command).utf8))
            try require(reply["refusal"] == nil, "Task5 route refused: " + reply.json)
            return reply
        }
        _ = try await apply("""
        const e=JSON.parse(window.flightdeckCanvas.inspect());return JSON.stringify({eventId:'seed',actorId:'test',scopeId:'root',branchId:e.state.branchId,baseRevision:e.state.revision,transactionId:'seed',operations:[
        {op:'insert',parentId:'root',beforeId:null,node:{id:'sidebar',type:'VStack',props:{width:160},children:[]}},
        {op:'insert',parentId:'sidebar',beforeId:null,node:{id:'search',type:'TextField',props:{captureValue:true,defaultValue:'captured native'},children:[]}}]});
        """)
        _ = try await apply("""
        const e=JSON.parse(window.flightdeckCanvas.inspect());return JSON.stringify({kind:'checkpoint.create',eventId:'cp1',actorId:'test',checkpointId:'C1',scopeId:'root',expectedRevision:e.state.revision,label:'Document C1',parentCheckpointId:null,capture:'supported'});
        """)
        _ = try await apply("""
        const e=JSON.parse(window.flightdeckCanvas.inspect());return JSON.stringify({eventId:'C2-edit',actorId:'test',scopeId:'root',branchId:e.state.branchId,baseRevision:e.state.revision,transactionId:'C2-edit',operations:[{op:'setProps',nodeId:'sidebar',set:{width:320},unset:[]},{op:'setProps',nodeId:'search',set:{placeholder:'C2'},unset:[]},{op:'text',nodeId:'literal',text:'Main C2'}]});
        """)
        _ = try await apply("""
        const e=JSON.parse(window.flightdeckCanvas.inspect());return JSON.stringify({kind:'checkpoint.create',eventId:'cp2',actorId:'test',checkpointId:'C2',scopeId:'root',expectedRevision:e.state.revision,label:'Document C2',parentCheckpointId:null,capture:null});
        """)
        let scope = try await apply("return JSON.stringify({kind:'scope.inspect',scopeId:'sidebar'});")
        guard let revision = scope["revision"]?.text, let scopeHash = scope["scopeHash"]?.text else { throw Failure(description:"scope inspection missing clocks") }
        let request = "{eventId:'restore-c1',actorId:'test',checkpointId:'C1',scopeId:'sidebar',expectedRevision:" + CanvasJSON.string(revision).json + ",expectedScopeHash:" + CanvasJSON.string(scopeHash).json + ",statePolicy:'restore-captured',insertion:null}"
        let beforePreview = try storage.load(canvasId:"canvas").lastSeq
        let preview = try await apply("return JSON.stringify({kind:'restore.preview',request:" + request + "});")
        try require(try storage.load(canvasId:"canvas").lastSeq == beforePreview, "preview wrote history")
        guard let planHash = preview["plan"]?["planHash"]?.text else { throw Failure(description:"missing explicit restore preview") }
        let restore = try await js(runtime, "return JSON.stringify({kind:'restore.apply',request:" + request + ",planHash:" + CanvasJSON.string(planHash).json + "});")
        let ack = try CanvasJSON.parse(Data(try await coordinator.apply(restore).utf8))
        try require(ack["lastSeq"]?.integer == beforePreview + 1, "restore did not append exactly one event: " + ack.json)
        let inspect = try CanvasJSON.parse(Data(try await js(runtime,"return window.flightdeckCanvas.inspect();").utf8))
        try require(inspect["state"]?["nodes"]?["sidebar"]?["props"]?["width"]?.integer == 160, "restore lost selected subtree")
        try require(inspect["state"]?["nodes"]?["literal"]?["props"]?["text"]?.text == "Main C2", "restore reverted current sibling")
        let exported = try storage.export(canvasId:"canvas")
        let exportedJSON = try CanvasJSON.parse(exported)
        let exportedText = String(decoding: exported, as: UTF8.self)
        try require(exportedText.contains("blobs"), "checkpoint export omitted referenced bytes")
        let resources = try CanvasJSON.parse(Data(try await js(runtime,"return await window.flightdeckCanvas.kitResourceStatus();").utf8))
        guard case .array(let pins)? = resources["manifest"]?["resources"] else { throw Failure(description:"missing kit resources") }
        for pin in pins {
            guard let hash = pin["blobHash"]?.text, let file = pin["file"]?.text else { throw Failure(description:"missing raw resource address") }
            let retained = try storage.getBlob(hash, canvasId:"canvas")
            let shipped = try Data(contentsOf: URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/Canvas/production/" + file))
            let exportedBytes = exportedJSON["blobs"]?[hash]?.text.flatMap { Data(base64Encoded: $0) }
            try require(retained == shipped && exportedBytes == retained, "exact resource bytes missing from native store/export: " + file)
            try require(pin["resource"]?["hash"]?.text != hash, "semantic dependency fingerprint was used as the raw byte address")
        }
        let refs = try await js(runtime,"const info=JSON.parse(await window.flightdeckCanvas.apply(JSON.stringify({kind:'checkpoint.inspect',checkpointId:'C1'}))); const c=info.checkpoint; return JSON.stringify([...Object.values(c.nodes).map(n=>n.blobHash),c.manifestBlobHash,c.dependencyBlobHash,c.interactionBlobHash].filter(Boolean));")
        guard case .array(let addresses) = try CanvasJSON.parse(Data(refs.utf8)) else { throw Failure(description:"missing TS checkpoint addresses") }
        for address in addresses {
            guard let hash = address.text else { throw Failure(description:"non-string checkpoint blob address") }
            let retained = try storage.getBlob(hash, canvasId:"canvas")
            let exportedBytes = exportedJSON["blobs"]?[hash]?.text.flatMap { Data(base64Encoded: $0) }
            try require(CanvasBlobStore.hash(retained) == hash && exportedBytes == retained, "transitive checkpoint blob missing/corrupt in native export")
        }
        print("Task5 native round-trip: 7 exact kit resources + \(addresses.count) checkpoint/Merkle/dependency/interaction blobs verified against exported bytes")
        return restore
    }
}

/// The harness's storage seals snapshots the way the app does, so the WebKit cases run the recovery the product runs (a snapshot is a
/// starting state only when sealed). `FD_SEAL=0` runs the same cases without a sealer, which is the unsealed full replay an existing
/// canvas does until its next snapshot: the long-boot case prints both numbers by running twice.
func webKitSealer(_ base: URL) -> CanvasSnapshotSealer? {
    ProcessInfo.processInfo.environment["FD_SEAL"] == "0" ? nil : CanvasSnapshotSealer(keyURL: base.appendingPathComponent(".snapshot-seal-key"))
}
