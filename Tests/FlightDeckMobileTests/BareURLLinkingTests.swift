import MarkdownUI
import UIKit
import XCTest
@testable import FlightDeckMobile

/// The addresses agents actually hand back — a Bonjour `.local` name or a raw LAN IP, with a
/// port, a path, a query and a fragment — tappable on every surface the phone draws a message
/// with. `TimelineLinkTests` pins the mechanism against `example.com`; this pins the shapes that
/// were reported as plain text on the phone (`http://m5.local:8731/autocode-comps.html`), and
/// the punctuation an agent puts right after one.
@MainActor
final class BareURLLinkingTests: XCTestCase {

    private let local = "http://m5.local:8731/autocode-comps.html"
    private let lanIP = "http://192.0.2.10:8731/page.html"
    private let full = "https://m5.local:8443/a/b.html?x=1&y=two#section-3"

    // MARK: Detection itself

    func testALocalHostnameWithAPortIsDetectedWhole() {
        XCTAssertEqual(detected("Open \(local) to compare."), [local])
    }

    func testARawIPv4AddressWithAPortIsDetectedWhole() {
        XCTAssertEqual(detected("Served at \(lanIP) for now"), [lanIP])
    }

    func testAQueryStringAndFragmentStayInTheLink() {
        XCTAssertEqual(detected("See \(full) there"), [full])
    }

    func testTrailingPunctuationIsLeftOutOfTheLink() {
        XCTAssertEqual(detected("It is at \(local)."), [local], "full stop")
        XCTAssertEqual(detected("Try \(lanIP), then reload"), [lanIP], "comma")
        XCTAssertEqual(detected("(served at \(local))"), [local], "closing parenthesis")
    }

    /// **The case `NSDataDetector` gets wrong on its own.** A backtick is a legal-looking URL
    /// character to it, so the raw text of a code span — which is exactly what the plain-text
    /// kinds (`.thinking`, `.toolResult`) hand it — came back as `…autocode-comps.html\``, a link
    /// to a page that does not exist.
    func testAClosingBacktickIsLeftOutOfTheLink() {
        XCTAssertEqual(detected("open `\(local)` in Safari"), [local])
        XCTAssertEqual(detected("served at \(lanIP)`."), [lanIP])
    }

    /// A parenthesis that belongs to the URL — a Wikipedia-style path — is not "trailing".
    func testABalancedParenthesisInsideAPathIsKept() {
        let wiki = "https://en.wikipedia.org/wiki/Swift_(programming_language)"
        XCTAssertEqual(detected("see \(wiki)."), [wiki])
    }

    // MARK: The selectable prose a conversation row draws — `TimelineProseText.attributed`

    func testABareLocalURLInProseBecomesOneLinkOverExactlyTheAddress() {
        let attributed = TimelineProseText.attributed("The comps are up: \(local).")
        XCTAssertEqual(links(in: attributed).map(\.url), [local])
        XCTAssertEqual(links(in: attributed).map(\.text), [local], "the link covers the address, not the full stop")
    }

    func testABareIPURLInProseBecomesALink() {
        let attributed = TimelineProseText.attributed("Phone: \(lanIP), desktop: \(local)")
        XCTAssertEqual(links(in: attributed).map(\.url), [lanIP, local])
    }

    func testAURLInBoldOrItalicProseIsStillLinked() {
        let attributed = TimelineProseText.attributed("**Open \(local)** or *\(lanIP)*")
        XCTAssertEqual(links(in: attributed).map(\.url), [local, lanIP])
    }

    /// **A URL in backticks is still a link** — it is how agents write an address they mean
    /// literally (`` `http://m5.local:8731/autocode-comps.html` `` was the reported case). It
    /// keeps its code face; only the address inside the span becomes the tap.
    func testAURLInAnInlineCodeSpanIsLinkedAndStaysCode() {
        let attributed = TimelineProseText.attributed("reachable at `\(local)` and `curl \(lanIP)`.")
        XCTAssertEqual(links(in: attributed).map(\.url), [local, lanIP])
        XCTAssertEqual(links(in: attributed).map(\.text), [local, lanIP])
        let at = (attributed.string as NSString).range(of: lanIP).location
        XCTAssertNotNil(attributed.attribute(.backgroundColor, at: at, effectiveRange: nil), "still drawn as code")
        XCTAssertEqual(attributed.string, "reachable at \(local) and curl \(lanIP).", "no backticks or brackets leak")
    }

