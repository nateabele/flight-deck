import CryptoKit
import FleetKit
import WebKit
import XCTest
@testable import FlightDeckMobile

/// A diagram on the phone is the live Mermaid page (wave 2 stream B), never its snapshot: the
/// handler builds the shared page shell from the cached `diagram.mmd` and serves the bundled,
/// hash-checked library under a fixed path on the visual's own host. Nothing comes from the Mac
/// but the source, and nothing comes from the network.
@MainActor
final class VisualMermaidPageTests: XCTestCase {
    private var dirs: [URL] = []
    /// A web view holds its navigation delegate weakly.
    private var coordinators: [VisualWebView.Coordinator] = []
    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
        super.tearDown()
    }

    private func temp(_ name: String) -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID())", isDirectory: true)
        dirs.append(dir)
        return dir
    }

    static let sequence = """
    sequenceDiagram
      participant Phone
      participant Mac
      Phone->>Mac: pair (code)
      Mac-->>Phone: key
    """

    private func handler(_ files: [String: String], library: (@Sendable (String) -> Data?)? = nil) -> VisualSchemeHandler {
        let cache = VisualCache(directory: temp("MermaidPage"), budget: 1_000_000)
        var wire: [WireVisualFile] = []
        for (path, text) in files.sorted(by: { $0.key < $1.key }) {
            let data = Data(text.utf8)
            let sha = VisualCache.sha256Hex(data)
            XCTAssertTrue(cache.store(data, for: VisualKey(visualID: "flow", revision: 1, path: path), sha256: sha))
            wire.append(WireVisualFile(path: path, size: Int64(data.count), sha256: sha))
        }
        if let library { return VisualSchemeHandler(cache: cache, visualID: "flow", revision: 1, files: wire, library: library) }
        return VisualSchemeHandler(cache: cache, visualID: "flow", revision: 1, files: wire)
    }

    private func html(_ resolution: VisualSchemeHandler.Resolution) -> String? {
        guard case .file(let data, let mime) = resolution, mime == "text/html" else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Serving

    func testADiagramRevisionIsServedAsTheSharedPageAtItsRoot() throws {
        let h = handler(["diagram.mmd": Self.sequence])
        let page = try XCTUnwrap(html(h.resolve(URL(string: "fdvisual://flow/r1/?size=phone#default")!)))
        XCTAssertEqual(page, MermaidPageShell.html(source: Self.sequence, state: nil, size: "phone", width: 390,
                                                   libraryURL: "fdvisual://flow/lib/mermaid.min.js",
                                                   bootstrapURL: "fdvisual://flow/lib/fd-mermaid.js", fit: true),
                       "the Mac's page, fitted to the view, with the phone's own URLs")
        XCTAssertTrue(page.contains("script-src fdvisual:;"))
        XCTAssertEqual(h.resolve(URL(string: "fdvisual://flow/r2/")!), .refused, "another revision")
        XCTAssertEqual(h.resolve(URL(string: "fdvisual://other/r1/")!), .refused, "another visual")
    }

    func testTheLibraryIsServedFromTheBundleUnderAFixedPathAndOnlyForADiagram() throws {
        let h = handler(["diagram.mmd": Self.sequence])
        guard case .success(let bundled) = MermaidLibrary.bundled else { return XCTFail("the app bundles Mermaid and it passes its check") }
        XCTAssertEqual(h.resolve(URL(string: "fdvisual://flow/lib/mermaid.min.js")!), .file(bundled.data, mime: "text/javascript"))
        XCTAssertEqual(h.resolve(URL(string: "fdvisual://flow/lib/fd-mermaid.js")!),
                       .file(Data(MermaidPageShell.bootstrap.utf8), mime: "text/javascript"))
        for bad in ["fdvisual://flow/lib/other.js", "fdvisual://flow/lib/", "fdvisual://flow/lib/mermaid.min.js/x",
                    "fdvisual://flow/lib/..%2Fmanifest.json", "fdvisual://flow/lib/manifest.json", "fdvisual://other/lib/mermaid.min.js"] {
            XCTAssertEqual(h.resolve(URL(string: bad)!), .refused, bad)
        }
        // A comp's revision has no business with the diagram library, and has no page at its root.
        let comp = handler(["export/index.html": "<h1>comp</h1>"])
        XCTAssertEqual(comp.resolve(URL(string: "fdvisual://flow/lib/mermaid.min.js")!), .refused)
        XCTAssertEqual(comp.resolve(URL(string: "fdvisual://flow/r1/")!), .refused)
    }

    func testTheBundledLibraryIsTheAppsOwnCopyAndPassesItsHashCheck() throws {
        let root = try XCTUnwrap(MermaidLibrary.bundledRoot(), "Resources/Visuals is in the phone app")
        XCTAssertTrue(root.path.hasPrefix(Bundle.main.bundlePath), "from the app bundle, nowhere else: \(root.path)")
        guard case .success(let loaded) = MermaidLibrary.load(root: root) else { return XCTFail("hash check failed") }
        XCTAssertEqual(loaded.version, "12.2.0")
        XCTAssertEqual(VisualSchemeHandler.bundledLibrary(MermaidLibrary.fileName), loaded.data)
        XCTAssertNil(VisualSchemeHandler.bundledLibrary("manifest.json"), "only the library itself is ever served")
    }

    func testATamperedLibraryIsRefusedAndThePageSaysSo() throws {
        let source = try XCTUnwrap(MermaidLibrary.bundledRoot())
        let copy = temp("MermaidTampered")
        try FileManager.default.copyItem(at: source, to: copy)
        var bytes = try Data(contentsOf: copy.appendingPathComponent(MermaidLibrary.fileName))
        bytes[bytes.startIndex + 100] ^= 0x01
        try bytes.write(to: copy.appendingPathComponent(MermaidLibrary.fileName))
        XCTAssertEqual(MermaidLibrary.load(root: copy).failure, .hashMismatch)
        let h = handler(["diagram.mmd": Self.sequence]) { name in
            guard name == MermaidLibrary.fileName, case .success(let loaded) = MermaidLibrary.load(root: copy) else { return nil }
            return loaded.data
        }
        XCTAssertEqual(h.resolve(URL(string: "fdvisual://flow/lib/mermaid.min.js")!), .refused, "a tampered file is never served")
        let page = try XCTUnwrap(html(h.resolve(URL(string: "fdvisual://flow/r1/")!)))
        XCTAssertTrue(page.contains("The bundled Mermaid library failed its integrity check."), page)
        XCTAssertFalse(page.contains("participant Phone"), "the diagram is not handed to a page that cannot draw it safely")
    }

    // MARK: - Live

    private func viewer(_ h: VisualSchemeHandler, url: URL, frame: CGRect = CGRect(x: 0, y: 0, width: 390, height: 700)) async throws -> (WKWebView, UIWindow) {
        let compiled = await VisualWebConfig.compileRules()
        let rules = try XCTUnwrap(compiled)
        let coordinator = VisualWebView.Coordinator()
        let web = VisualWebView.make(handler: h, rules: rules, interactive: true, coordinator: coordinator)
        web.frame = frame
        // In a window of the app's scene, as the viewer is: a web view outside one does not draw,
        // lay out or zoom.
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: frame)
        window.frame = frame
        let host = UIViewController()
        host.view.addSubview(web)
        window.rootViewController = host
        window.isHidden = false
        coordinators.append(coordinator)
        web.load(URLRequest(url: url))
        try await waitForDiagram(web)
        return (web, window)
    }

    private func waitForDiagram(_ web: WKWebView) async throws {
        let until = Date().addingTimeInterval(20)
        while Date() < until {
            let state = try? await web.evaluateJavaScript("document.body ? (document.body.dataset.fd || '') : ''") as? String
            if state == "rendered" || state == "error" { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("the diagram never finished drawing")
    }

    func testTheDiagramDrawsLiveAndCanBePinchedAndPanned() async throws {
        let h = handler(["diagram.mmd": Self.sequence])
        let (web, window) = try await viewer(h, url: VisualLiveEntry.url(for: WireVisualRef(id: "flow", revision: 1, files: [
            WireVisualFile(path: "diagram.mmd", size: 1, sha256: String(repeating: "a", count: 64))]), state: nil, size: "phone")!)
        defer { window.isHidden = true }
        let status = try await web.evaluateJavaScript("document.body.dataset.fd") as? String
        XCTAssertEqual(status, "rendered", "Mermaid drew the diagram from the bundled library")
        let labels = try await web.evaluateJavaScript("document.querySelector('#out svg') ? document.querySelector('#out svg').textContent : ''") as? String
        XCTAssertTrue(labels?.contains("pair (code)") == true, labels ?? "no svg")
        // WebKit applies the page's viewport limits on its next commit after the page draws.
        let until = Date().addingTimeInterval(5)
        while web.scrollView.maximumZoomScale <= 1, Date() < until { try? await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThan(web.scrollView.maximumZoomScale, 1, "the diagram can be pinched bigger")
        XCTAssertTrue(web.scrollView.isScrollEnabled)
        web.scrollView.setZoomScale(3, animated: false)
        XCTAssertEqual(web.scrollView.zoomScale, 3, accuracy: 0.01)
        XCTAssertGreaterThan(web.scrollView.contentSize.width, web.scrollView.bounds.width * 2, "zoomed in, there is more to pan to")
        web.scrollView.setContentOffset(CGPoint(x: 200, y: 200), animated: false)
        XCTAssertEqual(web.scrollView.contentOffset.x, 200, accuracy: 1, "and it pans")
    }

    /// The card's view draws the same page and takes no touches of its own: a tap opens the viewer.
    func testAnInlineViewDrawsTheSamePageButLeavesTouchesToTheCard() async throws {
        let compiled = await VisualWebConfig.compileRules()
        let web = VisualWebView.make(handler: handler(["diagram.mmd": Self.sequence]), rules: try XCTUnwrap(compiled),
                                     interactive: false, coordinator: VisualWebView.Coordinator())
        XCTAssertFalse(web.isUserInteractionEnabled)
        XCTAssertFalse(web.scrollView.isScrollEnabled)
        XCTAssertTrue(web.configuration.urlSchemeHandler(forURLScheme: "fdvisual") is VisualSchemeHandler)
        XCTAssertEqual(web.configuration.userContentController.userScripts.map(\.source), [VisualWebConfig.lockdownScript, VisualWebConfig.frameRefusalScript],
                       "the same locked-down configuration as the viewer")
        XCTAssertFalse(web.configuration.websiteDataStore.isPersistent)
    }
}

private extension Result {
    var failure: Failure? { if case .failure(let f) = self { return f } else { return nil } }
}
