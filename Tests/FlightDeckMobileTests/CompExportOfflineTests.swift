import WebKit
import XCTest

/// The phone shows a comp from an `export-checkpoint` bundle: static pages next to the pinned kit stylesheet, loaded from
/// disk with no engine, no script and no network. Until this passes on an iOS WKWebView the phone shows snapshots only.
///
/// The bundle is the checked-in export the macOS WebKit harness renders (made by the real engine over the production kit,
/// `Resources/Canvas/test/fixtures/make-comp-export.ts`), with `production/kit.css` placed in `assets/` as the export does.
/// It is copied into the app's own temporary folder first, as a phone would hold it, and read through `loadFileURL`
/// scoped to that folder. Switching state and size is loading the matching page.
@MainActor
final class CompExportOfflineTests: XCTestCase {
    private var folder: URL!
    private let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("comp-export-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.copyItem(at: repo.appendingPathComponent("Tests/CanvasWebKit/comp-export-sample"), to: folder)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("assets"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: repo.appendingPathComponent("Resources/Canvas/production/kit.css"), to: folder.appendingPathComponent("assets/kit.css"))
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    @MainActor private final class Loader: NSObject, WKNavigationDelegate {
        var done: CheckedContinuation<Void, Error>?
        var navigations: [URL] = []
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done?.resume(); done = nil }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { done?.resume(throwing: error); done = nil }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { done?.resume(throwing: error); done = nil }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            if let url = action.request.url { navigations.append(url) }
            decisionHandler(.allow)
        }
    }
    private func open(_ page: String, size: CGSize) async throws -> (WKWebView, Loader) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(origin: .zero, size: size), configuration: configuration)
        let loader = Loader(); view.navigationDelegate = loader
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            loader.done = continuation
            view.loadFileURL(folder.appendingPathComponent(page), allowingReadAccessTo: folder)
        }
        return (view, loader)
    }
    private func expect(_ view: WKWebView, _ script: String, equals expected: Double, _ message: String = "", line: UInt = #line) async throws {
        let actual = try await number(view, script); XCTAssertEqual(actual, expected, message, line: line)
    }
    private func expect(_ view: WKWebView, _ script: String, greaterThan floor: Double, _ message: String = "", line: UInt = #line) async throws {
        let actual = try await number(view, script); XCTAssertGreaterThan(actual, floor, message, line: line)
    }
    private func string(_ view: WKWebView, _ script: String) async throws -> String? { try await view.callAsyncJavaScript("return " + script, arguments: [:], in: nil, contentWorld: .defaultClient) as? String }
    private func number(_ view: WKWebView, _ script: String) async throws -> Double { (try await view.callAsyncJavaScript("return " + script, arguments: [:], in: nil, contentWorld: .defaultClient) as? NSNumber)?.doubleValue ?? -1 }

    func testAnExportedPageRendersOfflineWithThePinnedKitAndNoScript() async throws {
        let (view, loader) = try await open("home@phone.html", size: CGSize(width: 390, height: 844))
        let ready = try await string(view, "document.fonts.ready.then(() => document.fonts.status + ':' + document.readyState)")
        XCTAssertEqual(ready, "loaded:complete")
        try await expect(view, "document.scripts.length", equals: 0, "the page carries no script")
        try await expect(view, "document.querySelectorAll('link[rel=stylesheet]').length", equals: 1)
        try await expect(view, "[...document.querySelectorAll('link[rel=stylesheet]')].filter(l => l.sheet).length", equals: 1, "the pinned kit stylesheet applied from assets/kit.css")
        let label = try await string(view, "document.querySelector('[data-node-id=home-go]').textContent"); XCTAssertEqual(label, "Continue")
        // Only the pinned kit gives a kit button its rounded, padded box.
        try await expect(view, "parseFloat(getComputedStyle(document.querySelector('[data-node-id=home-go]')).borderTopLeftRadius)", greaterThan: 0)
        try await expect(view, "document.querySelector('[data-node-id=home-go]').getBoundingClientRect().height", greaterThan: 10)
        try await expect(view, "document.body.getBoundingClientRect().width", equals: 390, "the page is its viewport wide")
        try await expect(view, "document.querySelectorAll('[data-node-id=settings-name]').length", equals: 0, "one screen per page")
        // Offline: the stylesheet came from a file inside the bundle, the markup names no remote URL, and nothing navigated off disk.
        // (WebKit lists no `resource` entries for file loads, so this is evidence from the page, not a network cut.)
        let href = try await string(view, "document.querySelector('link[rel=stylesheet]').href"); XCTAssertTrue(href?.hasPrefix("file://") == true && href?.hasSuffix("/assets/kit.css") == true, "\(href ?? "nil")")
        let remote = try await string(view, "/https?:|\\/\\//.test(document.documentElement.outerHTML.replace(/<!doctype[^>]*>/i, '')) ? 'remote' : 'none'"); XCTAssertEqual(remote, "none")
        XCTAssertFalse(loader.navigations.isEmpty, "the navigation delegate saw the load")
        XCTAssertTrue(loader.navigations.allSatisfy { $0.isFileURL })
        let policy = try await string(view, "document.querySelector('meta[http-equiv=Content-Security-Policy]').content") ?? ""
        XCTAssertTrue(policy.contains("default-src 'none'") && policy.contains("script-src 'none'"), policy)
        // The picture is not blank.
        let image = try await view.takeSnapshot(configuration: WKSnapshotConfiguration())
        XCTAssertGreaterThan(image.size.width, 100)
        let png = try XCTUnwrap(image.pngData()); XCTAssertGreaterThan(png.count, 5_000, "a blank page compresses to far less")
    }
    func testChangingStateAndSizeIsLoadingTheMatchingPage() async throws {
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("checkpoint.json"))) as? [String: Any]
        let pages = try XCTUnwrap(manifest?["pages"] as? [String: String])
        XCTAssertEqual(Set(pages.keys), ["home@phone", "home@desktop", "settings@phone", "settings@desktop"])
        let (settings, _) = try await open(try XCTUnwrap(pages["settings@phone"]), size: CGSize(width: 390, height: 844))
        try await expect(settings, "document.querySelectorAll('[data-node-id=settings-name]').length", equals: 1)
        let value = try await string(settings, "document.querySelector('[data-node-id=settings-name]').value"); XCTAssertEqual(value, "Ada")
        try await expect(settings, "document.querySelectorAll('[data-node-id=home-go]').length", equals: 0)
        let (desktop, _) = try await open(try XCTUnwrap(pages["home@desktop"]), size: CGSize(width: 1000, height: 700))
        try await expect(desktop, "document.body.getBoundingClientRect().width", equals: 1000, "another size is another page")
    }
}
