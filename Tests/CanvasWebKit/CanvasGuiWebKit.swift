import AppKit
import WebKit
import Foundation

/// Window helpers shared by the UI-test-driven modes below. Nothing here shows a window unless one of those modes is asked for, and those run on the
/// dedicated GUI Mac only, driven by `scripts/test-canvas-gui-ui.sh`.
@MainActor extension CanvasWebKitHarness {
    /// Where a point of a web view's page is in its window (a flipped view converts for us).
    static func windowPoint(_ view: WKWebView, _ x: Double, _ y: Double) -> NSPoint { view.convert(NSPoint(x: x, y: y), to: nil) }
    static func center(_ view: WKWebView, script: String, world: WKContentWorld = .page) async throws -> NSPoint {
        let reply = try await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: world) as? String ?? ""
        let parts = reply.split(separator: ",").compactMap { Double($0) }
        try require(parts.count >= 2, "no position for the target (\(reply))")
        return windowPoint(view, parts[0], parts[1])
    }
}

// MARK: - the consent alert, for an external driver (a UI test)

/// Wraps the production prompter and writes down what the user is shown. `runModal` blocks this thread until the user answers, and the main
/// dispatch queue is not drained while it does (measured: a block queued before it never ran), so the look at the alert is a timer in the
/// modal-panel run-loop mode, which the modal loop does service, never an await in the same flow.
@MainActor final class RecordingPrompter: CanvasAdapterPrompting {
    let inner = CanvasAdapterAlertPrompter()
    var onAsk: (() -> Void)?
    func confirm(project: String, buildDir: String, bundleHash: String) async -> Bool {
        if let look = onAsk {
            let timer = Timer(timeInterval: 0.5, repeats: false) { _ in look() }
            RunLoop.main.add(timer, forMode: .common); RunLoop.main.add(timer, forMode: .modalPanel)
        }
        return await inner.confirm(project: project, buildDir: buildDir, bundleHash: bundleHash)
    }
}

