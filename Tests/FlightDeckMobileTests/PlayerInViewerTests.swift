import FleetKit
import WebKit
import XCTest
@testable import FlightDeckMobile

/// The exported canvas player, inside the phone viewer's own pieces on a real iOS WKWebView: `VisualSchemeHandler` (resolve, and the CSP it
/// sends on every response), `VisualWebConfig.makeConfiguration` (the non-persistent store, the document-start lockdown script, the content rule
/// list) and `VisualWebConfig.decide(_:in:_:)`. The viewer's navigation delegate is a private type inside `VisualWebView`, so this test's delegate
/// calls the very same `decide` (the rule plus the child-frame presence check) and logs what it was asked and answered; no new windows.
///
/// The revision is opened the way the viewer opens it: `VisualViewerModel.entryPath(in:)` and `entryURL` choose the page from the revision's file
/// list (the export sits under `export/`, as V1/V2 write it), and the state and size switches are the URL's fragment and query.
///
/// The export is `Fixtures/player-export/export`, written by the real exporter (`engine.exportCheckpoint(id, { player })`, engine
/// canvas-engine-1+recovery-1.3.1; static pages, player files, `index.html` and assets) from the comp in `Resources/Canvas/browser/player-fixture.ts`: screens home (entry), settings, about; viewports
/// phone (default) and desktop; a Button with `navigate`; a TextField whose captured value is "Grace"; and a ManagedHTML node on `about`.
/// This is an evidence test: it ran green when written, there was no RED.
@MainActor
final class PlayerInViewerTests: XCTestCase {
    private let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private let id = "flow", revision = 7
    private var cacheDir: URL!

    override func setUpWithError() throws { cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("player-viewer-" + UUID().uuidString) }
    override func tearDown() { try? FileManager.default.removeItem(at: cacheDir) }

