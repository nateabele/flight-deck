// Isolated Task 0 executable; never linked into Flight Deck.
import AppKit
import WebKit
import Network
import SQLite3
import Darwin

func emit(_ value: Any) {
    let data = try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    print(String(decoding: data, as: UTF8.self)); fflush(stdout)
}
final class Resources: NSObject, WKURLSchemeHandler, WKNavigationDelegate {
    let root: URL
    let allowed: Set<String>
    init(_ root: URL) throws {
        self.root = root
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("manifest.json"))) as! [String:String]
        allowed = Set(manifest.keys)
    }
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else { task.didFailWithError(NSError(domain:"missingURL",code:1)); return }
        emit(["schemeURL":url.absoluteString])
        let path = String(url.path.dropFirst())
        guard url.host == "bundle", allowed.contains(path), !path.contains(".."),
              let data = try? Data(contentsOf: root.appendingPathComponent(path)) else {
            task.didFailWithError(NSError(domain: "canvas.allowlist", code: 403)); return
        }
        let ext = url.pathExtension
        let mime = ext == "js" ? "text/javascript" : ext == "css" ? "text/css" : "text/html"
        task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: "utf-8"))
        task.didReceive(data); task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        decisionHandler(url.scheme == "canvas" && url.host == "bundle" && allowed.contains(String(url.path.dropFirst())) ? .allow : .cancel)
    }
}
final class Storage: NSObject, WKScriptMessageHandlerWithReply {
    var db: OpaquePointer?
    var lease = "boot-1"
    var sequence = 0
    init(path: String) {
        super.init()
        precondition(sqlite3_open(path, &db) == SQLITE_OK)
        sql("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; CREATE TABLE IF NOT EXISTS events (id TEXT PRIMARY KEY, fingerprint TEXT NOT NULL, sequence INTEGER NOT NULL, payload TEXT NOT NULL)")
    }
    deinit { sqlite3_close(db) }
    func sql(_ text: String) { precondition(sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK, String(cString: sqlite3_errmsg(db))) }
    func append(_ body: Any, main: Bool) throws -> [String:Any] {
        guard main, let b = body as? [String:Any], b["version"] as? Int == 1,
              b["document"] as? String == "fixture", b["engine"] as? String == lease,
              let id = b["id"] as? String, id.count <= 128, !id.contains("'"),
              let expected = b["expected"] as? Int, let payload = b["payload"] as? String,
              payload.utf8.count <= 4096 else { throw NSError(domain:"envelope", code:403) }
        // SQL escaping is fixture-only; production must bind every parameter.
        let fingerprint = payload.replacingOccurrences(of:"'", with:"''")
        var statement: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT sequence, fingerprint FROM events WHERE id='\(id)'", -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        if sqlite3_step(statement) == SQLITE_ROW {
            guard String(cString: sqlite3_column_text(statement, 1)) == payload else { throw NSError(domain:"fingerprint",code:409) }
            return ["sequence":Int(sqlite3_column_int(statement,0)),"duplicate":true]
        }
        guard expected == sequence else { throw NSError(domain:"sequence",code:409) }
        sql("BEGIN IMMEDIATE; INSERT INTO events VALUES ('\(id)','\(fingerprint)',\(sequence+1),'\(fingerprint)'); COMMIT")
        sequence += 1
        return ["sequence":sequence,"duplicate":false]
    }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping (Any?, String?) -> Void) {
        do { replyHandler(try append(message.body, main:message.frameInfo.isMainFrame),nil) }
        catch { replyHandler(nil,String(describing:error)) }
    }
}
final class Lifecycle: NSObject, WKNavigationDelegate {
    var terminated = false
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { terminated = true }
}
@MainActor final class Probe {
    let resources: Resources
    let storage: Storage
    let lifecycle = Lifecycle()
    var retained: [WKWebView] = []
    let out: URL
    init() throws {
        let args = CommandLine.arguments
        resources = try Resources(URL(fileURLWithPath:args[1]))
        out = URL(fileURLWithPath:args[2]); try FileManager.default.createDirectory(at:out,withIntermediateDirectories:true)
        storage = Storage(path:out.appendingPathComponent("journal.sqlite").path)
    }
    func make(_ trusted: Bool) async throws -> WKWebView {
        let c = WKWebViewConfiguration()
        c.websiteDataStore = .nonPersistent()
        c.setURLSchemeHandler(resources, forURLScheme:"canvas")
        if trusted { c.userContentController.addScriptMessageHandler(storage, contentWorld:.page, name:"storage") }
        let rules = """
        [{"trigger":{"url-filter":"^https?://.*"},"action":{"type":"block"}},{"trigger":{"url-filter":"^file://.*"},"action":{"type":"block"}}]
        """
        let store = WKContentRuleListStore(url: out.appendingPathComponent("rules", isDirectory:true))!
        let rule = try await store.compileContentRuleList(forIdentifier:UUID().uuidString, encodedContentRuleList:rules)
        c.userContentController.add(rule!)
        let view = WKWebView(frame:NSRect(x:0,y:0,width:1000,height:700), configuration:c)
        view.navigationDelegate = resources
        retained.append(view)
        return view
    }
    func load(_ view: WKWebView, _ page: String) async throws {
        emit(["loadURL":"canvas://bundle/\(page)"])
        view.load(URLRequest(url:URL(string:"canvas://bundle/\(page)")!))
        for _ in 0..<200 {
            if !view.isLoading, (try? await view.evaluateJavaScript("document.readyState")) as? String == "complete" { return }
            try await Task.sleep(nanoseconds:50_000_000)
        }
        throw NSError(domain:"load-timeout",code:1)
    }
    func engine(_ view: WKWebView, count: Int) async throws -> Any {
        return try await view.callAsyncJavaScript("return await window.spike.run(engine,count)", arguments:["engine":storage.lease,"count":count], in:nil, contentWorld:.page) ?? NSNull()
    }
    func run() async throws -> [String:Any] {
        var result: [String:Any] = ["os":ProcessInfo.processInfo.operatingSystemVersionString, "windowsBefore":NSApp.windows.count]
        let boot = Date()
        emit(["stage":"create-engine"])
        let engine = try await make(true)
        emit(["stage":"load-engine"])
        try await load(engine,"engine.html")
        let source = try String(contentsOf:resources.root.appendingPathComponent("engine.js"),encoding:.utf8)
        _ = try await engine.evaluateJavaScript(source + "\n;true")
        result["offscreenBootMs"] = Date().timeIntervalSince(boot)*1000
        emit(["stage":"offscreen-command"])
        result["offscreen"] = try await self.engine(engine,count:20)
        result["windowsAfterOffscreen"] = NSApp.windows.count
        result["visibleWindowsAfterOffscreen"] = NSApp.windows.filter { $0.isVisible }.count
        result["windowClasses"] = NSApp.windows.map { String(describing:type(of:$0)) }
        // A closed retained view must still acknowledge durable writes; rAF is separately timed.
        let window = NSWindow(contentRect:NSRect(x:0,y:0,width:1000,height:700),styleMask:[.titled,.closable],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false; window.contentView = engine; window.orderOut(nil); window.close()
        storage.lease = "closed"; storage.sequence = 20
        // Fixture run starts from zero; use a fresh journal for each lifecycle scenario.
        storage.sql("DELETE FROM events"); storage.sequence = 0
        result["closed"] = try await self.engine(engine,count:5)
        emit(["stage":"preview-isolation"])
        let preview = try await make(false)
        try await load(preview,"preview.html")
        result["isolationBeforeNavigation"] = try await preview.callAsyncJavaScript("return await attack()",arguments:[:],in:nil,contentWorld:.page)
        try await load(preview,"macvue.html")
        result["handlerAfterNavigation"] = try await preview.evaluateJavaScript("!!window.webkit?.messageHandlers?.storage")
        try await load(preview,"preview.html")
        result["isolationAfterNavigation"] = try await preview.callAsyncJavaScript("return await attack()",arguments:[:],in:nil,contentWorld:.page)
        var galleries: [String:Any] = [:]
        for appearance in ["light","dark"] {
            for kit in ["puppertino","macvue"] {
                preview.appearance = NSAppearance(named:appearance == "light" ? .aqua : .darkAqua)
                try await load(preview,"\(kit).html")
                _ = try await preview.evaluateJavaScript("document.documentElement.setAttribute('data-macvue-appearance','\(appearance)');true")
                try await Task.sleep(nanoseconds:300_000_000)
                let metrics = try await preview.evaluateJavaScript("""
                [...document.querySelectorAll('button,input,[role=switch],[role=checkbox]')].map(e=>{const r=e.getBoundingClientRect(),s=getComputedStyle(e);return {tag:e.tagName,classes:e.className,width:r.width,height:r.height,font:s.font,fontSize:s.fontSize,disabled:!!e.disabled,scale:devicePixelRatio}})
                """)
                galleries["\(kit)-\(appearance)"] = metrics
                emit(["stage":"snapshot", "kit":kit,"appearance":appearance])
                guard let image = try? await preview.takeSnapshot(configuration:nil) else { galleries["\(kit)-\(appearance)-snapshot"] = "unavailable offscreen"; continue }
                if let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data:tiff), let png = rep.representation(using:.png,properties:[:]) {
                    try png.write(to:out.appendingPathComponent("\(kit)-\(appearance).png"))
                }
            }
        }
        result["galleries"] = galleries
        var native: [[String:Any]] = []
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for (name,size) in [("mini",NSControl.ControlSize.mini),("small",.small),("regular",.regular),("large",.large)] {
                let button = NSButton(title:"Save",target:nil,action:nil); button.bezelStyle = .rounded; button.controlSize = size; button.appearance = NSAppearance(named:appearance); button.sizeToFit()
                native.append(["control":"button","size":name,"appearance":appearance.rawValue,"width":button.frame.width,"height":button.frame.height,"fontSize":button.font?.pointSize ?? 0])
            }
        }
        result["native"] = native
        result["reduceTransparency"] = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        result["reduceMotion"] = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        result["accent"] = NSColor.controlAccentColor.description
        // Explicitly test native envelope refusals and retry-before-sequence ordering.
        let body: [String:Any] = ["version":1,"document":"fixture","engine":"closed","id":"closed-0","expected":0,"payload":"{\"text\":\"revision 0\"}"]
        result["duplicate"] = try storage.append(body,main:true)
        var bad = body; bad["payload"] = "changed"
        do { _ = try storage.append(bad,main:true); result["fingerprintRejected"] = false } catch { result["fingerprintRejected"] = true }
        bad = body; bad["engine"] = "revoked"
        do { _ = try storage.append(bad,main:true); result["revokedRejected"] = false } catch { result["revokedRejected"] = true }
        do { _ = try storage.append(body,main:false); result["subframeRejected"] = false } catch { result["subframeRejected"] = true }
        // Test-only private PID lookup, never a production API. Kill only this owned web process.
        engine.navigationDelegate = lifecycle
        let pid = engine.value(forKey:"_webProcessIdentifier") as? Int32 ?? 0
        result["terminatedPID"] = pid
        if pid > 0 {
            kill(pid,SIGKILL)
            for _ in 0..<100 {
                if lifecycle.terminated { break }
                try await Task.sleep(nanoseconds:50_000_000)
            }
            result["terminationDelegate"] = lifecycle.terminated
            let restart = Date()
            storage.lease = "restart"; storage.sql("DELETE FROM events"); storage.sequence = 0
            try await load(engine,"engine.html"); _ = try await engine.evaluateJavaScript(source + "\n;true")
            result["restartMs"] = Date().timeIntervalSince(restart)*1000
            result["restart"] = try await self.engine(engine,count:2)
        }
        return result
    }
}
// A bounded fixture local-control pipe. App integration must retain caller/scope policy.
emit(["transport":"ready","maxFrameBytes":4096,"maxInflight":1])
var frame = Data(), delimited = false
while let byte = try FileHandle.standardInput.read(upToCount:1), !byte.isEmpty {
    if byte[0] == 10 { delimited = true; break }
    frame.append(byte)
    if frame.count > 4096 { emit(["error":"frame_too_large"]); exit(3) }
}
// EOF is not a command boundary: accepting it would turn a truncated producer write into work.
guard delimited else { emit(["error":"incomplete_frame"]); exit(3) }
guard let request = try? JSONSerialization.jsonObject(with:frame) as? [String:Any], request["op"] as? String == "probe" else { emit(["error":"invalid_request"]); exit(3) }
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
Task { @MainActor in
    do {
        let probe = try Probe()
        let result = try await probe.run()
        let bytes = try JSONSerialization.data(withJSONObject:result,options:[.prettyPrinted,.sortedKeys])
        try bytes.write(to:probe.out.appendingPathComponent("result.json"))
        emit(["status":"completed","result":result]); exit(0)
    } catch { emit(["status":"failed","error":String(describing:error)]); exit(1) }
}
DispatchQueue.main.asyncAfter(deadline:.now()+90) { emit(["status":"timeout"]); exit(2) }
app.run()