@MainActor extension CanvasWebKitHarness {
    /// `--consent-ui RESULTS [--modal]`: production `CanvasAdapterAlertPrompter` and `CanvasAdapterConsentGate`, asking four times, and each answer
    /// is made by something OUTSIDE this process: `scripts/test-canvas-gui-ui.sh` runs a UI test (UITests/FlightDeckUITests/CanvasGuiUITests.swift)
    /// that clicks Cancel, presses Return, clicks Allow and clicks Cancel on a new hash, through the accessibility layer, which is what delivers
    /// physical mouse and keyboard events. This process writes what each answer did to RESULTS, one JSON object per line.
    static func consentUI() async throws {
        let args = CommandLine.arguments
        guard let at = args.firstIndex(of: "--consent-ui"), args.indices.contains(at + 1) else { throw Failure(description: "--consent-ui needs a results path") }
        let results = URL(fileURLWithPath: args[at + 1]), modal = args.contains("--modal")
        try? FileManager.default.removeItem(at: results)
        func record(_ object: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
            let line = String(decoding: data, as: UTF8.self) + "\n"
            if let handle = try? FileHandle(forWritingTo: results) { handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close() }
            else { try? Data(line.utf8).write(to: results) }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-consent-ui-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CanvasAdapterConsentFile(root: directory), hashA = String(repeating: "a", count: 64), hashB = String(repeating: "b", count: 64)
        let stand = NSWindow(contentRect: NSRect(x: 120, y: 160, width: 760, height: 520), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        stand.title = "Canvas stand-in"; stand.isReleasedWhenClosed = false
        let prompter = RecordingPrompter()
        if modal { prompter.inner.window = { () -> NSWindow? in nil }; NSApp.activate(ignoringOtherApps: true) } else { await GuiDriver.front(stand) }
        func makeGate() -> CanvasAdapterConsentGate {
            CanvasAdapterConsentGate(canvasId: "canvas-ui", store: store, prompter: prompter, projectName: { "Orders" }, context: { "project-a|lease-1" })
        }
        var gate = makeGate()
        record(["started": true, "variant": modal ? "modal" : "sheet", "input": "driven by the UI test"])
        func alert() -> NSWindow? {
            if !modal { return stand.attachedSheet }
            return NSApp.modalWindow ?? NSApp.windows.first { $0 is NSPanel && GuiDriver.allButtons(in: $0).contains { $0.title == "Allow" } }
        }
        let steps: [(label: String, hash: String)] = [("cancel-click", hashA), ("return-key", hashA), ("allow-click", hashA), ("new-hash-cancel", hashB)]
        var previous: String?
        for step in steps {
            if previous == "denied" { _ = try gate.decide(buildDir: "dist", bundleHash: step.hash, prompt: false) }   // the denial a selection reports once
            prompter.onAsk = {
                guard let window = alert() else { record(["step": step.label, "error": "no alert on screen half a second after the request"]); return }
                let buttons = GuiDriver.allButtons(in: window)
                record(["step": step.label, "asked": true, "buttons": buttons.map(\.title).filter { ["Allow", "Cancel"].contains($0) }, "defaultButton": window.defaultButtonCell?.title ?? "none",
                        "allowKeyEquivalent": buttons.first { $0.title == "Allow" }?.keyEquivalent ?? "?", "bundleHash": step.hash, "windowsOnScreen": GuiDriver.onScreenWindows])
            }
            let first = try gate.decide(buildDir: "dist", bundleHash: step.hash)
            guard first == .pending else { record(["step": step.label, "error": "expected a prompt, got \(first)"]); throw Failure(description: "step \(step.label): no prompt") }
            // Whatever answers it is outside this process; wait for the gate to hear it.
            var outcome = "pending"
            let answered = await GuiDriver.waitUntil(90) {
                switch (try? gate.decide(buildDir: "dist", bundleHash: step.hash, prompt: false)) { case .allowed?: outcome = "allowed"; return true; case .denied?: outcome = "denied"; return true; default: return false }
            }
            guard answered else { record(["step": step.label, "error": "nobody answered within 90 s"]); throw Failure(description: "step \(step.label): unanswered") }
            let gone = await GuiDriver.waitUntil(10) { alert() == nil }
            record(["step": step.label, "outcome": outcome, "recorded": store.isAllowed(canvasId: "canvas-ui", bundleHash: step.hash), "alertDismissed": gone])
            previous = outcome
            if outcome == "allowed" {
                // A restart (a new gate over the same store) must not ask about the allowed bundle.
                gate = makeGate()
                let again = try gate.decide(buildDir: "dist", bundleHash: step.hash)
                record(["step": step.label + "-restart", "decision": "\(again)", "alertShown": alert() != nil])
            }
        }
        record(["done": true])
        try await Task.sleep(nanoseconds: 1_500_000_000)
    }
}

// MARK: - the canvas window and the adapter, for an external driver (a UI test)

@MainActor extension CanvasWebKitHarness {
    /// `--gui-ui RESULTS --root DIR`: the canvas window and the isolated adapter, on screen, answered by physical input from a UI test
    /// (`CanvasGuiUITests.testTheCanvasWindowAndTheAdapterAnsweredByRealClicks`): a click on the real Send comments button, and a click on the project's
    /// Save button while picking. `DIR` holds `Resources/Canvas/production`, the adapter fixture and nothing else this harness reads from its working folder.
    static func guiUI() async throws {
        let args = CommandLine.arguments
        guard let at = args.firstIndex(of: "--gui-ui"), args.indices.contains(at + 1), let rootAt = args.firstIndex(of: "--root"), args.indices.contains(rootAt + 1) else { throw Failure(description: "--gui-ui needs RESULTS and --root DIR") }
        let results = URL(fileURLWithPath: args[at + 1])
        guard FileManager.default.changeCurrentDirectoryPath(args[rootAt + 1]) else { throw Failure(description: "no such root \(args[rootAt + 1])") }
        try? FileManager.default.removeItem(at: results)
        func record(_ object: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
            let line = String(decoding: data, as: UTF8.self) + "\n"
            if let handle = try? FileHandle(forWritingTo: results) { handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close() } else { try? Data(line.utf8).write(to: results) }
        }
        record(["started": true])

        // The canvas window, with the intent wiring CanvasControl installs.
        let channel = CanvasDeliveryChecks.Channel(); channel.availability = .offline
        let w = try await AdapterWorld.make(store: ConsentToAnything(), prompter: nil)
        let delivery = CanvasDelivery(channel: channel, enabled: { true })
        let binding = CanvasStorageAuthority(canvasId: "canvas", documentId: "document", sessionId: "session", lease: w.coordinator.lease!)
        w.storage.validateDeliveryIntent = { descriptor, token, bound in delivery.authority.validate(descriptor, token: token, binding: bound) }
        w.runtime.bridge.deliveryIntent = { descriptor in try await delivery.intent(descriptor, binding: binding, storage: w.storage) }
        w.runtime.bridge.didAppend = { request in delivery.authority.consume(request.deliveryIntents) }
        try await w.seed(AdapterWorld.form)
        w.runtime.show()
        let window = try XCTUnwrapCase(w.runtime.view.window, "the canvas window")
        await GuiDriver.front(window)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let seqBefore = try w.storage.load(canvasId: "canvas").lastSeq
        _ = try await w.runtime.view.callAsyncJavaScript("const b=[...document.querySelectorAll('#annotations button')].find(b=>b.textContent==='Send comments');b.click();return 'clicked';", arguments: [:], in: nil, contentWorld: .page)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let screen = window.screen?.visibleFrame ?? .zero
        record(["step": "canvas-ready", "windowFrame": "\(window.frame)", "insideScreen": screen.contains(window.frame), "visible": window.isVisible, "key": window.isKeyWindow,
                "windowsOnScreen": GuiDriver.onScreenWindows, "scriptClickCommitted": (try w.storage.load(canvasId: "canvas").lastSeq) != seqBefore])
        let committed = try await w.wait(90) { try w.storage.load(canvasId: "canvas").lastSeq == seqBefore + 1 }
        let events = try w.storage.load(canvasId: "canvas").events
        let queued = (try? w.storage.pendingDeliveries(binding: binding)) ?? []
        record(["step": "canvas-send", "committed": committed, "feedbackSent": events.last.map { String(decoding: $0.body, as: UTF8.self).contains("\"kind\":\"feedback.sent\"") } ?? false,
                "queuedRows": queued.count, "handoffs": channel.calls.count])
        w.coordinator.closeView(); w.cleanup()

        // The adapter in a visible window, picking.
        let a = try await AdapterWorld.make(store: ConsentToAnything(), prompter: nil); defer { a.cleanup() }
        try await a.seed()
        let chosen = await a.select(); try check(chosen == "ok", "selection: " + chosen)
        a.runtime.show()
        let adapterWindow = try XCTUnwrapCase(a.runtime.view.window, "the adapter's canvas window")
        await GuiDriver.front(adapterWindow)
        try await Task.sleep(nanoseconds: 2_000_000_000)
        let view = try XCTUnwrapCase(a.host.current?.view, "the adapter view")
        let live = a.host.info!
        _ = try await a.host.call(#"{"channel":"canvas-project-1","nonce":"\#(live.nonce)","instance":"\#(live.instanceId)","id":1,"kind":"pickmode","payload":{"enabled":true}}"#)
        // The adapter's page is not in the accessibility tree a UI test sees, so the click is at a point: the Save button's centre, from the window's top left.
        let save = try await center(view, script: "const r=document.querySelector('[data-fd-node=save]').getBoundingClientRect();return (r.x+r.width/2)+','+(r.y+r.height/2);")
        record(["step": "adapter-ready", "adapterFrame": "\(view.frame)", "insideWindow": a.runtime.view.bounds.contains(view.frame), "windowsOnScreen": GuiDriver.onScreenWindows,
                "savePoint": [Double(save.x), Double(adapterWindow.frame.height - save.y)], "windowSize": [Double(adapterWindow.frame.width), Double(adapterWindow.frame.height)]])
        var picked = "none"
        let did = try await a.wait(90) {
            let now = a.host.info!
            let reply = try await a.host.call(#"{"channel":"canvas-project-1","nonce":"\#(now.nonce)","instance":"\#(now.instanceId)","id":2,"kind":"takepick","payload":{}}"#)
            let id = try CanvasJSON.parse(Data(reply.utf8))["nodeId"]?.text
            if let id { picked = id; return true }; return false
        }
        record(["step": "adapter-pick", "picked": did ? picked : "none"])
        record(["done": true])
        try await Task.sleep(nanoseconds: 1_000_000_000)
    }
}