    /// The same span through the rewrite MarkdownUI-drawn rows (lists, quotes, no-composer
    /// prose) get, since cmark never autolinks inside a code span on its own.
    func testACodeSpanURLIsLinkedForMarkdownUIToo() {
        let rewritten = URLLinkDetection.linkingCodeSpans("- open `\(local)` or `curl \(lanIP)`")
        let html = MarkdownContent(rewritten).renderHTML()
        XCTAssertTrue(html.contains(#"<a href="\#(local)"><code>\#(local)</code></a>"#), html)
        XCTAssertTrue(html.contains(#"<code>curl </code><a href="\#(lanIP)"><code>\#(lanIP)</code></a>"#), html)
    }

    func testACodeSpanRewriteLeavesFencesLinksAndPlainCodeAlone() {
        let text = "```\ncurl `\(local)`\n```\n[`\(local)`](\(local)) and `make test`"
        XCTAssertEqual(URLLinkDetection.linkingCodeSpans(text), text)
    }

    func testAMarkdownLinkToALocalURLIsLinkedOnceOnItsText() {
        let attributed = TimelineProseText.attributed("See [the comps](\(local)) now.")
        XCTAssertEqual(links(in: attributed).map(\.url), [local])
        XCTAssertEqual(links(in: attributed).map(\.text), ["the comps"])
    }

    /// The shape an agent writes most when it means "this exact address": the URL as its own
    /// link text. One link, not the markdown one plus a bare-URL one laid over it.
    func testAMarkdownLinkWhoseTextIsTheURLIsLinkedOnce() {
        let attributed = TimelineProseText.attributed("Open [\(local)](\(local)).")
        XCTAssertEqual(links(in: attributed).map(\.url), [local])
    }

    func testAnAngleBracketAutolinkIsLinkedOnce() {
        let attributed = TimelineProseText.attributed("Open <\(local)> now.")
        XCTAssertEqual(links(in: attributed).map(\.url), [local])
    }

    // MARK: The plain-text kinds — `TimelineStyle.linkedPlainText`

    func testAPlainTextBodyLinksTheAddressWithoutItsBackticks() {
        let attributed = NSAttributedString(
            TimelineStyle.linkedPlainText("wrote `\(local)` and \(lanIP).")
        )
        XCTAssertEqual(links(in: attributed).map(\.url), [local, lanIP])
        XCTAssertEqual(links(in: attributed).map(\.text), [local, lanIP])
    }

    // MARK: MarkdownUI — lists, quotes, and the no-composer rows

    func testMarkdownUIAutolinksALocalAndAnIPURL() {
        let html = MarkdownContent("- open \(local).\n- or \(lanIP), then reload").renderHTML()
        XCTAssertTrue(html.contains(#"<a href="\#(local)">\#(local)</a>."#), html)
        XCTAssertTrue(html.contains(#"<a href="\#(lanIP)">\#(lanIP)</a>,"#), html)
    }

    func testMarkdownUIDoesNotLinkInsideAFencedBlock() {
        let html = MarkdownContent("```\ncurl \(local)\n```").renderHTML()
        XCTAssertFalse(html.contains("<a "), html)
    }

    // MARK: A table's cells — `PlanTableView.attributed`

    /// **The gap this change closes.** A cell is parsed with `AttributedString(markdown:)`, which
    /// links `[text](url)` and never a bare address, so a table of "service | URL" — the shape an
    /// agent reports a set of running servers in — drew every URL as plain text.
    func testABareURLInATableCellBecomesALink() {
        let cell = NSAttributedString(PlanTableView.attributed("\(local)."))
        XCTAssertEqual(links(in: cell).map(\.url), [local])
        XCTAssertEqual(links(in: cell).map(\.text), [local])
    }

    func testATableCellsMarkdownLinkAndCodeSpanAreUnchanged() {
        let linked = NSAttributedString(PlanTableView.attributed("[comps](\(local))"))
        XCTAssertEqual(links(in: linked).map(\.url), [local])
        XCTAssertEqual(links(in: linked).map(\.text), ["comps"])

        let code = NSAttributedString(PlanTableView.attributed("`\(local)`"))
        XCTAssertTrue(links(in: code).isEmpty)
    }

    // MARK: Helpers

    private func detected(_ text: String) -> [String] {
        URLLinkDetection.matches(in: text).map { (text as NSString).substring(with: $0.range) }
    }

    /// Every `.link` run, merged across adjacent runs that share a URL (a bold span splits one
    /// link into several attribute runs), with the text it covers.
    private func links(in attributed: NSAttributedString) -> [(url: String, text: String)] {
        var found: [(url: String, text: String, end: Int)] = []
        attributed.enumerateAttribute(.link, in: NSRange(location: 0, length: attributed.length)) { value, range, _ in
            let url: String
            switch value {
            case let value as URL: url = value.absoluteString
            case let value as String: url = value
            default: return
            }
            let text = attributed.attributedSubstring(from: range).string
            if let last = found.last, last.url == url, last.end == range.location {
                found[found.count - 1] = (url, last.text + text, NSMaxRange(range))
            } else {
                found.append((url, text, NSMaxRange(range)))
            }
        }
        return found.map { ($0.url, $0.text) }
    }
}
