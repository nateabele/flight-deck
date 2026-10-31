import AppKit
import WebKit
import Foundation
import Darwin

/// Independent regression cases for the isolated adapter's resource pinning, recovery, lifecycle, timeouts,
/// restore and the native consent gate. Every case builds its own world, reports PASS or FAIL with the line
/// of the failed check, and the target fails at the end if any case failed, so one run lists every result.
/// Real WebKit, windowless. The prompter is an injected double: no dialog is ever shown here.
@MainActor final class ControlledPrompter: CanvasAdapterPrompting {
    private(set) var calls: [(project: String, buildDir: String, bundleHash: String)] = []
    private var waiters: [CheckedContinuation<Bool, Never>] = []
    func confirm(project: String, buildDir: String, bundleHash: String) async -> Bool {
        calls.append((project, buildDir, bundleHash))
        return await withCheckedContinuation { waiters.append($0) }
    }
    var open: Int { waiters.count }
    func answer(_ allow: Bool) { guard !waiters.isEmpty else { return }; waiters.removeFirst().resume(returning: allow) }
}
/// A store that already consents to everything: for cases that are not about consent.
struct ConsentToAnything: CanvasAdapterConsentStoring {
    func isAllowed(canvasId: String, bundleHash: String) -> Bool { true }
    func allow(canvasId: String, bundleHash: String) throws {}
}

