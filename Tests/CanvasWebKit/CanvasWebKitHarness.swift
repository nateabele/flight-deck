import AppKit
import WebKit
import Foundation

@main struct CanvasWebKitHarness {
    @MainActor static func main() {
        let app = NSApplication.shared; app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            do { try await exercise(); print("CANVAS WEBKIT PASS"); exit(0) }
            catch { fputs("CANVAS WEBKIT FAIL: \(error)\n", stderr); exit(1) }
        }
        app.run()
    }
    struct Failure: Error, CustomStringConvertible { let description: String }
    @MainActor static func require(_ condition: Bool, _ message: String) throws { if !condition { throw Failure(description: message) } }
    @MainActor static func js(_ runtime: CanvasWebView, _ script: String) async throws -> String {
        let value = try await runtime.view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
        guard let string = value as? String else { throw Failure(description:"non-string JS result") }; return string
    }
    @MainActor static func exercise() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-webkit-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try CanvasStorage(root: root, authority: .init(canvasId:"canvas",documentId:"document",sessionId:"session",lease:.init(instanceId:"stopped",generation:"zero")),canRead:{true},canWrite:{true})
        let assets = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/Canvas/production")
        var coordinator: CanvasEngineCoordinator!
        var made = 0
        var lastRuntime: CanvasWebView?
        coordinator = CanvasEngineCoordinator(storage: storage, enabled: {true}) { lease in
            made += 1
            let binding = CanvasStorageAuthority(canvasId:"canvas",documentId:"document",sessionId:"session",lease:lease)
            let runtime = try CanvasWebView(binding: binding, storage: storage, resources: assets,
                validate: { try coordinator.check(lease) }, canMutate: { coordinator.state == .ready }, replaying: { if coordinator.state == .loading { try coordinator.replaying(lease) } },
                processLoss: { coordinator.processLost(lease) })
            runtime.view.configuration.userContentController.addUserScript(WKUserScript(source: "window.canvasDiagnostics=[];window.addEventListener('message',e=>window.canvasDiagnostics.push({origin:e.origin,channel:e.data?.channel,kind:e.data?.kind,reply:e.data?.reply}));window.addEventListener('error',e=>window.canvasDiagnostics.push({error:e.message}));", injectionTime: .atDocumentStart, forMainFrameOnly: true))
            let probe = CanvasJSON.object([("transportVersion",.number(1)),("canvasId",.string("canvas")),("lease",try CanvasJSON.parse(JSONEncoder().encode(lease))),("method",.string("load")),("payload",.null)]).json
            let probeScript = "if(window!==top && location.pathname==='/preview.html'){const h=window.webkit?.messageHandlers?.canvas;if(h){h.postMessage(" + CanvasJSON.string(probe).json + ").then(reply=>parent.postMessage({channel:'test-bridge-refusal',reply},'*'));}else{parent.postMessage({channel:'test-bridge-refusal',reply:'absent'},'*');}}"
            runtime.view.configuration.userContentController.addUserScript(WKUserScript(source: probeScript, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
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
    @MainActor static func checkpoints(_ coordinator: CanvasEngineCoordinator, _ runtime: CanvasWebView, _ storage: CanvasStorage) async throws -> String {
        func apply(_ script: String) async throws -> CanvasJSON {
            let command = try await js(runtime, script)
            let reply = try CanvasJSON.parse(Data(try await coordinator.apply(command).utf8))
            try require(reply["refusal"] == nil, "Task5 route refused: " + reply.json)
            return reply
        }
        _ = try await apply("""
        const e=JSON.parse(window.flightdeckCanvas.inspect());return JSON.stringify({eventId:'seed',actorId:'test',scopeId:'root',branchId:'main',baseRevision:e.state.revision,transactionId:'seed',operations:[
        {op:'insert',parentId:'root',beforeId:null,node:{id:'sidebar',type:'VStack',props:{width:160},children:[]}},
        {op:'insert',parentId:'sidebar',beforeId:null,node:{id:'search',type:'TextField',props:{captureValue:true,defaultValue:'captured native'},children:[]}}]});
        """)
        _ = try await apply("""
        const e=JSON.parse(window.flightdeckCanvas.inspect());return JSON.stringify({kind:'checkpoint.create',eventId:'cp1',actorId:'test',checkpointId:'C1',scopeId:'root',expectedRevision:e.state.revision,label:'Document C1',parentCheckpointId:null,capture:'supported'});
        """)
        _ = try await apply("""
        const e=JSON.parse(window.flightdeckCanvas.inspect());return JSON.stringify({eventId:'C2-edit',actorId:'test',scopeId:'root',branchId:'main',baseRevision:e.state.revision,transactionId:'C2-edit',operations:[{op:'setProps',nodeId:'sidebar',set:{width:320},unset:[]},{op:'setProps',nodeId:'search',set:{placeholder:'C2'},unset:[]},{op:'text',nodeId:'literal',text:'Main C2'}]});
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
