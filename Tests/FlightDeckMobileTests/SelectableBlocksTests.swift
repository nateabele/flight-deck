import SwiftUI
import UIKit
import XCTest
@testable import FlightDeckMobile

/// The pieces that let every timeline block be a selectable text view: a rich block cut back
/// into its kinds, lists drawn as attributed text, and plain text clamped before it is laid out.
@MainActor
final class SelectableBlocksTests: XCTestCase {

    // MARK: TimelineRichBlock.parts

    func testARichBlockIsCutWhereItsKindChanges() {
        let text = """
        - one
        - two

        > a quote

        | A | B |
        |---|---|
        | 1 | 2 |
        """
        let parts = TimelineRichBlock.parts(of: text)
        XCTAssertEqual(parts.map(\.kind), [.list, .quote, .table])
        XCTAssertEqual(parts[0].text, "- one\n- two")
        XCTAssertEqual(parts[1].text, "> a quote")
        XCTAssertEqual(parts[2].text, "| A | B |\n|---|---|\n| 1 | 2 |")
    }

    func testALooseListWithNestingAndContinuationsStaysOnePart() {
        let text = "1. first\n   carried on\n\n2. second\n   - nested\n3) third"
        let parts = TimelineRichBlock.parts(of: text)
        XCTAssertEqual(parts.map(\.kind), [.list])
        XCTAssertEqual(parts[0].text, text)
    }

    // MARK: TimelineProseText lists and quotes

    func testAListItemCarriesItsMarkerAndHangsFromIt() {
        let attributed = TimelineProseText.attributed("- alpha\n- beta\n  - gamma\n\n1. delta")
        XCTAssertEqual(attributed.string, "•\talpha\n•\tbeta\n◦\tgamma\n1.\tdelta")
        let first = attributed.attribute(.paragraphStyle, at: 2, effectiveRange: nil) as? NSParagraphStyle
        let nested = attributed.attribute(.paragraphStyle, at: (attributed.string as NSString).range(of: "gamma").location,
                                          effectiveRange: nil) as? NSParagraphStyle
        XCTAssertEqual(first?.firstLineHeadIndent, 0)
        XCTAssertGreaterThan(first?.headIndent ?? 0, 0, "wrapped lines hang under the text, not the bullet")
        XCTAssertGreaterThan(nested?.headIndent ?? 0, first?.headIndent ?? 0, "a nested item steps in")
    }

    func testAQuoteIsSecondary() {
        let attributed = TimelineProseText.attributed("> quoted")
        XCTAssertEqual(attributed.string, "quoted")
        XCTAssertEqual(attributed.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor, .secondaryLabel)
    }

    // MARK: SelectableText

    func testClampedPlainTextIsCutBeforeItReachesTheTextView() {
        let body = AttributedString((1...500).map { "line \($0)" }.joined(separator: "\n"))
        let cut = SelectableText.prefix(body, maxLines: 6)
        XCTAssertEqual(String(cut.characters), (1...7).map { "line \($0)" }.joined(separator: "\n"),
                       "one line past the limit, so the ellipsis still says there is more")
        XCTAssertEqual(SelectableText.prefix(body, maxLines: nil), body)
    }

    func testOneEndlessLineIsCappedToo() {
        let body = AttributedString(String(repeating: "x", count: 100_000))
        XCTAssertLessThan(SelectableText.prefix(body, maxLines: 3).characters.count, 2_000)
    }

    func testPlainTextKeepsItsLinks() {
        var text = AttributedString("see https://example.com now")
        let range = text.range(of: "https://example.com")!
        text[range].link = URL(string: "https://example.com")
        let attributed = SelectableText.plain(text, style: PlainTextStyle(.footnote, monospaced: true))
        let at = (attributed.string as NSString).range(of: "https").location
        XCTAssertEqual(attributed.attribute(.link, at: at, effectiveRange: nil) as? URL, URL(string: "https://example.com"))
        XCTAssertNil(attributed.attribute(.link, at: 0, effectiveRange: nil))
    }

    // MARK: The edit menu's additions

    func testEverySelectionOffersReplyAndCopyMessage() {
        var replied: String?
        let actions = TimelineSelection.actions(onReply: { replied = $0 }, messageText: "the whole message")
        XCTAssertEqual(actions.map(\.title), ["Reply", "Copy Message"])
        actions[0].perform("a part")
        XCTAssertEqual(replied, "a part")
        actions[1].perform("a part")
        XCTAssertEqual(UIPasteboard.general.string, "the whole message", "Copy Message copies the message, not the selection")
    }

    func testNoCopyMessageWithoutAMessage() {
        XCTAssertEqual(TimelineSelection.actions(onReply: nil, messageText: nil).map(\.title), [])
        XCTAssertEqual(TimelineSelection.actions(onReply: nil, messageText: "").map(\.title), [])
    }
}
