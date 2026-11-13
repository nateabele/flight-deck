import FleetKit
import UIKit
import WebKit
import XCTest
@testable import FlightDeckMobile

/// An HTML file a transcript links opens as a page, not as source, and every file the page
/// links is read from the Mac. The last tests load a real page in the screen's own web view
/// configuration and ask it what it drew.
@MainActor
final class HTMLFileViewTests: XCTestCase {

    /// A Mac's filesystem, served the way `FileReadService` serves it: in `chunk`-byte pieces,
    /// relative paths against `/repo`, `not_found` for anything else.
    private final class FakeMac: FileReading {
        var files: [String: Data]
        var chunk: Int
        var project: String?
        private(set) var reads: [String] = []

        init(_ files: [String: Data], chunk: Int = 1_000_000, project: String? = "/repo") {
            self.files = files; self.chunk = chunk; self.project = project
        }

        func readFile(session: UUID, path: String, offset: Int64, limit: Int, maxPixel: Int?,
                      then completion: @escaping (Result<WireFileChunk, FleetRequestError>) -> Void) {
            let absolute = path.hasPrefix("/") ? path : "/repo/" + path
            reads.append(absolute)
            guard let data = files[absolute] else { return completion(.failure(.server(code: "not_found"))) }
            let start = Int(offset), end = min(data.count, start + min(limit, chunk))
            // A turn later, as a reply off the socket would be.
            DispatchQueue.main.async {
                completion(.success(WireFileChunk(path: absolute, size: Int64(data.count), offset: offset,
                                                  data: data.subdata(in: start..<end))))
            }
        }

        func projectPath(of session: UUID) -> String? { project }
    }

    // MARK: Links

    func testHTMLIsItsOwnKindAndNotSource() {
        XCTAssertEqual(LocalFileLink(string: "build/report.html")?.kind, .html)
        XCTAssertEqual(LocalFileLink(string: "/Users/me/Site/INDEX.HTM")?.kind, .html)
        XCTAssertEqual(LocalFileLink(string: "a.xhtml")?.kind, .html)
        XCTAssertEqual(LocalFileLink(string: "site.css")?.kind, .text(code: true))
    }

    // MARK: Scope

    func testAPageInTheProjectMayReadAnythingInIt() {
        let scope = HTMLFileScope(entry: "/repo/docs/site/index.html", project: "/repo")
        XCTAssertEqual(scope.root, "/repo")
        XCTAssertEqual(scope.file(for: "/repo/docs/assets/a.css"), "/repo/docs/assets/a.css")
        XCTAssertEqual(scope.file(for: "/repo/docs/site/../../README.md"), "/repo/README.md")
        XCTAssertEqual(scope.file(for: "/repo/../etc/passwd"), "/repo/etc/passwd")
        XCTAssertFalse(scope.contains("/repository/x"))
    }

    func testAPageOutsideTheProjectGetsItsOwnFolder() {
        let scope = HTMLFileScope(entry: "/Users/me/Downloads/page/index.html", project: "/repo")
        XCTAssertEqual(scope.root, "/Users/me/Downloads/page")
        XCTAssertEqual(scope.file(for: "/Users/me/Downloads/page/img/a.png"), "/Users/me/Downloads/page/img/a.png")
        XCTAssertEqual(HTMLFileScope(entry: "/tmp/x.html", project: nil).root, "/tmp")
    }

    /// `/css/site.css` from a page built for a server means the root's `css`, not the disk's.
    func testARootAbsoluteReferenceIsReadAgainstTheRoot() {
        let scope = HTMLFileScope(entry: "/repo/dist/index.html", project: "/repo")
        XCTAssertEqual(scope.file(for: "/dist/app.js"), "/repo/dist/app.js")
        XCTAssertNil(scope.file(for: "/../../etc/passwd"))
    }

    func testNormalizeIsLexical() {
        XCTAssertEqual(HTMLFileScope.normalize("/a/./b/../c//d"), "/a/c/d")
        XCTAssertEqual(HTMLFileScope.normalize("/../.."), "/")
        XCTAssertEqual(HTMLFileScope.normalize("/private/var/x"), "/private/var/x")
    }

    // MARK: Handler and navigation

    private func handler(_ mac: FakeMac, entry: String = "/repo/site/index.html") -> HTMLFileSchemeHandler {
        HTMLFileSchemeHandler(session: UUID(), scope: HTMLFileScope(entry: entry, project: mac.project), reader: mac)
    }