    @MainActor private final class Delegate: NSObject, WKNavigationDelegate, WKUIDelegate {
        var done: CheckedContinuation<Void, Error>?
        /// Every navigation decision the viewer's rule was asked for: URL, whether it is the main frame, and the answer.
        var decisions: [String] = []
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done?.resume(); done = nil }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { done?.resume(throwing: error); done = nil }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { done?.resume(throwing: error); done = nil }
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            // Exactly the app's decision: the navigation rule, and for a child frame the isolated-world presence check (any error cancels it).
            let url = navigationAction.request.url, kind = navigationAction.targetFrame?.isMainFrame == false ? "subframe" : "main"
            VisualWebConfig.decide(navigationAction, in: webView) { [weak self] allowed in
                self?.decisions.append("\(kind) \(url?.absoluteString.prefix(60) ?? "nil") -> \(allowed ? "allow" : "cancel")")
                decisionHandler(allowed ? .allow : .cancel)
            }
        }
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
    }

    /// Writes the export into a `VisualCache` as the phone holds it, and opens `url` in a web view built the way the viewer builds it.
    private func open(query: String?, fragment: String?, size: CGSize = CGSize(width: 390, height: 844)) async throws -> (WKWebView, Delegate) {
        let source = repo.appendingPathComponent("Tests/FlightDeckMobileTests/Fixtures/player-export")
        let paths = try FileManager.default.subpathsOfDirectory(atPath: source.path).filter { var dir: ObjCBool = false; FileManager.default.fileExists(atPath: source.appendingPathComponent($0).path, isDirectory: &dir); return !dir.boolValue }.sorted()
        let cache = VisualCache(directory: cacheDir)
        var files: [WireVisualFile] = []
        for path in paths {
            let data = try Data(contentsOf: source.appendingPathComponent(path)), sha = VisualCache.sha256Hex(data)
            XCTAssertTrue(cache.store(data, for: VisualKey(visualID: id, revision: revision, path: path), sha256: sha), path)
            files.append(WireVisualFile(path: path, size: Int64(data.count), sha256: sha))
        }
        // The viewer's own entry choice, not a hand-written player URL.
        let model = VisualViewerModel(intake: UUID(), ref: WireVisualRef(id: id, revision: revision, files: files), state: fragment, loader: nil)
        model.state = fragment; model.size = query?.replacingOccurrences(of: "size=", with: "")
        XCTAssertEqual(model.entryURL?.path, "/r7/export/index.html", "the model's own entry URL names the player page")
        XCTAssertEqual(VisualViewerModel.entryPath(in: files), "export/index.html", "the viewer opens the player, not the first page by name (\(paths.filter { $0.hasSuffix(".html") }.joined(separator: ", ")))")
        XCTAssertEqual(paths.filter { $0.hasSuffix(".html") }.sorted().first, "export/about@desktop.html", "without index.html the first page by name would have been a static screen")
        let handler = VisualSchemeHandler(cache: cache, visualID: id, revision: revision, files: files)
        let rules = await VisualWebConfig.compileRules()
        XCTAssertNotNil(rules, "the viewer fails closed without its content rules")
        let config = VisualWebConfig.makeConfiguration(handler: handler, rules: rules)
        // Test instrumentation only, added after the viewer's own configuration: collect every CSP violation and script error the page raises.
        config.userContentController.addUserScript(WKUserScript(source: """
            window.__violations = []; window.__errors = [];
            document.addEventListener('securitypolicyviolation', e => window.__violations.push(e.violatedDirective + ' ' + e.blockedURI), true);
            window.addEventListener('error', e => window.__errors.push(String(e.message)));
            """, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let view = WKWebView(frame: CGRect(origin: .zero, size: size), configuration: config)
        let delegate = Delegate(); view.navigationDelegate = delegate; view.uiDelegate = delegate
        let url = try XCTUnwrap(model.entryURL)
        XCTAssertEqual(url.absoluteString, "fdvisual://flow/r7/export/index.html" + (query.map { "?" + $0 } ?? "") + (fragment.map { "#" + $0 } ?? ""))
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in delegate.done = c; view.load(URLRequest(url: url)) }
        return (view, delegate)
    }
    private func js(_ view: WKWebView, _ script: String) async throws -> Any? { try await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page) }
    private func string(_ view: WKWebView, _ expression: String) async throws -> String? { try await js(view, "return String(" + expression + ")") as? String }
    private func colourCount(_ view: WKWebView, _ rect: CGRect) async throws -> Int {
        let config = WKSnapshotConfiguration(); config.rect = rect
        let image = try await view.takeSnapshot(configuration: config)
        guard let cg = image.cgImage, let data = cg.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return -1 }
        var seen = Set<UInt32>(); let bpp = cg.bitsPerPixel / 8
        for y in 0..<cg.height { for x in 0..<cg.width { let o = y * cg.bytesPerRow + x * bpp; seen.insert(UInt32(bytes[o]) << 16 | UInt32(bytes[o + 1]) << 8 | UInt32(bytes[o + 2])) } }
        return seen.count
    }
    private func waitFor(_ view: WKWebView, _ condition: String, _ message: String, line: UInt = #line) async throws {
        for _ in 0..<100 { if (try await js(view, "return !!(" + condition + ")") as? Bool) == true { return }; try await Task.sleep(nanoseconds: 50_000_000) }
        XCTFail("never became true: \(message) [\(condition)]", line: line)
    }

    func testThePlayerRunsInsideTheViewersOwnPiecesAndFollowsItsFlows() async throws {
        let (view, delegate) = try await open(query: "size=desktop", fragment: "settings", size: CGSize(width: 1100, height: 800))
        try await waitFor(view, "document.body.dataset.fdScreen", "the player drew")
        var log: [String] = []
        func note(_ line: String) { log.append(line); print("PLAYER-IN-VIEWER: " + line) }

        // 1. The requested screen and viewport.
        let screen = try await string(view, "document.body.dataset.fdScreen"), viewport = try await string(view, "document.body.dataset.fdViewport")
        let width = try await string(view, "document.body.getBoundingClientRect().width")
        XCTAssertEqual(screen, "settings"); XCTAssertEqual(viewport, "desktop"); XCTAssertEqual(width, "1000")
        note("viewer entry fdvisual://flow/r7/export/index.html?size=desktop#settings -> screen=\(screen ?? "nil") viewport=\(viewport ?? "nil") body width=\(width ?? "nil")")
        let hidden = try await string(view, "getComputedStyle(document.querySelector('[data-node-id=home-go]')).display")
        XCTAssertEqual(hidden, "none", "the entry screen is not shown")
        let title = try await string(view, "document.title"); XCTAssertEqual(title, "Settings (desktop)")

        // 2. The pinned kit stylesheet and the player script both came through the scheme handler.
        let sheets = try await string(view, "[...document.styleSheets].filter(s => s.href && s.href.startsWith('fdvisual://flow/r7/export/assets/kit.css')).length")
        XCTAssertEqual(sheets, "1", "kit.css applied from fdvisual")
        let radius = try await string(view, "parseFloat(getComputedStyle(document.querySelector('[data-node-id=settings-back]')).borderTopLeftRadius) > 0")
        XCTAssertEqual(radius, "true")
        // The comp is in the top frame, on screen and hit-testable: the element at the Back button's centre is the button.
        let top = try await string(view, "(() => { const b = document.querySelector('[data-node-id=settings-back]'), r = b.getBoundingClientRect(); const hit = document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2); return window === window.top && r.width > 10 && r.height > 10 && (hit === b || b.contains(hit)); })()")
        XCTAssertEqual(top, "true", "the comp's controls are drawn and hit-testable in the top frame")

        // 3. The captured TextField value is shown, and typing is local.
        let field = "document.querySelector('[data-node-id=settings-name]')"
        let captured = try await string(view, field + ".value"); XCTAssertEqual(captured, "Grace")
        _ = try await js(view, "const f=\(field); f.focus(); f.value='Hopper'; f.dispatchEvent(new Event('input',{bubbles:true})); return 1")
        let typed = try await string(view, field + ".value"); XCTAssertEqual(typed, "Hopper")
        note("TextField shows captured value \(captured ?? "nil"); typing -> \(typed ?? "nil")")

        // 4. A real click event on the navigate Button changes the hash and the screen.
        _ = try await js(view, "document.querySelector('[data-node-id=settings-back]').dispatchEvent(new MouseEvent('click',{bubbles:true,cancelable:true})); return 1")
        try await waitFor(view, "document.body.dataset.fdScreen === 'home'", "the click navigated")
        let hash = try await string(view, "location.hash"), after = try await string(view, "document.body.dataset.fdScreen")
        XCTAssertEqual(hash, "#home"); XCTAssertEqual(after, "home")
        let stillDesktop = try await string(view, "document.body.dataset.fdViewport"); XCTAssertEqual(stillDesktop, "desktop", "navigation keeps ?size")
        note("click on settings-back -> location.hash=\(hash ?? "nil") screen=\(after ?? "nil") viewport=\(stillDesktop ?? "nil")")

        // 5. Typed text survives going to another screen and back (page-local state), and a hash change is followed.
        _ = try await js(view, "location.hash='#settings'; return 1")
        try await waitFor(view, "document.body.dataset.fdScreen === 'settings'", "hashchange followed")
        let kept = try await string(view, field + ".value"); XCTAssertEqual(kept, "Hopper")
        note("hashchange to #settings followed; typed value kept = \(kept ?? "nil")")

        // 6. An unknown screen falls back to the entry screen.
        _ = try await js(view, "location.hash='#nope'; return 1")
        try await waitFor(view, "document.body.dataset.fdScreen === 'home'", "unknown screen -> entry")
        note("#nope -> screen=home (entry)")

        // 6b. A reload resets the typed value to the captured one: nothing was kept anywhere.
        _ = try await js(view, "location.hash='#settings'; return 1")
        try await waitFor(view, "document.body.dataset.fdScreen === 'settings'", "settings again")
        let beforeReload = try await string(view, field + ".value"); XCTAssertEqual(beforeReload, "Hopper")
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in delegate.done = c; view.reload() }
        try await waitFor(view, "document.body.dataset.fdScreen === 'settings'", "reloaded on the same screen")
        let afterReload = try await string(view, field + ".value"); XCTAssertEqual(afterReload, "Grace", "a reload resets the input to the captured value")
        let storage = try await string(view, "localStorage.length + ':' + sessionStorage.length + ':' + document.cookie.length")
        XCTAssertEqual(storage, "0:0:0")
        note("reload: typed \(beforeReload ?? "nil") -> \(afterReload ?? "nil"); storage entries local:session:cookie = \(storage ?? "nil")")
        _ = try await js(view, "location.hash='#home'; return 1")
        try await waitFor(view, "document.body.dataset.fdScreen === 'home'", "home again")

        // 7. Frames: look at every screen, then the one with the ManagedHTML node.
        _ = try await js(view, "location.hash='#about'; return 1")
        try await waitFor(view, "document.body.dataset.fdScreen === 'about'", "about shown")
        let frames = try await string(view, "JSON.stringify([...document.querySelectorAll('iframe')].map(f => ({sandbox: f.getAttribute('sandbox'), srcdoc: f.hasAttribute('srcdoc'), src: f.hasAttribute('src'), names: f.getAttributeNames().sort()})))")
        let shape = try await string(view, "[...document.querySelectorAll('iframe')].every(f => f.getAttribute('sandbox') === '' && f.hasAttribute('srcdoc') && !['src','allow','allowfullscreen','name','csp'].some(a => f.hasAttribute(a)))")
        XCTAssertEqual(shape, "true", "every frame is <iframe sandbox=\"\" srcdoc> and nothing else: \(frames ?? "nil")")
        let count = try await string(view, "document.querySelectorAll('iframe').length"); XCTAssertEqual(count, "1")
        let other = try await string(view, "document.querySelectorAll('object, embed, frame, frameset, applet').length"); XCTAssertEqual(other, "0")
        let contentWindow = try await string(view, "typeof document.querySelector('iframe').contentWindow")
        note("frames: \(frames ?? "nil"); other frame-like elements: \(other ?? "nil"); typeof iframe.contentWindow under the lockdown: \(contentWindow ?? "nil")")
        XCTAssertEqual(contentWindow, "undefined", "the lockdown removed contentWindow, and the player never touches it")
        try await Task.sleep(nanoseconds: 700_000_000)
        let subframe = delegate.decisions.filter { $0.hasPrefix("subframe") }
        XCTAssertFalse(subframe.isEmpty, "the child frame's load was decided")
        XCTAssertTrue(subframe.allSatisfy { $0.hasPrefix("subframe about:srcdoc -> allow") }, "the srcdoc frame is admitted as a subframe: \(subframe)")
        note("navigation decisions for subframes: \(subframe.isEmpty ? "none asked" : subframe.joined(separator: " | "))")
        let height = try await string(view, "document.querySelector('iframe').getBoundingClientRect().height")
        note("ManagedHTML frame box height: \(height ?? "nil")")
        // Did the managed markup ("managed content") draw? The lockdown hides the frame's document, so look at its pixels: more than one colour in the
        // frame's box means text was drawn; one colour is a blank frame.
        let box = try await string(view, "(() => { const r = document.querySelector('iframe').getBoundingClientRect(); return [r.x, r.y, r.width, r.height].join(','); })()")
        let q = (box ?? "").split(separator: ",").compactMap { Double($0) }
        let colours = try await colourCount(view, CGRect(x: q[0], y: q[1], width: q[2], height: q[3]))
        // Control: the same measurement on a control that certainly drew (the Back button) must see more than one colour.
        let backBox = try await string(view, "(() => { const r = document.querySelector('[data-node-id=about-back]').getBoundingClientRect(); return [r.x, r.y, r.width, r.height].join(','); })()")
        let b = (backBox ?? "").split(separator: ",").compactMap { Double($0) }
        let control = try await colourCount(view, CGRect(x: b[0], y: b[1], width: b[2], height: b[3]))
        XCTAssertGreaterThan(control, 1, "the pixel probe can see drawn content")
        XCTAssertGreaterThan(colours, 1, "the ManagedHTML content draws inside the admitted frame (a blank frame is one colour)")
        note("ManagedHTML frame pixels: \(colours) distinct colours (1 = blank, more = drawn); control (Back button) \(control)")
        let errorsAfterFrame = try await string(view, "JSON.stringify(window.__errors)"); XCTAssertEqual(errorsAfterFrame, "[]")
        // The player itself is still alive after the frame was decided.
        _ = try await js(view, "document.querySelector('[data-node-id=about-back]').dispatchEvent(new MouseEvent('click',{bubbles:true,cancelable:true})); return 1")
        try await waitFor(view, "document.body.dataset.fdScreen === 'home'", "the player still navigates")

        // 8. No policy violation, no script error, and nothing outside fdvisual was asked for.
        let violations = try await string(view, "JSON.stringify(window.__violations)"), errors = try await string(view, "JSON.stringify(window.__errors)")
        XCTAssertEqual(violations, "[]", "no CSP violation"); XCTAssertEqual(errors, "[]", "no script error")
        // WebKit lists no resource-timing entries for a custom scheme, so the evidence for "nothing else was asked for" is the navigation rule's log,
        // the content rule list (every non-fdvisual load is blocked) and the page having run from player.js and kit.css, which only the handler serves.
        let resources = try await string(view, "JSON.stringify(performance.getEntriesByType('resource').map(r => r.name).sort())")
        let outside = delegate.decisions.filter { !$0.contains("fdvisual://") && !$0.contains("about:") }
        XCTAssertEqual(outside, [], "no navigation to another scheme was even attempted")
        note("CSP violations: \(violations ?? "nil"); script errors: \(errors ?? "nil"); resource loads: \(resources ?? "nil")")
        note("all navigation decisions: \(delegate.decisions.joined(separator: " | "))")
        let attachment = XCTAttachment(string: log.joined(separator: "\n")); attachment.name = "player-in-viewer"; attachment.lifetime = .keepAlways; add(attachment)
    }

    func testTheDefaultOpenIsTheEntryScreenAtTheFirstViewport() async throws {
        let (view, _) = try await open(query: nil, fragment: nil)
        try await waitFor(view, "document.body.dataset.fdScreen", "the player drew")
        let screen = try await string(view, "document.body.dataset.fdScreen"), viewport = try await string(view, "document.body.dataset.fdViewport")
        XCTAssertEqual(screen, "home"); XCTAssertEqual(viewport, "phone")
        let width = try await string(view, "document.body.getBoundingClientRect().width"); XCTAssertEqual(width, "390")
        let bad = try await open(query: "size=huge", fragment: "elsewhere")
        try await waitFor(bad.0, "document.body.dataset.fdScreen", "the player drew")
        let badScreen = try await string(bad.0, "document.body.dataset.fdScreen"), badViewport = try await string(bad.0, "document.body.dataset.fdViewport")
        XCTAssertEqual(badScreen, "home"); XCTAssertEqual(badViewport, "phone")
        print("PLAYER-IN-VIEWER: default open -> \(screen ?? "nil")@\(viewport ?? "nil"); unknown screen and size -> \(badScreen ?? "nil")@\(badViewport ?? "nil")")
    }
}
