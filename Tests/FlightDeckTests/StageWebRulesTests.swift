import XCTest
@testable import FlightDeck

/// Where the product's page may go.
@MainActor
final class StageWebRulesTests: XCTestCase {
    private func url(_ string: String) -> URL { URL(string: string)! }

    func testOnlyAPageOfThisMacIsTheProduct() {
        for good in ["http://localhost:3000", "http://localhost", "HTTP://LocalHost:3000/a?b#c", "http://127.0.0.1:8080/x", "http://[::1]:5173/"] {
            XCTAssertTrue(StageWebRules.isProduct(url(good)), good)
        }
        for bad in ["https://localhost:3000", "http://localhost.evil.com", "http://evil.com/localhost", "http://localhost:3000@evil.com/",
                    "http://me@localhost:3000", "http://0.0.0.0:3000", "http://127.0.0.2", "http://192.168.1.4:3000", "http://mac.local:3000",
                    "file:///etc/passwd", "javascript:alert(1)", "data:text/html,x", "about:blank", "blob:http://localhost:3000/1", "ftp://localhost"] {
            XCTAssertFalse(StageWebRules.isProduct(url(bad)), bad)
        }
        XCTAssertFalse(StageWebRules.isProduct(nil))
    }

    func testOtherSitesOpenInTheBrowserAndOnlyAfterAClick() {
        XCTAssertEqual(StageWebRules.answer(to: url("http://localhost:3000/cart"), isMainFrame: true, isClick: false), .load)
        XCTAssertEqual(StageWebRules.answer(to: url("https://stripe.com"), isMainFrame: true, isClick: true), .openInBrowser)
        XCTAssertEqual(StageWebRules.answer(to: url("https://stripe.com"), isMainFrame: true, isClick: false), .ask)
        XCTAssertEqual(StageWebRules.answer(to: url("https://stripe.com"), isMainFrame: false, isClick: true), .refuse)
    }

    /// Opening one would start another app, or read a file, on an agent's say-so.
    func testWhatIsNoWebAddressGoesNowhere() {
        for bad in ["file:///etc/passwd", "javascript:alert(1)", "zoommtg://join", "data:text/html,x", "about:blank", "mailto:a@b.c", "https:///x"] {
            XCTAssertEqual(StageWebRules.answer(to: url(bad), isMainFrame: true, isClick: true), .refuse, bad)
        }
    }

    func testTheBarSaysTheAddressPlainly() {
        XCTAssertEqual(StageWebRules.name(of: url("http://localhost:3000/a/b?c")), "localhost:3000")
        XCTAssertEqual(StageWebRules.name(of: url("http://[::1]:5173/")), "[::1]:5173")
        XCTAssertEqual(StageWebRules.name(of: url("http://127.0.0.1/")), "127.0.0.1")
    }

    func testTheBrowserTakesNoOtherAddress() {
        let browser = StageBrowser(openExternally: { _ in XCTFail("opened a browser") })
        browser.show(url("https://example.com"))
        XCTAssertNil(browser.home)
        browser.show(url("file:///etc/passwd"))
        XCTAssertNil(browser.home)
    }

    func testTheBrowserKeepsNothingAndGivesThePageNoWayIn() {
        let view = StageBrowser().view
        XCTAssertFalse(view.configuration.websiteDataStore.isPersistent)
        XCTAssertTrue(view.configuration.userContentController.userScripts.isEmpty)
    }

    /// One for each tab, for as long as the tab is open: a half-filled form survives a look at another tab.
    func testEachTabKeepsItsProduct() {
        let browsers = StageBrowsers(), a = UUID(), b = UUID()
        let first = browsers.browser(for: a)
        XCTAssertTrue(first === browsers.browser(for: a))
        XCTAssertFalse(first === browsers.browser(for: b))
        browsers.keep([b])
        XCTAssertFalse(first === browsers.browser(for: a))
    }
}
