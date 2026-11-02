import AppKit
import WebKit
import Foundation

extension CanvasWebKitHarness {
    /// Runs every production navigation delegate against real in-scope and out-of-scope navigations and prints what each
    /// callback saw. Fails when a delegate is not called, or an out-of-scope navigation is not cancelled by the delegate itself.
    @MainActor static func delegates() async throws {
        let sdk = ProcessInfo.processInfo.environment["FD_DELEGATE_SDK_NOTE"] ?? "unlabelled"
        print("DELEGATES BEGIN: os \(ProcessInfo.processInfo.operatingSystemVersionString); build note: \(sdk)")
        DelegateProbe.install(on: CanvasWebView.self)
        DelegateProbe.install(on: CanvasProjectAdapterInstance.self)
        DelegateProbe.install(on: CanvasAttachmentPicker.self)
        DelegateProbe.watchNavigationDelegates()   // covers the snapshotter's private loader the moment it is assigned
        for (cls, methods) in DelegateProbe.exposed.sorted(by: { $0.key < $1.key }) { print("DELEGATE EXPOSED: \(cls) -> \(methods.isEmpty ? "NO policy selector exposed" : methods.joined(separator: ", "))") }
        let outside = "https://example.invalid/"
        var failures: [String] = []
        func gate(_ name: String, _ body: () async throws -> Void) async {
            do { try await body(); print("DELEGATE PASS: \(name)") } catch { print("DELEGATE FAIL: \(name): \(error)"); failures.append(name) }
        }
        func settle(_ condition: () -> Bool, _ seconds: Double = 5) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end { if condition() { return true }; try? await Task.sleep(nanoseconds: 50_000_000) }
            return condition()
        }

