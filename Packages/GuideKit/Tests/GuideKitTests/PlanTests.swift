import Foundation
import XCTest
@testable import GuideKit

final class PlanTests: XCTestCase {
    private func texts(_ markdown: String) -> [String: String] {
        Dictionary(Plan(markdown: markdown).sections.map { ($0.kind == .other ? $0.title : $0.kind.rawValue, $0.text) }) { $0 + "+" + $1 }
    }

    private let whole = """
        # Saturday Bread

        ## What it is
        A page where people order bread for Saturday.

        ## Who it’s for
        Regulars who already know the bakery.

        ## In the first version
        - Loaves and prices
        - An order form

        ## Not yet
        Paying online. Delivery.

        ## What it costs
        Free to build.
        """

    func testTheFiveSections() {
        let plan = Plan(markdown: whole)
        XCTAssertEqual(plan.name, "Saturday Bread")
        XCTAssertEqual(plan.sections.map(\.kind), [.what, .who, .first, .later, .cost])
        XCTAssertEqual(plan.sections.map(\.title), ["What it is", "Who it’s for", "In the first version", "Not yet", "What it costs"])
        XCTAssertEqual(plan.sections[2].text, "- Loaves and prices\n- An order form")
        XCTAssertTrue(plan.isComplete)
    }

    func testAnEmptyOrHalfWrittenBriefStillHasFiveLines() {
        for text in ["", "\n\n", "# Saturday Bread\n"] {
            let plan = Plan(markdown: text)
            XCTAssertEqual(plan.sections.map(\.kind), [.what, .who, .first, .later, .cost], text)
            XCTAssertTrue(plan.sections.allSatisfy(\.isEmpty))
            XCTAssertFalse(plan.isComplete)
        }
        let half = Plan(markdown: "# Saturday Bread\n\n## What it is\nA page.\n\n## Who it's for\n\n## Not yet\nTBD\n")
        XCTAssertEqual(half.sections.map(\.text), ["A page.", "", "", "", ""])
        XCTAssertFalse(half.isComplete)
        XCTAssertEqual(Plan.empty, Plan(markdown: ""))
    }

    /// Agents do not agree on how to write a heading.
    func testHeadingsAreReadLeniently() {
        for heading in ["## who it's for", "# Who it’s for", "#### 2. Who it's for:", "**Who it’s for**", "2. **Who it's for.**", "## **Who is it for?**",
                        "### Audience", "Who it's for:", "__Who it's for__", "## 👥 Who it's for", "##Who it's for"] {
            XCTAssertEqual(texts("# Bread\n\n\(heading)\nRegulars.\n")["who"], "Regulars.", heading)
        }
        for line in ["**Who it's for:** Regulars.", "- **Who it's for**: Regulars.", "2. **Who it's for.** Regulars.", "## Who it's for: Regulars.", "Who it's for: Regulars."] {
            XCTAssertEqual(texts("# Bread\n\n\(line)\n")["who"], "Regulars.", line)
        }
        XCTAssertEqual(texts("What it is\n==========\nA page.\n")["what"], "A page.")
    }

    func testAPlainLineInsideASectionIsNotAHeading() {
        let got = texts("## In the first version\n- Cost: shown beside each loaf\n- What people say about it\nNow with prices.\n")
        XCTAssertEqual(got["first"], "- Cost: shown beside each loaf\n- What people say about it\nNow with prices.")
        XCTAssertEqual(got["cost"], "")
    }

    func testDeeperHeadingsStayInTheirSection() {
        XCTAssertEqual(texts("## In the first version\n### Orders\nA form.\n## Not yet\nDelivery.")["first"], "### Orders\nA form.")
        XCTAssertEqual(texts("## In the first version\n```\n## Not yet\n```\nA form.")["first"], "```\n## Not yet\n```\nA form.")
    }

    /// Approving the plan approves the whole file, so nothing in it may be left off the stage.
    func testWhateverElseTheBriefHoldsIsShown() {
        let plan = Plan(markdown: "Read this first.\n\n# Bread\n\n## What it is\nA page.\n\n## Stack\nSwift.\n\n## What it is\nAnd an app.\n\n## Empty one\n\n# Second title\nMore.\n")
        XCTAssertEqual(plan.name, "Bread")
        XCTAssertEqual(plan.sections.first?.text, "A page.\n\nAnd an app.")
        XCTAssertEqual(plan.sections.dropFirst(5).map(\.title), ["Also in the plan", "Stack", "Empty one", "Second title"])
        XCTAssertEqual(plan.sections.dropFirst(5).map(\.text), ["Read this first.", "Swift.", "", "More."])
        XCTAssertEqual(Set(plan.sections.map(\.id)).count, plan.sections.count, "each can be told apart")
    }

    func testEveryWordIsSomewhere() {
        let source = whole + "\n\n<!-- hidden: 500 a month -->\n[x]: http://a.b \"title\"\n\n## Cares\nBrown.\n"
        let plan = Plan(markdown: source)
        let shown = ([plan.name ?? ""] + plan.sections.flatMap { [$0.title, $0.text] }).joined(separator: "\n")
        for line in source.split(separator: "\n") {
            let words = line.drop { "# ".contains($0) }
            XCTAssertTrue(shown.contains(words), String(line))
        }
    }

    func testAPlainTitleIsNoName() {
        for title in ["# Direction", "# Direction brief", "# Flight plan", "# Plan"] { XCTAssertNil(Plan(markdown: title + "\n").name, title) }
        XCTAssertEqual(Plan(markdown: "# Direction: Saturday Bread").name, "Saturday Bread")
    }

    /// The sections `guide-start` writes. Its brief is approved on the stage too, when its agent asks.
    func testGuideStartsBrief() {
        let plan = Plan(markdown: "# Direction\n\n## Product\nBread.\n\n## Stack\nto be chosen\n\n## Scope\nOrders.\n\n## Cost\nFree.\n\n## Cares\nBrown.\n")
        XCTAssertEqual(plan.sections.map(\.text), ["Bread.", "", "Orders.", "", "Free.", "to be chosen", "Brown."])
    }

    // MARK: What changed

    func testWhatChanged() {
        let old = Plan(markdown: whole)
        let new = Plan(markdown: whole.replacingOccurrences(of: "Paying online. Delivery.", with: "Delivery.")
            .replacingOccurrences(of: "# Saturday Bread", with: "# Sunday Bread") + "\n\n## Cares\nBrown.\n")
        let changes = Plan.changes(from: old, to: new)
        XCTAssertEqual(changes.map(\.after.title), ["Name", "Not yet", "Cares"])
        XCTAssertEqual(changes.map(\.before.text), ["Saturday Bread", "Paying online. Delivery.", ""])
        XCTAssertEqual(changes.map(\.after.text), ["Sunday Bread", "Delivery.", "Brown."])
        XCTAssertEqual(Plan.changes(from: new, to: old).map(\.after.text), ["Saturday Bread", "Paying online. Delivery.", ""], "a part taken out is a change")
        XCTAssertEqual(Plan.changes(from: old, to: old), [])
    }
}
