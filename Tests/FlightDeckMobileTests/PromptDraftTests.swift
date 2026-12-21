import XCTest
@testable import FlightDeckMobile

/// What a reader has chosen on a question card, kept per dialog.
final class PromptDraftTests: XCTestCase {
    /// The report (2026-12-21): a new set opened on the page the last one ended on, past its
    /// first question, and the first tap threw the reader back to question one.
    func testANewDialogOpensOnItsFirstQuestionWithNothingPicked() {
        var drafts = PromptDrafts()
        drafts["toolu_A"].page = 2
        drafts["toolu_A"].picks = [0: [1], 1: [0]]
        drafts["toolu_A"].typed = [2: "teal"]
        XCTAssertEqual(drafts["toolu_B"], PromptDraft())
    }

    func testATapMovesOnFromTheQuestionItAnswered() {
        var draft = PromptDraft()
        draft.choose(question: 0, option: 1, multiSelect: false, isLast: false)
        XCTAssertEqual(draft.page, 1)
        XCTAssertEqual(draft.picks, [0: [1]])
        draft.choose(question: 1, option: 0, multiSelect: false, isLast: true)
        XCTAssertEqual(draft.page, 1, "the last question stays put for Send")
    }

    func testACheckboxTogglesAndStaysPut() {
        var draft = PromptDraft()
        draft.choose(question: 0, option: 1, multiSelect: true, isLast: false)
        draft.choose(question: 0, option: 2, multiSelect: true, isLast: false)
        draft.choose(question: 0, option: 1, multiSelect: true, isLast: false)
        XCTAssertEqual(draft.picks, [0: [2]])
        XCTAssertEqual(draft.page, 0)
    }

    /// A dialog that another one interrupts comes back where the reader left it.
    func testADialogThatReturnsKeepsItsPageAndPicks() {
        var drafts = PromptDrafts()
        drafts["toolu_A"].choose(question: 0, option: 1, multiSelect: false, isLast: false)
        drafts["toolu_B"].choose(question: 0, option: 0, multiSelect: false, isLast: true)
        XCTAssertEqual(drafts["toolu_A"].page, 1)
        XCTAssertEqual(drafts["toolu_A"].picks, [0: [1]])
    }
}