        // 1. The shell (CanvasWebView) and 2. the isolated adapter (CanvasProjectAdapterInstance), one booted world.
        DelegateProbe.reset()
        let w = try await AdapterWorld.make(store: ConsentToAnything(), prompter: nil); defer { w.cleanup() }
        try await w.seed()
        let chosen = await w.select(); try require(chosen == "ok", "adapter selection: \(chosen)")
        let shellAction = DelegateProbe.action
        await gate("shell: the bundled shell and preview are decided by the delegate (allow)") {
            try require(DelegateProbe.count("CanvasWebView", shellAction, url: "canvas://app/index.html", decision: "allow") >= 1, "no callback for the shell document: \(DelegateProbe.hits.filter { $0.cls == "CanvasWebView" }.map(\.url))")
            try require(DelegateProbe.count("CanvasWebView", shellAction, url: "canvas://app/preview.html", decision: "allow") >= 1, "no callback for the preview frame")
        }
        await gate("shell: an out-of-scope navigation is cancelled by the delegate, and the view does not move") {
            let before = DelegateProbe.count("CanvasWebView", shellAction, url: outside, decision: "cancel"), url = w.runtime.view.url?.absoluteString
            _ = try await js(w.runtime, "setTimeout(()=>{location.href='\(outside)shell'},0);return 'scheduled';")
            try require(await settle { DelegateProbe.count("CanvasWebView", shellAction, url: outside + "shell", decision: "cancel") > before }, "the delegate was never asked about the out-of-scope navigation (callbacks: \(DelegateProbe.hits.filter { $0.cls == "CanvasWebView" }.map { $0.url + "=" + $0.decision }))")
            try require(w.runtime.view.url?.absoluteString == url, "the shell moved to \(String(describing: w.runtime.view.url))")
            try require(DelegateProbe.failures.filter { $0.url.contains("example.invalid") }.isEmpty, "the network layer saw the cancelled navigation: \(DelegateProbe.failures)")
        }
        await gate("shell control: with the delegate overridden to allow, the navigation does reach the network layer (so the delegate is the barrier, not a CSP)") {
            DelegateProbe.forceAllow = true; defer { DelegateProbe.forceAllow = false }
            _ = try await js(w.runtime, "setTimeout(()=>{location.href='\(outside)control'},0);return 'scheduled';")
            try require(await settle({ !DelegateProbe.failures.filter { $0.url.contains("example.invalid/control") }.isEmpty }, 15), "forcing allow did not make WebKit attempt the load; the delegate may not be the only barrier. callbacks: \(DelegateProbe.hits.filter { $0.url.contains("example.invalid") }.map { $0.decision })")
            let failure = DelegateProbe.failures.first { $0.url.contains("example.invalid/control") }!
            print("DELEGATE CONTROL: forced allow -> network layer error \(failure.domain) \(failure.code) for \(failure.url)")
            // Put the shell back: that control navigation replaced the shell document, so this world is finished.
        }
        // The control run left the shell on an error page: a fresh world for the adapter.
        w.cleanup()
        DelegateProbe.reset()
        let a = try await AdapterWorld.make(store: ConsentToAnything(), prompter: nil); defer { a.cleanup() }
        try await a.seed()
        let picked = await a.select(); try require(picked == "ok", "adapter selection: \(picked)")
        await gate("adapter: the project's own load is decided by the action delegate and the response delegate (allow)") {
            try require(DelegateProbe.count("CanvasProjectAdapterInstance", DelegateProbe.action, url: "fdproject://app/", decision: "allow") >= 1, "no adapter action callback: \(DelegateProbe.hits.filter { $0.cls == "CanvasProjectAdapterInstance" })")
            try require(DelegateProbe.count("CanvasProjectAdapterInstance", DelegateProbe.response, url: "fdproject://app/", decision: "allow") >= 1, "no adapter response callback")
        }
        await gate("adapter: https and ftp navigations are cancelled by the delegate, and the page does not move") {
            let here = try await a.page("return location.href;")
            for target in [outside + "adapter", "ftp://example.invalid/adapter"] {
                let before = DelegateProbe.count("CanvasProjectAdapterInstance", DelegateProbe.action, url: target, decision: "cancel")
                _ = try await a.page("setTimeout(()=>{location.href=t},0);return 'scheduled';", ["t": target])
                try require(await settle { DelegateProbe.count("CanvasProjectAdapterInstance", DelegateProbe.action, url: target, decision: "cancel") > before }, "the delegate was never asked about \(target)")
            }
            try require(try await a.page("return location.href;") == here, "the adapter page moved")
            try require(DelegateProbe.failures.filter { $0.url.contains("example.invalid") }.isEmpty, "the network layer saw a cancelled navigation: \(DelegateProbe.failures)")
        }
        await gate("adapter control: with the delegate overridden to allow, the https navigation does reach the network layer") {
            DelegateProbe.forceAllow = true; defer { DelegateProbe.forceAllow = false }
            _ = try await a.page("setTimeout(()=>{location.href='\(outside)adapter-control'},0);return 'scheduled';")
            try require(await settle({ !DelegateProbe.failures.filter { $0.url.contains("example.invalid/adapter-control") }.isEmpty }, 15), "forcing allow did not make WebKit attempt the load")
            let failure = DelegateProbe.failures.first { $0.url.contains("example.invalid/adapter-control") }!
            print("DELEGATE CONTROL: adapter forced allow -> network layer error \(failure.domain) \(failure.code) for \(failure.url)")
        }
        a.cleanup()

