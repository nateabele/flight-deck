import FleetKit
import WebKit
import XCTest
@testable import FlightDeckMobile

/// The exported canvas player, inside the phone viewer's own pieces on a real iOS WKWebView: `VisualSchemeHandler` (resolve, and the CSP it
/// sends on every response), `VisualWebConfig.makeConfiguration` (the non-persistent store, the document-start lockdown script, the content rule
/// list) and `VisualSchemeHandler.allowsNavigation`. The viewer's navigation delegate is a private type inside `VisualWebView`, so this test
/// implements the same one-line decision (`allowsNavigation ? .allow : .cancel`, no new windows) and logs what it was asked.
///
/// The export is `Fixtures/player-export`, written by the real exporter (`engine.exportCheckpoint(id, { player })`, engine
/// canvas-engine-1+recovery-1.3.0) from the comp in `Resources/Canvas/browser/player-fixture.ts`: screens home (entry), settings, about; viewports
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
            let url = navigationAction.request.url, allowed = VisualSchemeHandler.allowsNavigation(to: url)
            decisions.append("\(navigationAction.targetFrame?.isMainFrame == false ? "subframe" : "main") \(url?.absoluteString.prefix(60) ?? "nil") -> \(allowed ? "allow" : "cancel")")
            decisionHandler(allowed ? .allow : .cancel)
        }
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
    }

    /// Writes the export into a `VisualCache` as the phone holds it, and opens `url` in a web view built the way the viewer builds it.
    private func open(query: String?, fragment: String?, size: CGSize = CGSize(width: 390, height: 844)) async throws -> (WKWebView, Delegate) {
        let source = repo.appendingPathComponent("Tests/FlightDeckMobileTests/Fixtures/player-export")
        let paths = ["player.html", "player.js", "document.json", "assets/kit.css"]
        let cache = VisualCache(directory: cacheDir)
        var files: [WireVisualFile] = []
        for path in paths {
            let data = try Data(contentsOf: source.appendingPathComponent(path)), sha = VisualCache.sha256Hex(data)
            XCTAssertTrue(cache.store(data, for: VisualKey(visualID: id, revision: revision, path: path), sha256: sha), path)
            files.append(WireVisualFile(path: path, size: Int64(data.count), sha256: sha))
        }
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
        let url = VisualSchemeHandler.url(visualID: id, revision: revision, path: "player.html", fragment: fragment, query: query)
        XCTAssertEqual(url.absoluteString, "fdvisual://flow/r7/player.html" + (query.map { "?" + $0 } ?? "") + (fragment.map { "#" + $0 } ?? ""))
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in delegate.done = c; view.load(URLRequest(url: url)) }
        return (view, delegate)
    }
    private func js(_ view: WKWebView, _ script: String) async throws -> Any? { try await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page) }
    private func string(_ view: WKWebView, _ expression: String) async throws -> String? { try await js(view, "return String(" + expression + ")") as? String }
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
        note("opened fdvisual://flow/r7/player.html?size=desktop#settings -> screen=\(screen ?? "nil") viewport=\(viewport ?? "nil") body width=\(width ?? "nil")")
        let hidden = try await string(view, "getComputedStyle(document.querySelector('[data-node-id=home-go]')).display")
        XCTAssertEqual(hidden, "none", "the entry screen is not shown")
        let title = try await string(view, "document.title"); XCTAssertEqual(title, "Settings (desktop)")

        // 2. The pinned kit stylesheet and the player script both came through the scheme handler.
        let sheets = try await string(view, "[...document.styleSheets].filter(s => s.href && s.href.startsWith('fdvisual://flow/r7/assets/kit.css')).length")
        XCTAssertEqual(sheets, "1", "kit.css applied from fdvisual")
        let radius = try await string(view, "parseFloat(getComputedStyle(document.querySelector('[data-node-id=settings-back]')).borderTopLeftRadius) > 0")
        XCTAssertEqual(radius, "true")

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
        note("navigation decisions for subframes: \(subframe.isEmpty ? "none asked" : subframe.joined(separator: " | "))")
        let height = try await string(view, "document.querySelector('iframe').getBoundingClientRect().height")
        note("ManagedHTML frame box height: \(height ?? "nil")")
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
