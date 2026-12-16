import GuideKit
import XCTest
@testable import FlightDeck

/// What the stage says and offers for each state of its model.
@MainActor
final class StageFaceTests: XCTestCase {
    private let key = GuideKey(label: "My regulars", says: "My regulars. They already know us.")

    private func face(_ turn: GuideStage.Turn, keys: [GuideKey] = [], saying: String? = nil, building: String? = nil,
                      approval: GuideStage.Approval = .notReady, canKeep: Bool = false, product: Bool = false, folded: Bool = false) -> StageFace {
        StageFace(turn: turn, keys: keys, saying: saying, building: building, approval: approval, canKeepOldPlan: canKeep,
                  hasProduct: product, isFolded: folded, agent: "Claude")
    }

    func testTheirTurnOffersTheKeysAndTheEmptyLines() {
        let face = face(.theirs, keys: [key])
        XCTAssertEqual(face.keys, [key])
        XCTAssertFalse(face.keysAreDimmed)
        XCTAssertTrue(face.canTalk)
        XCTAssertEqual(face.lamp, .theirs)
    }

    func testWordsInThePromptDimTheKeysAndSayWhatToDo() {
        let face = face(.typing, keys: [key])
        XCTAssertEqual(face.line, "Press Return to send yours.")
        XCTAssertEqual(face.keys, [key])
        XCTAssertTrue(face.keysAreDimmed)
        XCTAssertFalse(face.canTalk, "a click on the plan would type over them too")
    }

    func testWhileTheAgentWorksThereIsNothingToPress() {
        let face = face(.working, keys: [key])
        XCTAssertEqual(face.keys, [])
        XCTAssertFalse(face.canTalk)
        XCTAssertEqual(face.lamp, .working)
    }

    func testBuildingIsSaidInTheAgentsWords() {
        XCTAssertEqual(face(.working, building: "Adding your prices").line, "Adding your prices")
        XCTAssertEqual(face(.working, saying: key.says, building: "Adding your prices").detail, "“My regulars. They already know us.”")
    }

    func testADialogComesBeforeEverything() {
        let readable = face(.dialog, keys: [key], approval: .ready(digest: "d"))
        XCTAssertEqual(readable.keys, [key])
        XCTAssertNil(readable.approve, "approving must wait for the question in the terminal")
        let unreadable = face(.dialog, approval: .changed(digest: "d"), canKeep: true)
        XCTAssertEqual(unreadable.line, "Claude is asking you something in the terminal.")
        XCTAssertEqual(unreadable.detail, "Choose with the arrow keys, then press Return.", "nobody is born knowing that")
        XCTAssertNil(unreadable.approve)
        XCTAssertEqual(unreadable.lamp, .asking)
    }

    /// The folded keys have no room for a note, so the line above them says it.
    func testWhatIsKnownOfTheFolderIsSaidWhereverTheStageStands() {
        let yes = GuideKey(label: "Yes, I trust this folder", says: "Yes", note: GuideStage.newFolderNote), no = GuideKey(label: "No, exit", says: "No")
        XCTAssertEqual(face(.dialog, keys: [yes, no], folded: true).detail, "Flight Deck just made this empty folder for you.")
        XCTAssertEqual(face(.dialog, keys: [yes, no]).detail, "Press one, or answer in the terminal.")
        XCTAssertEqual(StageKeyGrid.fit([yes, no], width: 386).rows, [[0], [1]], "a line of its own for the sentence")
        XCTAssertEqual(StageKeyGrid.fit([key, no], width: 386).rows, [[0, 1]])
    }

    func testAnAgentThatCannotAnswerSaysSo() {
        func face(_ turn: GuideStage.Turn, _ trouble: GuideStage.Trouble) -> StageFace {
            StageFace(turn: turn, keys: [], approval: .ready(digest: "d"), trouble: trouble, agent: "Claude")
        }
        let signedOut = face(.theirs, .signedOut)
        XCTAssertEqual(signedOut.line, "Claude is not signed in")
        XCTAssertEqual(signedOut.detail, "Type /login in the terminal, then press Return.")
        XCTAssertEqual(signedOut.lamp, .asking)
        XCTAssertFalse(signedOut.canTalk)
        XCTAssertEqual(face(.theirs, .failed).line, "Claude could not answer")
        XCTAssertEqual(face(.typing, .signedOut).line, "Press Return to send yours.", "they are writing the command")
    }