        // 3. The snapshotter's loader and 4. the attachment picker, on the checked-in export fixture.
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath), fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("canvas-delegates-" + UUID().uuidString)
        try fm.createDirectory(at: work, withIntermediateDirectories: true); defer { try? fm.removeItem(at: work) }
        let folder = work.appendingPathComponent("export")
        try fm.copyItem(at: cwd.appendingPathComponent("Tests/CanvasWebKit/comp-export-sample"), to: folder)
        try fm.createDirectory(at: folder.appendingPathComponent("assets"), withIntermediateDirectories: true)
        try fm.copyItem(at: cwd.appendingPathComponent("Resources/Canvas/production/kit.css"), to: folder.appendingPathComponent("assets/kit.css"))
        await gate("snapshotter: loading an exported page is decided by the loader's delegate (allow)") {
            DelegateProbe.reset()
            let results = try await CanvasSnapshotter().render(folder: folder, screens: ["home"], viewports: ["phone"], to: work.appendingPathComponent("out"))
            try require(results.count == 1, "no snapshot")
            try require(DelegateProbe.count("Loader", DelegateProbe.action, url: "file://", decision: "allow") >= 1, "the snapshot loader's delegate was never called: \(DelegateProbe.hits)")
        }
        await gate("snapshotter: a page that redirects to https is cancelled by the loader's delegate, and the snapshot still completes") {
            // A script-less page can still navigate: meta refresh is not covered by the page's CSP.
            let page = folder.appendingPathComponent("home@phone.html")
            let html = try String(contentsOf: page, encoding: .utf8).replacingOccurrences(of: "<head>", with: "<head><meta http-equiv=\"refresh\" content=\"0;url=\(outside)snapshot\">")
            try Data(html.utf8).write(to: page)
            DelegateProbe.reset()
            _ = try await CanvasSnapshotter().render(folder: folder, screens: ["home"], viewports: ["phone"], to: work.appendingPathComponent("out2"))
            try require(await settle { DelegateProbe.count("Loader", DelegateProbe.action, url: outside + "snapshot", decision: "cancel") >= 1 }, "the loader's delegate never cancelled the redirect: \(DelegateProbe.hits.map { $0.url + "=" + $0.decision })")
            try require(DelegateProbe.failures.filter { $0.url.contains("example.invalid") }.isEmpty, "the network layer saw the redirect: \(DelegateProbe.failures)")
        }
        await gate("picker: both modes' loads are decided by the picker's preferences delegate, and an out-of-scope navigation is cancelled") {
            try fm.removeItem(at: folder); try fm.copyItem(at: cwd.appendingPathComponent("Tests/CanvasWebKit/comp-export-sample"), to: folder)
            try fm.createDirectory(at: folder.appendingPathComponent("assets"), withIntermediateDirectories: true)
            try fm.copyItem(at: cwd.appendingPathComponent("Resources/Canvas/production/kit.css"), to: folder.appendingPathComponent("assets/kit.css"))
            DelegateProbe.reset()
            let picker = CanvasAttachmentPicker { _, _ in }
            picker.folder = folder.standardizedFileURL
            let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: { let c = WKWebViewConfiguration(); c.websiteDataStore = .nonPersistent(); return c }())
            view.navigationDelegate = picker
            @MainActor func load() async throws {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    var done = false
                    picker.didFinish = { if !done { done = true; continuation.resume() } }
                    view.loadFileURL(folder.appendingPathComponent("home@phone.html"), allowingReadAccessTo: folder)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { if !done { done = true; continuation.resume(throwing: Failure(description: "page did not load")) } }
                }
            }
            _ = picker.configure(view, interactive: false); try await load()
            let readOnly = DelegateProbe.count("CanvasAttachmentPicker", DelegateProbe.actionPrefs, url: "file://", decision: "allow")
            try require(readOnly >= 1, "the picker's delegate was not called for a read-only load: \(DelegateProbe.hits)")
            _ = picker.configure(view, interactive: true); try await load()
            try require(DelegateProbe.count("CanvasAttachmentPicker", DelegateProbe.actionPrefs, url: "file://", decision: "allow") > readOnly, "the picker's delegate was not called for the interactive load")
            // Page JavaScript is on in this mode, so the page can navigate itself.
            _ = try? await view.callAsyncJavaScript("setTimeout(()=>{location.href='\(outside)picker'},0);return 1;", arguments: [:], in: nil, contentWorld: .page)
            try require(await settle { DelegateProbe.count("CanvasAttachmentPicker", DelegateProbe.actionPrefs, url: outside + "picker", decision: "cancel") >= 1 }, "the picker's delegate never cancelled the out-of-scope navigation: \(DelegateProbe.hits.map { $0.url + "=" + $0.decision })")
            try require(view.url?.isFileURL == true, "the picker's view left the folder: \(String(describing: view.url))")
        }
        print("DELEGATE COUNTERS (class, selector, decision): " + Dictionary(grouping: DelegateProbe.archive + DelegateProbe.hits, by: { "\($0.cls) \($0.selector) \($0.decision)" }).map { "\($0.key)=\($0.value.count)" }.sorted().joined(separator: " | "))
        if !failures.isEmpty { throw Failure(description: "\(failures.count) delegate gate(s) failed: " + failures.joined(separator: "; ")) }
        print("DELEGATES PASS: every navigation delegate was called and cancelled out-of-scope navigation itself; os \(ProcessInfo.processInfo.operatingSystemVersionString); build note: \(sdk)")
    }
}
