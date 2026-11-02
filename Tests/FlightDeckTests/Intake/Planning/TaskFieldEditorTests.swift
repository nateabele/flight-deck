import XCTest
@testable import FlightDeck

/// A review field's draft against the plan's value: what a revert, an undo or a commit does to it,
/// focused or not.
final class TaskFieldEditorTests: XCTestCase {
    /// I1: a revert (or undo) while the field has the keyboard, with nothing typed, replaces the
    /// text, so the focus loss after it commits nothing.
    func testAValueChangeWhileFocusedResyncsAnUntypedDraft() {
        var draft = TaskFieldDraft("Renamed")
        draft.valueChanged(to: "Original", focused: true)
        XCTAssertEqual(draft.text, "Original")
        XCTAssertFalse(draft.isPending, "the focus loss after a revert commits nothing")
    }

    /// What the human typed and hasn't committed stays, even when the value moves under it.
    func testTypedTextSurvivesAValueChangeWhileFocused() {
        var draft = TaskFieldDraft("A")
        draft.text = "A typed"
        draft.valueChanged(to: "B", focused: true)
        XCTAssertEqual(draft.text, "A typed")
        XCTAssertTrue(draft.isPending)
        draft.valueChanged(to: "C", focused: false)
        XCTAssertEqual(draft.text, "C", "unfocused, the plan's value wins")
    }

    /// Discarding (Revert) drops the typing, so nothing is left to commit.
    func testDiscardDropsTheTyping() {
        var draft = TaskFieldDraft("A")
        draft.text = "A typed"
        draft.discard()
        XCTAssertEqual(draft.text, "A")
        XCTAssertFalse(draft.isPending)
    }

    /// A commit the plan keeps in its own form ("a,b" as "a, b") shows that form, and is not
    /// committed again on the next focus loss.
    func testACommittedDraftTakesThePlansForm() {
        var draft = TaskFieldDraft("ui")
        draft.text = "ui,prefs"
        XCTAssertTrue(draft.isPending)
        draft.committed()
        draft.valueChanged(to: "ui, prefs", focused: true)
        XCTAssertEqual(draft.text, "ui, prefs")
        XCTAssertFalse(draft.isPending)
    }

    func testNilIsEmpty() {
        let draft = TaskFieldDraft(nil)
        XCTAssertEqual(draft.text, "")
        XCTAssertFalse(draft.isPending)
    }
}