    func testApprovalNamesTheTextItIsFor() {
        XCTAssertEqual(face(.theirs, approval: .ready(digest: "d")).approve, .plan(digest: "d"))
        XCTAssertEqual(face(.theirs, approval: .changed(digest: "e"), canKeep: true).approve, .change(digest: "e", canKeepOld: true))
        XCTAssertEqual(face(.theirs, approval: .changed(digest: "e")).approve, .change(digest: "e", canKeepOld: false))
        for approval in [GuideStage.Approval.notReady, .approved] { XCTAssertNil(face(.theirs, approval: approval).approve) }
    }

    /// The button it would name is not there.
    func testTheFoldedStageSendsThemToThePlan() {
        XCTAssertTrue(face(.theirs, approval: .ready(digest: "d")).detail!.contains("Looks right"))
        XCTAssertFalse(face(.theirs, approval: .ready(digest: "d"), folded: true).detail!.contains("Looks right"))
    }

    func testTheAgentIsCalledByItsName() {
        XCTAssertEqual(StageFace(turn: .dialog, keys: [], agent: "Codex").line, "Codex is asking you something in the terminal.")
    }

    // MARK: Plan or product

    func testTheProductTakesThePlansPlace() {
        let url = URL(string: "http://localhost:3000")!
        XCTAssertEqual(StageSurface.shown(product: nil, approval: .approved, asked: .product), .plan)
        XCTAssertEqual(StageSurface.shown(product: url, approval: .approved, asked: nil), .product)
        XCTAssertEqual(StageSurface.shown(product: url, approval: .approved, asked: .plan), .plan)
    }

    /// Behind the product nobody would see that it waits for them.
    func testAPlanThatWaitsForApprovalComesForward() {
        let url = URL(string: "http://localhost:3000")!
        XCTAssertEqual(StageSurface.shown(product: url, approval: .changed(digest: "d"), asked: nil), .plan)
        XCTAssertEqual(StageSurface.shown(product: url, approval: .ready(digest: "d"), asked: nil), .plan)
        XCTAssertEqual(StageSurface.shown(product: url, approval: .changed(digest: "d"), asked: .product), .product)
    }

    // MARK: Rows

    func testEveryChangeIsOnThePlanEvenAPartThatIsGone() {
        let what = GuideKit.PlanSection(kind: .what, text: "A page"), later = GuideKit.PlanSection(kind: .later, text: "Delivery")
        let cost = GuideKit.PlanSection(kind: .cost)
        let gone = GuideKit.PlanSection(kind: .other, title: "Privacy", text: "A week", id: "privacy")
        let rows = StageRow.rows(plan: [what, later, cost], changes: [
            .init(before: GuideKit.PlanSection(kind: .later), after: later),
            .init(before: GuideKit.PlanSection(kind: .cost, text: "Free"), after: cost),
            .init(before: gone, after: GuideKit.PlanSection(kind: .other, title: "Privacy", id: "privacy")),
        ])
        XCTAssertEqual(rows.map(\.id), ["what", "later", "cost", "privacy"])
        XCTAssertEqual(rows.map(\.mark), [nil, .added, .removed, .removed])
        XCTAssertEqual(rows[3].spoken, "Taken out. It was: A week")
    }

    func testANewNameIsSaidUnderTheName() {
        let old = Plan(name: "Bread", sections: Plan.empty.sections), new = Plan(name: "Saturday Bread", sections: Plan.empty.sections)
        let rows = StageRow.rows(plan: new.sections, changes: Plan.changes(from: old, to: new))
        XCTAssertEqual(rows.map(\.id), ["name", "what", "who", "first", "later", "cost"])
        XCTAssertEqual(rows[0].mark, .changed)
    }

