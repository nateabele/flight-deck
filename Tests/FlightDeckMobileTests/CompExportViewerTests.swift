import FleetKit
import WebKit
import XCTest
@testable import FlightDeckMobile

/// P2b spike item 4, on the phone as shipped: a canvas `export-checkpoint` bundle, held in the phone's hash-checked cache and
/// served only through `fdvisual:` by the viewer's `VisualSchemeHandler`, in a web view built by `VisualWebConfig` (its CSP,
/// content rule list, lockdown script and non-persistent store). The bundle is the checked-in export the real engine made
/// (`Tests/CanvasWebKit/comp-export-sample`), with `production/kit.css` in `assets/` as the export writes it, placed under
/// `export/` as a comp revision stores it. Switching state and size is opening another page.
@MainActor
final class CompExportViewerTests: XCTestCase {
    private let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private var dir: URL!
    override func tearDown() async throws { if let dir { try? FileManager.default.removeItem(at: dir) } }

    private final class Loader: NSObject, WKNavigationDelegate {
        var done: CheckedContinuation<Void, Error>?
        var cancelled: [URL] = []
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done?.resume(); done = nil }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { done?.resume(throwing: error); done = nil }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { done?.resume(throwing: error); done = nil }
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            let allowed = VisualSchemeHandler.allowsNavigation(to: navigationAction.request.url, targetIsMainFrame: navigationAction.targetFrame?.isMainFrame)
            if !allowed, let url = navigationAction.request.url { cancelled.append(url) }
            decisionHandler(allowed ? .allow : .cancel)
        }
    }

    /// The bundle's files as a comp revision lists them, stored in a fresh cache.
    private func revision() throws -> (VisualSchemeHandler, [WireVisualFile]) {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("comp-viewer-\(UUID())", isDirectory: true)
        let cache = VisualCache(directory: dir, budget: 10_000_000)
        let sample = repo.appendingPathComponent("Tests/CanvasWebKit/comp-export-sample")
        var bytes: [String: Data] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: sample.path) {
            bytes["export/\(name)"] = try Data(contentsOf: sample.appendingPathComponent(name))
        }
        bytes["export/assets/kit.css"] = try Data(contentsOf: repo.appendingPathComponent("Resources/Canvas/production/kit.css"))
        bytes["canvas.ref.json"] = Data("{}".utf8)
        var files: [WireVisualFile] = []
        for (path, data) in bytes.sorted(by: { $0.key < $1.key }) {
            let sha = VisualCache.sha256Hex(data)
            XCTAssertTrue(cache.store(data, for: VisualKey(visualID: "comp", revision: 1, path: path), sha256: sha))
            files.append(WireVisualFile(path: path, size: Int64(data.count), sha256: sha))
        }
        return (VisualSchemeHandler(cache: cache, visualID: "comp", revision: 1, files: files), files)
    }

    private func open(_ url: URL, handler: VisualSchemeHandler, size: CGSize) async throws -> (WKWebView, Loader) {
        let rules = await VisualWebConfig.compileRules()
        XCTAssertNotNil(rules, "the viewer never opens without its rule list")
        let view = WKWebView(frame: CGRect(origin: .zero, size: size), configuration: VisualWebConfig.makeConfiguration(handler: handler, rules: rules))
        let loader = Loader(); view.navigationDelegate = loader
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in loader.done = c; view.load(URLRequest(url: url)) }
        return (view, loader)
    }
    private func js(_ view: WKWebView, _ script: String) async throws -> Any? {
        try await view.callAsyncJavaScript("return " + script, arguments: [:], in: nil, contentWorld: .defaultClient)
    }

    func testTheViewerOpensTheChosenStateAndSizesPageOfACompsStoredExport() throws {
        let (_, files) = try revision()
        let ref = WireVisualRef(id: "comp", revision: 1, kinds: ["comp.screen"], states: ["home", "settings"], sizes: ["phone", "desktop"], files: files)
        let model = VisualViewerModel(intake: UUID(), ref: ref, state: "settings", loader: nil)
        XCTAssertFalse(model.isComp, "without the comps flag a comp is any other visual")
        model.comps = true
        XCTAssertTrue(model.isComp)
        XCTAssertEqual(model.entryURL?.path, "/r1/export/settings@phone.html")
        XCTAssertEqual(model.entryURL?.absoluteString, "fdvisual://comp/r1/export/settings@phone.html")
        model.size = "desktop"
        XCTAssertEqual(model.entryURL?.path, "/r1/export/settings@desktop.html")
        model.state = "nope"
        XCTAssertEqual(model.entryURL?.path, "/r1/export/home@desktop.html", "an unknown state falls back to the default screen at the chosen size")
        // The inline card goes live through the same entry, the state's own page, never a snapshot file.
        XCTAssertEqual(VisualLiveEntry.url(for: ref, state: "settings", size: "phone", comps: true)?.absoluteString, "fdvisual://comp/r1/export/settings@phone.html")
        XCTAssertFalse(VisualLoader.liveFiles(ref)?.contains { $0.path.hasPrefix("snapshot") } ?? true, "the card fetches no picture")
        XCTAssertTrue(CompExportPage.allowed(detail: WireIntakeDetail(etag: "", project: UUID(), summary: .init(id: UUID(), title: "", state: "", needsAttention: false, createdAt: Date()),
                                                                      intent: "", servedAt: Date(), comps: true)))
        XCTAssertFalse(CompExportPage.allowed(detail: nil))
    }

    func testACompsExportRendersOfflineInTheLockedDownViewerWithThePinnedKit() async throws {
        let (handler, _) = try revision()
        let url = VisualSchemeHandler.url(visualID: "comp", revision: 1, path: "export/home@phone.html")
        let (view, loader) = try await open(url, handler: handler, size: CGSize(width: 390, height: 844))
        let ready = try await js(view, "document.fonts.ready.then(() => document.fonts.status + ':' + document.readyState)") as? String
        XCTAssertEqual(ready, "loaded:complete")
        let label = try await js(view, "document.querySelector('[data-node-id=home-go]').textContent") as? String
        XCTAssertEqual(label, "Continue")
        let sheets = (try await js(view, "[...document.querySelectorAll('link[rel=stylesheet]')].filter(l => l.sheet).length") as? NSNumber)?.intValue
        XCTAssertEqual(sheets, 1, "the pinned kit stylesheet loaded through fdvisual: under the page's own CSP and the viewer's")
        let radius = (try await js(view, "parseFloat(getComputedStyle(document.querySelector('[data-node-id=home-go]')).borderTopLeftRadius)") as? NSNumber)?.doubleValue
        XCTAssertGreaterThan(radius ?? 0, 0, "only the kit gives a kit button its rounded box")
        let width = (try await js(view, "document.body.getBoundingClientRect().width") as? NSNumber)?.doubleValue
        XCTAssertEqual(width, 390)
        let href = try await js(view, "document.querySelector('link[rel=stylesheet]').href") as? String
        XCTAssertEqual(href, "fdvisual://comp/r1/export/assets/kit.css")
        XCTAssertTrue(loader.cancelled.isEmpty, "\(loader.cancelled)")
        let image = try await view.takeSnapshot(configuration: WKSnapshotConfiguration())
        XCTAssertGreaterThan(try XCTUnwrap(image.pngData()).count, 5_000, "a blank page compresses to far less")

        let settings = VisualSchemeHandler.url(visualID: "comp", revision: 1, path: "export/settings@desktop.html")
        let (other, _) = try await open(settings, handler: handler, size: CGSize(width: 1000, height: 700))
        let value = try await js(other, "document.querySelector('[data-node-id=settings-name]').value") as? String
        XCTAssertEqual(value, "Ada")
        let wide = (try await js(other, "document.body.getBoundingClientRect().width") as? NSNumber)?.doubleValue
        XCTAssertEqual(wide, 1000)
    }
}
