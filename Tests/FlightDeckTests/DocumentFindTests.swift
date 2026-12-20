import XCTest
import WebKit
@testable import FlightDeck

/// ⌘F in a bookmarked document: `DocumentFind` against a real `WKWebView` in a window, and the
/// Edit menu's fallback that reaches it when no responder answers `find:`.
@MainActor
final class DocumentFindTests: XCTestCase {
    private var window: NSWindow!
    private var web: WKWebView!
    private var loaded: LoadWait!

    final class LoadWait: NSObject, WKNavigationDelegate {
        var done: CheckedContinuation<Void, Never>?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done?.resume(); done = nil }
    }

    override func setUp() async throws {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let config = WKWebViewConfiguration()
        // As a Markdown page is shown: its own scripts off. The bar's script must run anyway.
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        web = WKWebView(frame: window.contentView!.bounds, configuration: config)
        window.contentView!.addSubview(web)
        loaded = LoadWait()
        web.navigationDelegate = loaded
        await withCheckedContinuation { done in
            loaded.done = done
            web.loadHTMLString("<p>Alpha beta ALPHA</p><p>gamma alpha \"quoted\"</p>", baseURL: nil)
        }
    }

    override func tearDown() async throws {
        window.close()
    }

    private func selection() async throws -> String {
        try await web.evaluateJavaScript("window.getSelection().toString()") as? String ?? ""
    }

    func testFindsAndCountsCaseInsensitively() async throws {
        let find = DocumentFind()
        find.attach(web)
        find.query = "alpha"
        let found = await find.search(backwards: false, fromTop: true)
        XCTAssertTrue(found)
        XCTAssertEqual(find.matches, 3)
        let selected = try await selection()
        XCTAssertEqual(selected.lowercased(), "alpha")
    }

    func testNotFoundReportsZero() async throws {
        let find = DocumentFind()
        find.attach(web)
        find.query = "delta"
        let found = await find.search(backwards: false)
        XCTAssertFalse(found)
        XCTAssertEqual(find.matches, 0)
    }

    func testQuotesInTheQueryDoNotBreakTheCount() async throws {
        let find = DocumentFind()
        find.attach(web)
        find.query = "\"quoted\""
        _ = await find.search(backwards: false)
        XCTAssertEqual(find.matches, 1)
    }

    func testEmptyQueryClearsTheCount() async throws {
        let find = DocumentFind()
        find.attach(web)
        find.query = "alpha"
        _ = await find.search(backwards: false)
        find.query = ""
        _ = await find.search(backwards: false)
        XCTAssertNil(find.matches)
    }

    /// The menu's `find:` reaches no responder in a document; the route opens the bar there.
    func testMenuRouteOpensTheBarOfTheDocumentOnTheWindow() {
        let find = DocumentFind()
        find.attach(web)
        XCTAssertFalse(web.responds(to: #selector(Ghostty.SurfaceView.find(_:))), "a web view answering find: would bypass the route")
        XCTAssertTrue(DocumentFind.route(#selector(Ghostty.SurfaceView.find(_:)), in: window))
        XCTAssertTrue(find.isVisible)
        let other = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        XCTAssertFalse(DocumentFind.route(#selector(Ghostty.SurfaceView.find(_:)), in: other), "another window's ⌘F is not this document's")
        find.detach(web)
        XCTAssertFalse(find.isVisible)
        XCTAssertFalse(DocumentFind.route(#selector(Ghostty.SurfaceView.find(_:)), in: window))
    }
}