    func testTheURLIsTheMacPath() {
        let h = handler(FakeMac([:]))
        let url = h.url(for: "/repo/site/My Page.html")
        XCTAssertEqual(url.scheme, "fdfile")
        XCTAssertEqual(h.path(for: url), "/repo/site/My Page.html")
        XCTAssertEqual(h.path(for: URL(string: "style.css?v=3#x", relativeTo: url)!.absoluteURL), "/repo/site/style.css")
        XCTAssertEqual(h.path(for: URL(string: "docs/", relativeTo: url)!.absoluteURL), "/repo/site/docs/index.html")
        XCTAssertNil(h.path(for: URL(string: "fdfile://\(UUID().uuidString.lowercased())/repo/site/a.css")!))
        XCTAssertNil(h.path(for: URL(string: "https://example.com/repo/a.css")!))
    }

    func testNavigationKeepsPagesInPlaceAndSendsTheRestOut() {
        let h = handler(FakeMac([:]))
        let page = h.url(for: "/repo/site/index.html")
        func decide(_ href: String, main: Bool? = true) -> HTMLFileNavigation {
            HTMLFileNavigation.decide(URL(string: href, relativeTo: page)?.absoluteURL, mainFrame: main, handler: h)
        }
        XCTAssertEqual(decide("other.html#part"), .allow)
        XCTAssertEqual(decide("../README.md"), .openFile("/repo/README.md"))
        XCTAssertEqual(decide("img/a.png", main: false), .allow)
        XCTAssertEqual(decide("https://example.com/"), .openExternally(URL(string: "https://example.com/")!))
        XCTAssertEqual(decide("https://www.youtube.com/embed/x", main: false), .allow)
        XCTAssertEqual(decide("mailto:a@b.c"), .openExternally(URL(string: "mailto:a@b.c")!))
        XCTAssertEqual(decide("about:blank", main: nil), .cancel)
        XCTAssertEqual(decide("about:blank"), .allow)
    }

    func testTheViewerMakesAHandlerFromTheFirstRead() {
        let html = Data("<p>hi</p>".utf8)
        let mac = FakeMac(["/repo/site/index.html": html])
        let model = FileViewerModel(route: FileRoute(session: UUID(), link: LocalFileLink(string: "site/index.html")!), reader: mac)
        let loaded = expectation(description: "loaded")
        model.start()
        DispatchQueue.main.async { loaded.fulfill() }
        wait(for: [loaded], timeout: 2)
        XCTAssertEqual(model.phase, .loaded)
        XCTAssertEqual(model.htmlHandler?.scope.root, "/repo")
        XCTAssertEqual(model.htmlURL.flatMap { model.htmlHandler?.path(for: $0) }, "/repo/site/index.html")
    }

    func testContentTypesSayUTF8ForText() {
        XCTAssertEqual(HTMLFileSchemeHandler.contentType("a.html"), "text/html; charset=utf-8")
        XCTAssertEqual(HTMLFileSchemeHandler.contentType("a.mjs"), "text/javascript; charset=utf-8")
        XCTAssertEqual(HTMLFileSchemeHandler.contentType("a.png"), "image/png")
        XCTAssertEqual(HTMLFileSchemeHandler.contentType("a.woff2"), "font/woff2")
    }

    // MARK: A real page