    /// The skill writes the plan, GuideKit reads it and the stage shows it. This is the skill's own template,
    /// as it ships, through the other two: the five parts, under the very headings it writes, and nothing beside them.
    func testTheSkillsPlanIsTheOneTheStageShows() throws {
        let pack = try XCTUnwrap(GuidePluginLocation.directory(bundle: Bundle(for: Self.self)))
        let skill = try String(contentsOf: GuidePluginLocation.skillFile("new-project", in: pack), encoding: .utf8)
        let template = try XCTUnwrap(skill.components(separatedBy: "\n```\n").first { $0.hasPrefix("# A short name") })
        let headings = template.components(separatedBy: "\n").filter { $0.hasPrefix("## ") }.map { String($0.dropFirst(3)) }

        let empty = Plan(markdown: template)
        XCTAssertEqual(empty.name, "A short name for the product")
        XCTAssertTrue(StageRow.rows(plan: empty.sections, changes: []).allSatisfy { $0.section.isEmpty })

        let written = Plan(markdown: headings.reduce("# Saturday Bread\n") { $0 + "## \($1)\nAbout \($1)\n\n" })
        let rows = StageRow.rows(plan: written.sections, changes: [])
        XCTAssertEqual(rows.map(\.title), headings)
        XCTAssertEqual(rows.map(\.section.text), headings.map { "About \($0)" })
        XCTAssertEqual(written.sections.map(\.kind), [.what, .who, .first, .later, .cost])
        XCTAssertTrue(written.isComplete)
    }

    func testOnlyTheNextEmptyLineSaysWhatItIsFor() {
        func prompts(_ filled: Set<String>, pointedAt: String? = nil) -> [String?] {
            let rows = Plan.empty.sections.map {
                StageRow(section: filled.contains($0.id) ? GuideKit.PlanSection(kind: $0.kind, text: "x") : $0, before: nil)
            }
            return rows.map { StageRow.prompt(for: $0, in: rows, isPointedAt: $0.id == pointedAt) }
        }
        let click = "Click to talk about this"
        XCTAssertEqual(prompts([]), ["Start here: say it in your own words", nil, nil, nil, nil])
        XCTAssertEqual(prompts(["what"]), [nil, click, nil, nil, nil])
        XCTAssertEqual(prompts(["what", "first"], pointedAt: "cost"), [nil, click, nil, nil, click])
        XCTAssertEqual(prompts(["what", "who", "first", "later", "cost"], pointedAt: "what"), [nil, nil, nil, nil, nil])
    }

    func testALineKeepsEverythingButTheLookOfItsMarker() {
        XCTAssertEqual(StageLine.lines(of: "- Loaves\n  - Rye\n1. First\n\n**Bold** [x](https://a.b \"t\")"), [
            StageLine(marker: "•", text: "Loaves"), StageLine(indent: 1, marker: "•", text: "Rye"),
            StageLine(marker: "1.", text: "First"), StageLine(text: ""), StageLine(text: "**Bold** [x](https://a.b \"t\")"),
        ])
        XCTAssertEqual(StageLine.lines(of: "a\u{200B}b"), [StageLine(text: "a‹U+200B›b")], "what draws nothing is spelled out")
    }

    // MARK: Keyboard

    func testTheKeyboardGoesRoundAndStartsAtWhatIsAsked() {
        let items: [StageItem] = [.section("who"), .approve, .key(0), .key(1), .hide]
        XCTAssertEqual(StageCursor.entry(in: items), .approve)
        XCTAssertEqual(StageCursor.entry(in: [.section("who"), .key(0), .hide]), .key(0))
        XCTAssertEqual(StageCursor.entry(in: [.hide]), .hide)
        XCTAssertEqual(StageCursor.moved(from: .hide, by: 1, in: items), .section("who"))
        XCTAssertEqual(StageCursor.moved(from: .section("who"), by: -1, in: items), .hide)
        XCTAssertEqual(StageCursor.moved(from: .key(3), by: 1, in: items), .section("who"), "a key that has gone")
        XCTAssertNil(StageCursor.moved(from: nil, by: 1, in: []))
    }
}