@MainActor final class AdapterWorld {
    let base: URL, projectDir: URL, storage: CanvasStorage
    var coordinator: CanvasEngineCoordinator!
    var host: CanvasProjectAdapterHost!
    var gate: CanvasAdapterConsentGate?
    /// Test-controlled part of the situation a consent answer must still match (a stand-in for project or tab identity).
    var situation = "project-a"
    var viewEvents: [Bool] = []
    var runtime: CanvasWebView { coordinator.runtime as! CanvasWebView }
    var seq = 0
    static func make(store: CanvasAdapterConsentStoring, prompter: CanvasAdapterPrompting?, timeout: TimeInterval = 300, base existing: URL? = nil) async throws -> AdapterWorld {
        let base = existing ?? FileManager.default.temporaryDirectory.appendingPathComponent("canvas-adapter-cases-" + UUID().uuidString)
        let projectDir = base.appendingPathComponent("project")
        if !FileManager.default.fileExists(atPath: projectDir.path) {
            let fixture = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/Canvas/test/fixtures/adapter-project")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: fixture, to: projectDir)
        }
        let authority = CanvasStorageAuthority(canvasId: "canvas", documentId: "document", sessionId: "session", lease: .init(instanceId: "stopped", generation: "0"))
        let world = AdapterWorld(base: base, projectDir: projectDir, storage: try CanvasStorage(root: base.appendingPathComponent("store"), authority: authority, canRead: { true }, canWrite: { true }))
        let resources = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/Canvas/production")
        world.coordinator = CanvasEngineCoordinator(storage: world.storage, enabled: { true }) { [world] lease in
            let binding = CanvasStorageAuthority(canvasId: "canvas", documentId: "document", sessionId: "session", lease: lease)
            let validate = { try world.coordinator.check(lease) }
            let runtime = try CanvasWebView(binding: binding, storage: world.storage, resources: resources, validate: validate, canMutate: { world.coordinator.state == .ready }, replaying: { if world.coordinator.state == .loading { try world.coordinator.replaying(lease) } }, processLoss: { world.coordinator.processLost(lease) })
            runtime.bridge.projectAccess = CanvasProjectAccess(root: { projectDir }, authorize: {})
            let gate = CanvasAdapterConsentGate(canvasId: "canvas", store: store, prompter: prompter, projectName: { "Orders" }, context: { try validate(); return "\(world.situation)|\(lease.generation)" }, timeout: timeout)
            let host = CanvasProjectAdapterHost(makeAccess: { dir in CanvasProjectAccess(root: { projectDir }, limits: .adapter, prefix: dir, authorize: {}) }, validate: validate, consent: gate)
            host.onViewChanged = { [weak runtime] view in runtime?.attachAdapter(view); world.viewEvents.append(view != nil) }
            runtime.bridge.adapterHost = host; runtime.onStop = { [weak host] in host?.dispose() }
            world.gate = gate; world.host = host
            return runtime
        }
        world.coordinator.start(); await world.coordinator.waitForBoot()
        guard world.coordinator.state == .ready else { throw CanvasWebKitHarness.Failure(description: "world did not boot: " + (world.coordinator.failure ?? "?")) }
        return world
    }
    private init(base: URL, projectDir: URL, storage: CanvasStorage) { self.base = base; self.projectDir = projectDir; self.storage = storage }
    /// Stops the runtime. The factory holds the world strongly on purpose: a bridge call already in flight when a case ends
    /// must find a live world, not trap on a freed one (a harness-only cycle; the process exits).
    func cleanup() { coordinator.disable(); try? FileManager.default.removeItem(at: base) }
    static let screen = #"{"op":"add","to":"root","id":"screen","type":"VStack","props":{"gap":8},"kids":[{"id":"card","type":"GroupBox","props":{"title":"Orders"},"kids":[{"id":"orders","type":"OrdersTable"}]},{"id":"row","type":"HStack","kids":[{"id":"name","type":"TextField","props":{"placeholder":"Customer","captureValue":true}},{"id":"save","type":"Button","props":{"title":"Save","role":"default"}}]}]}"#
    func record(_ id: String, _ node: String) -> String { #"{"id":"\#(id)","ops":[\#(node)]}"# }
    func stream(_ lines: [String]) async throws -> String {
        seq += 1
        return try await coordinator.stream(#"{"v":1,"stream":"cases-\#(UUID().uuidString.prefix(8))","seq":1,"data":"\#(Data(lines.joined(separator: "\n").appending("\n").utf8).base64EncodedString())"}"#)
    }
    /// Kit-only, so a checkpoint of it needs no registered project component.
    static let form = #"{"op":"add","to":"root","id":"screen","type":"VStack","kids":[{"id":"name","type":"TextField","props":{"placeholder":"Customer","captureValue":true}},{"id":"save","type":"Button","props":{"title":"Save"}}]}"#
    func seed(_ node: String = AdapterWorld.screen) async throws { _ = try await stream([record("seed-\(seq)", node)]) }
    func refusal(_ work: () async throws -> String) async -> String {
        do { _ = try await work(); return "ok" } catch let error as CanvasControlError { return error.code } catch { return String(describing: error) }
    }
    /// Discover once, then select the isolated adapter. Returns "ok" or the refusal code.
    func select(buildDir: String = "bundle") async -> String {
        await refusal {
            let found = try CanvasJSON.parse(Data(try await coordinator.apply(#"{"kind":"project.discover"}"#).utf8))
            return try await coordinator.apply(#"{"kind":"project.adapter","adapter":"isolated-web","manifestHash":"\#(found["hash"]?.text ?? "")","confirm":true,"buildDir":"\#(buildDir)"}"#)
        }
    }
    func page(_ script: String, _ args: [String: Any] = [:]) async throws -> String {
        guard let view = host.current?.view else { throw CanvasWebKitHarness.Failure(description: "no adapter view") }
        let value = try await view.callAsyncJavaScript(script, arguments: args, in: nil, contentWorld: .page)
        guard let text = value as? String else { throw CanvasWebKitHarness.Failure(description: "non-string adapter result") }; return text
    }
    func wait(_ seconds: Double, _ condition: () async throws -> Bool) async throws -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if try await condition() { return true }; try await Task.sleep(nanoseconds: 100_000_000) }
        return false
    }
    func killAdapterProcess() throws {
        let pid = (host.current?.view.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value ?? 0
        guard pid > 0, pid != getpid(), kill(pid, SIGKILL) == 0 else { throw CanvasWebKitHarness.Failure(description: "could not end the adapter process") }
    }
    func write(_ path: String, _ text: String) throws { try Data(text.utf8).write(to: projectDir.appendingPathComponent(path)) }
}

extension CanvasWebKitHarness {
    static func check(_ condition: Bool, _ message: @autoclosure () -> String, line: UInt = #line) throws {
        if !condition { throw Failure(description: "CanvasAdapterCasesWebKit.swift:\(line): " + message()) }
    }
    static func XCTUnwrapCase<T>(_ value: T?, _ what: String, line: UInt = #line) throws -> T {
        guard let value else { throw Failure(description: "CanvasAdapterCasesWebKit.swift:\(line): missing \(what)") }
        return value
    }
    @MainActor static func adapterCases() async throws {
        var failures: [String] = []
        func run(_ name: String, _ body: () async throws -> Void) async {
            print("CASE START: \(name)")
            do { try await body(); print("CASE PASS: \(name)") }
            catch { print("CASE FAIL: \(name): \(error)"); failures.append(name) }
        }
        let anything = ConsentToAnything()
        let fileStore = { (base: URL) in CanvasAdapterConsentFile(root: base.appendingPathComponent("consent")) }

        // F1: the build that runs is the build that was selected.
        await run("F1 a changed, added or unpinned file of the selected build is never served") {
            let w = try await AdapterWorld.make(store: anything, prompter: nil); defer { w.cleanup() }
            try await w.seed()
            let chosen = await w.select(); try check(chosen == "ok", "selection: " + chosen)
            try check(try await w.page("return String((await fetch('/theme.css')).status);") == "200", "the pinned stylesheet is served")
            try w.write("bundle/theme.css", "body{background:#ff0000}")
            try w.write("bundle/extra.js", "window.extra=1")
            try w.write("bundle/fixtures/orders.json", "[]")
            for (path, why) in [("/theme.css", "a changed stylesheet"), ("/extra.js", "a file added after selection"), ("/api/orders", "a changed fixture file")] {
                let status = try await w.page("return String((await fetch(p)).status);", ["p": path])
                try check(status == "403", "\(why) was served (status \(status))")
            }
            try check(try await w.page("return String((await fetch('/adapter.js')).status);") == "200", "an unchanged pinned file stays available")
        }
        await run("F1 a rebuilt folder cannot be remounted under the old selection") {
            let w = try await AdapterWorld.make(store: anything, prompter: nil); defer { w.cleanup() }
            try await w.seed()
            let chosen = await w.select(); try check(chosen == "ok", "selection: " + chosen)
            try w.write("bundle/fd-adapter.json", try String(contentsOf: w.projectDir.appendingPathComponent("bundle/fd-adapter.json"), encoding: .utf8).replacingOccurrences(of: "Orders dashboard", with: "Orders dashboard rebuilt"))
            let old = w.host.current?.id
            try w.killAdapterProcess()
            _ = try await w.wait(10) { w.host.current?.id != old }
            try await Task.sleep(nanoseconds: 1_500_000_000)
            try check(w.host.current == nil, "a changed build was mounted again under the old selection")
            try check((w.host.failure ?? "").contains("adapter_bundle_changed"), "the refusal is not explicit: \(String(describing: w.host.failure))")
        }
        // F2: recovery restores the settled screen by itself.
        await run("F2 after a process loss the committed screen, region and picking return with no new command") {
            let w = try await AdapterWorld.make(store: anything, prompter: nil); defer { w.cleanup() }
            try await w.seed()
            let chosen = await w.select(); try check(chosen == "ok", "selection: " + chosen)
            _ = try await js(w.runtime, "return String(await window.webkit.messageHandlers.canvas.postMessage(" + CanvasJSON.string(CanvasJSON.object([("transportVersion", .number(1)), ("canvasId", .string("canvas")), ("lease", .object([("instanceId", .string(w.coordinator.lease!.instanceId)), ("generation", .string(w.coordinator.lease!.generation))])), ("method", .string("adapterRegion")), ("payload", try CanvasJSON.parse(Data(#"{"x":300,"y":45,"width":600,"height":400}"#.utf8)))]).json).json + "));")
            try await Task.sleep(nanoseconds: 1_500_000_000)   // let the shell's own placement settle
            let placed = w.host.current!.view.frame
            try check(placed.minX > 0 && placed != NSRect(x: 0, y: 0, width: 800, height: 600), "the adapter was never placed: \(placed)")
            let live = w.host.info!
            _ = try await w.host.call(#"{"channel":"canvas-project-1","nonce":"\#(live.nonce)","instance":"\#(live.instanceId)","id":1,"kind":"pickmode","payload":{"enabled":true}}"#)
            let seqBefore = try w.storage.load(canvasId: "canvas").lastSeq
            let old = live.instanceId
            try w.killAdapterProcess()
            let restored = try await w.wait(15) { guard w.host.current?.id != nil, w.host.current?.id != old else { return false }; return (try? await w.page("return String(document.querySelectorAll('[data-fd-node=orders] tr').length);")) == "2" }
            let status = (try? await js(w.runtime, "return document.querySelector('#status')?.textContent ?? '';")) ?? "?"
            try check(restored, "the recovered adapter never showed the committed screen without a new command (instance \(String(describing: w.host.current?.id)), host failure \(String(describing: w.host.failure)), shell status \(status))")
            let frame = w.host.current!.view.frame
            try check(frame == placed, "the region was not restored: \(frame) instead of \(placed)")
            let node = try await w.page("return document.querySelector('[data-fd-node=save]').getBoundingClientRect().x + ',' + document.querySelector('[data-fd-node=save]').getBoundingClientRect().y;")
            let parts = node.split(separator: ",").compactMap { Double($0) }
            w.host.simulatePick(x: parts[0] + 4, y: parts[1] + 4)
            let picked = try await w.wait(5) {
                let now = w.host.info!
                let reply = try await w.host.call(#"{"channel":"canvas-project-1","nonce":"\#(now.nonce)","instance":"\#(now.instanceId)","id":2,"kind":"takepick","payload":{}}"#)
                return try CanvasJSON.parse(Data(reply.utf8))["nodeId"]?.text == "save"
            }
            try check(picked, "picking mode was not restored")
            try check(try w.storage.load(canvasId: "canvas").lastSeq == seqBefore, "recovery wrote to the journal")
        }
        // F3: pending mounts cannot outlive their authority.
        await run("F3 a remount pending during dispose never publishes") {
            let w = try await AdapterWorld.make(store: anything, prompter: nil); defer { w.cleanup() }
            try await w.seed()
            let chosen = await w.select(); try check(chosen == "ok", "selection: " + chosen)
            var release: CheckedContinuation<Void, Never>?
            var paused = false
            w.host.beforePublish = { if !paused { paused = true; await withCheckedContinuation { release = $0 } } }
            w.viewEvents.removeAll()
            try w.killAdapterProcess()
            _ = try await w.wait(10) { release != nil }
            try check(release != nil, "the remount never reached the pause")
            w.host.dispose()
            release?.resume(); try await Task.sleep(nanoseconds: 1_000_000_000)
            try check(w.host.current == nil, "a remount started before dispose published afterwards")
            try check(!w.viewEvents.contains(true), "an adapter view was attached after dispose")
        }
        await run("F3 a remount pending when the runtime stops never publishes") {
            let w = try await AdapterWorld.make(store: anything, prompter: nil); defer { w.cleanup() }
            try await w.seed()
            let chosen = await w.select(); try check(chosen == "ok", "selection: " + chosen)
            var release: CheckedContinuation<Void, Never>?
            var paused = false
            let host = w.host!
            host.beforePublish = { if !paused { paused = true; await withCheckedContinuation { release = $0 } } }
            w.viewEvents.removeAll()
            try w.killAdapterProcess()
            _ = try await w.wait(10) { release != nil }
            try check(release != nil, "the remount never reached the pause")
            w.coordinator.disable()
            release?.resume(); try await Task.sleep(nanoseconds: 1_000_000_000)
            try check(host.current == nil, "a remount published after Canvas was disabled")
            try check(!w.viewEvents.contains(true), "an adapter view was attached after the runtime stopped")
        }
        await run("F3 a stale remount cannot replace a newer selection") {
            let w = try await AdapterWorld.make(store: anything, prompter: nil); defer { w.cleanup() }
            try await w.seed()
            let chosen = await w.select(); try check(chosen == "ok", "selection: " + chosen)
            var release: CheckedContinuation<Void, Never>?
            var paused = false
            w.host.beforePublish = { if !paused { paused = true; await withCheckedContinuation { release = $0 } } }
            try w.killAdapterProcess()
            _ = try await w.wait(10) { release != nil }
            let again = await w.select(); try check(again == "ok", "selecting again: " + again)
            let newer = w.host.current?.id
            release?.resume(); try await Task.sleep(nanoseconds: 1_500_000_000)
            try check(newer != nil && w.host.current?.id == newer, "the stale remount replaced the newer instance")
        }
        // F3, queued part: a termination schedules its remount, and what happens in the same turn decides it.
        await run("F3 a termination followed by dispose in the same turn never starts the remount") {
            let w = try await AdapterWorld.make(store: anything, prompter: nil); defer { w.cleanup() }
            try await w.seed()
            let chosen = await w.select(); try check(chosen == "ok", "selection: " + chosen)
            let old = try XCTUnwrapCase(w.host.info?.instanceId, "mounted instance")
            let served = CanvasProjectSchemeHandler.served
            w.viewEvents.removeAll()
            w.host.terminated(old); w.host.dispose()      // valid lease, consent remembered, no await between them
            for _ in 0..<50 { await Task.yield() }
            try await Task.sleep(nanoseconds: 1_500_000_000)
            try check(w.host.current == nil && w.host.info == nil, "a remount scheduled before dispose created an instance afterwards")
            try check(!w.viewEvents.contains(true), "an adapter view was attached after dispose")
            try check(CanvasProjectSchemeHandler.served == served, "the project was loaded after dispose (\(CanvasProjectSchemeHandler.served - served) requests)")
        }
        await run("F3 a termination followed by a newer selection in the same turn leaves only the newer instance") {
            let w = try await AdapterWorld.make(store: anything, prompter: nil); defer { w.cleanup() }
            try await w.seed()
            let chosen = await w.select(); try check(chosen == "ok", "selection: " + chosen)
            let old = try XCTUnwrapCase(w.host.info?.instanceId, "mounted instance"), pin = try XCTUnwrapCase(w.host.current?.pin, "pin")
            w.host.terminated(old)
            var made: CanvasProjectAdapterHost.Info?
            do { made = try await w.host.mount(buildDir: "bundle", pin: pin) }   // runs up to its first await before the queued remount starts
            catch { try check(false, "the newer selection was displaced by the queued remount: \(error)") }
            let newer = try XCTUnwrapCase(made, "newer instance")
            try await Task.sleep(nanoseconds: 1_500_000_000)
            try check(w.host.current?.id == newer.instanceId, "the queued remount replaced the newer selection")
            try check(w.host.recoveries == 1, "recoveries counted")
            w.host.dispose()
        }
        // F4: a page that never answers cannot wedge the host.
        await run("F4 a never-settling apply and dispose are bounded and cannot wedge the canvas") {
            let w = try await AdapterWorld.make(store: anything, prompter: nil); defer { w.cleanup() }
            try await w.seed()
            let chosen = await w.select(); try check(chosen == "ok", "selection: " + chosen)
            _ = try await w.page("window.__hang=['apply','dispose'];return 'ok';")
            var started = Date()
            let edit = try? await w.stream([w.record("hang-edit", #"{"op":"set","id":"save","props":{"title":"Hung"}}"#)])
            var took = Date().timeIntervalSince(started)
            try check(edit != nil && took < 14, "apply against a hung page took \(Int(took))s: \(String(describing: edit))")
            try check((edit ?? "").contains("committed") && (edit ?? "").lowercased().contains("reply in time"), "the commit and the refused render are not both reported: \(String(describing: edit))")
            started = Date()
            let back = await w.refusal { try await w.coordinator.apply(#"{"kind":"project.adapter","adapter":"builtin-kit"}"#) }
            took = Date().timeIntervalSince(started)
            try check(back == "ok" && took < 8, "switching away from a hung page: \(back) after \(Int(took))s")
            try check(w.host.current == nil, "the hung adapter stayed mounted")
            let after = await w.refusal { try await w.coordinator.apply(#"{"kind":"project.discover"}"#) }
            try check(after == "ok", "the canvas is wedged afterwards: " + after)
        }
        // F5: restore-captured really restores.
        await run("F5 restore-captured puts the captured value back, and preserve-compatible keeps the current one") {
            for policy in ["restore-captured", "preserve-compatible"] {
                let w = try await AdapterWorld.make(store: anything, prompter: nil); defer { w.cleanup() }
                try await w.seed(AdapterWorld.form)
                let chosen = await w.select(); try check(chosen == "ok", "selection: " + chosen)
                _ = try await w.page("const i=document.querySelector('[data-fd-node=name]');i.value='A';return 'ok';")
                let head = try CanvasJSON.parse(Data(try await js(w.runtime, "return window.flightdeckCanvas.inspect();").utf8))["state"]?["revision"]?.text ?? ""
                let made = await w.refusal { try await w.coordinator.apply(#"{"kind":"checkpoint.create","eventId":"cp","actorId":"a","checkpointId":"C1","scopeId":"screen","expectedRevision":"\#(head)","label":"C1","parentCheckpointId":null,"capture":"supported"}"#) }
                try check(made == "ok", "checkpoint: " + made)
                _ = try await w.page("const i=document.querySelector('[data-fd-node=name]');i.value='B';return 'ok';")
                _ = try await w.stream([w.record("after-cp", #"{"op":"set","id":"save","props":{"title":"Later"}}"#)])
                let scope = try CanvasJSON.parse(Data(try await w.coordinator.apply(#"{"kind":"scope.inspect","scopeId":"screen"}"#).utf8))
                let request = #"{"eventId":"restore","actorId":"a","checkpointId":"C1","scopeId":"screen","expectedRevision":"\#(scope["revision"]?.text ?? "")","expectedScopeHash":"\#(scope["scopeHash"]?.text ?? "")","statePolicy":"\#(policy)","insertion":null}"#
                let preview = try CanvasJSON.parse(Data(try await w.coordinator.apply(#"{"kind":"restore.preview","request":\#(request)}"#).utf8))
                let planHash = preview["plan"]?["planHash"]?.text ?? ""
                let applied = await w.refusal { try await w.coordinator.apply(#"{"kind":"restore.apply","request":\#(request),"planHash":"\#(planHash)"}"#) }
                try check(applied == "ok", "restore under \(policy): " + applied)
                let value = try await w.page("return document.querySelector('[data-fd-node=name]').value;")
                try check(value == (policy == "restore-captured" ? "A" : "B"), "\(policy) left the field at \(value)")
            }
        }
        // Consent: before anything loads, bound to the pinned bundle, discarded when late.
        await run("K1 nothing of the build loads while consent is pending, and an Allow is remembered for that bundle only") {
            let base = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-adapter-consent-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: base) }
            let prompter = ControlledPrompter()
            let w = try await AdapterWorld.make(store: fileStore(base), prompter: prompter, base: base)
            try await w.seed()
            let servedBefore = CanvasProjectSchemeHandler.served
            let first = await w.select(); try check(first == "adapter_consent_required", "the agent's confirm alone ran the build: " + first)
            try check(w.host.current == nil && w.host.info == nil && !w.viewEvents.contains(true), "an adapter view exists while consent is pending")
            try check(CanvasProjectSchemeHandler.served == servedBefore, "a page or script loaded before consent")
            try check(prompter.calls.count == 1 && prompter.calls[0].project == "Orders" && prompter.calls[0].buildDir == "bundle" && prompter.calls[0].bundleHash.count == 64, "the prompt does not name project, folder and bundle hash: \(prompter.calls)")
            let again = await w.select(); try check(again == "adapter_consent_required" && prompter.calls.count == 1, "a second selection while pending prompted again or ran: " + again)
            prompter.answer(true); try await Task.sleep(nanoseconds: 300_000_000)
            let allowed = await w.select(); try check(allowed == "ok" && w.host.current != nil, "an allowed bundle did not mount: " + allowed)
            let hash = prompter.calls[0].bundleHash
            try check(CanvasAdapterConsentFile(root: base.appendingPathComponent("consent")).isAllowed(canvasId: "canvas", bundleHash: hash), "the decision is not durable")
            w.coordinator.disable(); w.cleanup()
        }
        await run("K1 consent survives a restart for the same bundle and is asked again for a new hash") {
            let base = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-adapter-consent-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: base) }
            let first = ControlledPrompter()
            let w = try await AdapterWorld.make(store: fileStore(base), prompter: first, base: base)
            try await w.seed()
            _ = await w.select(); first.answer(true); try await Task.sleep(nanoseconds: 300_000_000)
            let ok = await w.select(); try check(ok == "ok", "first allow: " + ok)
            w.coordinator.disable()
            let second = ControlledPrompter()
            let again = try await AdapterWorld.make(store: fileStore(base), prompter: second, base: base)
            let reselected = await again.select()
            try check(reselected == "ok" && second.calls.isEmpty, "a remembered bundle asked again or was refused: \(reselected), prompts \(second.calls.count)")
            try again.write("bundle/theme.css", "body{background:#00ff00}")
            _ = try await again.page("return 'x';")
            let changed = await again.select()
            try check(changed == "adapter_consent_required" && second.calls.count == 1 && second.calls[0].bundleHash != first.calls[0].bundleHash, "a new bundle hash did not ask again: \(changed)")
            again.coordinator.disable()
        }
        await run("K3 denial, no response and teardown all leave project code unrun") {
            let base = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-adapter-consent-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: base) }
            let prompter = ControlledPrompter()
            let w = try await AdapterWorld.make(store: fileStore(base), prompter: prompter, timeout: 0.3, base: base); defer { w.coordinator.disable() }
            try await w.seed()
            let servedBefore = CanvasProjectSchemeHandler.served
            _ = await w.select(); prompter.answer(false); try await Task.sleep(nanoseconds: 300_000_000)
            let denied = await w.select(); try check(denied == "adapter_consent_denied", "cancel did not refuse: " + denied)
            try check(w.host.current == nil && CanvasProjectSchemeHandler.served == servedBefore, "cancel ran or loaded something")
            // No response: the prompt is never answered; it times out, and a late Allow is discarded.
            let pending = await w.select(); try check(pending == "adapter_consent_required", "a fresh prompt was not started after a denial: " + pending)
            try await Task.sleep(nanoseconds: 700_000_000)
            prompter.answer(true); try await Task.sleep(nanoseconds: 300_000_000)
            try check(w.gate?.recorded == 0, "an answer after the timeout was recorded")
            let afterLate = await w.select(); try check(afterLate == "adapter_consent_required" && w.host.current == nil, "an answer after the timeout started or allowed the build: " + afterLate)
            // Teardown: disposing the host drops the prompt's authority.
            w.host.dispose()
            prompter.answer(true); try await Task.sleep(nanoseconds: 300_000_000)
            try check(w.gate?.recorded == 0 && w.host.current == nil, "an answer after teardown was recorded or started the build")
            try check(CanvasProjectSchemeHandler.served == servedBefore, "project code loaded without consent")
        }
        await run("K4 a late Allow is discarded when Canvas was disabled, the situation changed or the lease was replaced") {
            for change in ["disabled", "project-or-tab", "disposed"] {
                let base = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-adapter-consent-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: base) }
                let prompter = ControlledPrompter()
                let w = try await AdapterWorld.make(store: fileStore(base), prompter: prompter, base: base)
                try await w.seed()
                let first = await w.select(); try check(first == "adapter_consent_required", "(\(change)) the build ran before consent: " + first)
                let gate = w.gate!, host = w.host!, hash = prompter.calls.first?.bundleHash ?? ""
                switch change {
                case "disabled": w.coordinator.disable()
                case "project-or-tab": w.situation = "project-b"
                default: host.dispose()
                }
                prompter.answer(true); try await Task.sleep(nanoseconds: 400_000_000)
                try check(gate.recorded == 0 && !CanvasAdapterConsentFile(root: base.appendingPathComponent("consent")).isAllowed(canvasId: "canvas", bundleHash: hash), "(\(change)) a late Allow was recorded for a changed state")
                try check(host.current == nil && !w.viewEvents.contains(true), "(\(change)) a late Allow started the build")
                w.coordinator.disable()
            }
        }
        if !failures.isEmpty { throw Failure(description: "\(failures.count) adapter case(s) failed: " + failures.joined(separator: "; ")) }
        print("ADAPTER CASES PASS")
    }
}