    private func png(width: Int, height: Int) -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: {
            let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f
        }()).pngData { ctx in UIColor.red.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: width, height: height)) }
    }

    /// A page split the way real ones are: a stylesheet up a level, a script beside it, an ES
    /// module it imports, an image, a font-free `@import`, a `fetch` of JSON, a sibling page in
    /// an iframe, and a name with a space. Served in 200-byte chunks so every file is stitched.
    private func site() -> [String: Data] {
        let index = """
        <!doctype html><html><head><title>Report — 🛫</title>
        <link rel="stylesheet" href="../assets/site.css">
        <script src="app.js"></script>
        <script type="module">import { answer } from './lib/mod.mjs'; document.body.dataset.module = String(answer);</script>
        </head><body><h1 id="h">Hello</h1>
        <img id="img" src="../assets/My Dot.png">
        <iframe id="frame" src="frame.html"></iframe>
        <div id="out"></div>
        </body></html>
        """
        let app = """
        window.addEventListener('DOMContentLoaded', () => {
          document.body.dataset.script = 'ran';
          fetch('data.json').then(r => r.json()).then(j => { document.getElementById('out').textContent = j.value; });
        });
        """
        return [
            "/repo/site/index.html": Data(index.utf8),
            "/repo/site/app.js": Data(app.utf8),
            "/repo/site/lib/mod.mjs": Data("export const answer = 42;".utf8),
            "/repo/site/data.json": Data(#"{"value": "from json, padded to cross a chunk boundary: \#(String(repeating: "x", count: 300))"}"#.utf8),
            "/repo/site/frame.html": Data("<p id='f'>frame</p>".utf8),
            "/repo/assets/site.css": Data("@import 'more.css'; h1 { color: rgb(1, 2, 3); }".utf8),
            "/repo/assets/more.css": Data("body { margin: 7px; }".utf8),
            "/repo/assets/My Dot.png": png(width: 3, height: 5),
        ]
    }

    private func load(_ mac: FakeMac, entry: String) async throws -> (WKWebView, HTMLFileWebView.Coordinator) {
        let h = handler(mac, entry: entry)
        let coordinator = HTMLFileWebView.Coordinator(handler: h)
        let web = HTMLFileWebView.make(handler: h, coordinator: coordinator)
        web.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        web.load(URLRequest(url: h.url(for: entry)))
        return (web, coordinator)
    }

    /// Polls `script` until it returns `expected` or 10 s pass, then returns what it last said.
    private func eventually(_ web: WKWebView, _ script: String, _ expected: String) async -> String? {
        var last: String?
        let until = Date().addingTimeInterval(10)
        while Date() < until {
            last = try? await web.evaluateJavaScript("String(\(script))") as? String
            if last == expected { return last }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return last
    }

    func testAPageRendersWithEveryFileItLinks() async throws {
        let mac = FakeMac(site(), chunk: 200)
        let (web, coordinator) = try await load(mac, entry: "/repo/site/index.html")
        let style = "getComputedStyle(document.getElementById('h')).color"
        let result = await eventually(web, style, "rgb(1, 2, 3)")
        XCTAssertEqual(result, "rgb(1, 2, 3)", "the stylesheet up a level applied")
        let margin = await eventually(web, "getComputedStyle(document.body).marginTop", "7px")
        XCTAssertEqual(margin, "7px", "the stylesheet's @import loaded")
        let script = await eventually(web, "document.body.dataset.script", "ran")
        XCTAssertEqual(script, "ran", "the script beside it ran")
        let module = await eventually(web, "document.body.dataset.module", "42")
        XCTAssertEqual(module, "42", "the ES module imported")
        let image = await eventually(web, "document.getElementById('img').naturalWidth + 'x' + document.getElementById('img').naturalHeight", "3x5")
        XCTAssertEqual(image, "3x5", "the image with a space in its name decoded")
        let fetched = await eventually(web, "document.getElementById('out').textContent.slice(0, 9)", "from json")
        XCTAssertEqual(fetched, "from json", "fetch() of a sibling JSON file, stitched from chunks")
        let title = await eventually(web, "document.title", "Report — 🛫")
        XCTAssertEqual(title, "Report — 🛫", "UTF-8 decoded without a meta charset")
        XCTAssertTrue(mac.reads.contains("/repo/site/frame.html"), "the iframe's page was read")
        withExtendedLifetime(coordinator) {}
    }

    func testAFileOutsideTheScopeIsNeverAskedFor() async throws {
        var files = site()
        files["/repo/site/index.html"] = Data("<img id='i' src='/etc/x.png'><img id='j' src='../../../Users/me/secret.png'>".utf8)
        let mac = FakeMac(files, project: nil)
        let (web, coordinator) = try await load(mac, entry: "/repo/site/index.html")
        _ = await eventually(web, "document.querySelectorAll('img').length", "2")
        // Both images are asked for once parsed; give the reads time to land.
        _ = await eventually(web, "document.getElementById('j').complete", "true")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(mac.reads.contains("/repo/site/index.html"))
        XCTAssertFalse(mac.reads.contains { !$0.hasPrefix("/repo/site/") }, "read outside the page's folder: \(mac.reads)")
        withExtendedLifetime(coordinator) {}
    }
}
