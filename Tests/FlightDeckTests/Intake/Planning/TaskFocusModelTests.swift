import IntakeKit
import XCTest
@testable import FlightDeck

final class TaskFocusModelTests: XCTestCase {
    private func set(_ ids: String...) -> TaskSet {
        TaskSet(changeSet: ChangeSet(graphObservedAt: .distantPast, ops: ids.map {
            .createBead(NewBead(tempId: $0, title: $0, priority: 2, description: "d", acceptance: "a", labels: [], taskKind: "task"))
        }), graph: nil)
    }

    func testClearOfAReplacedViewLeavesTheNewerSet() {
        let a = set("a"), b = set("b")
        let model = TaskFocusModel()
        model.show(a)
        model.show(b)                 // the new view appeared first
        model.clear(ifShowing: a)     // then the old one disappeared
        XCTAssertEqual(model.tasks, b)
        XCTAssertTrue(model.hasTasks)
    }

    func testClearOfTheShownSetEmptiesIt() {
        let a = set("a")
        let model = TaskFocusModel()
        model.show(a)
        model.focus = "new:a"
        model.clear(ifShowing: a)
        XCTAssertNil(model.tasks)
        XCTAssertNil(model.focus)
        XCTAssertFalse(model.hasTasks)
    }

    /// I2: focus moving from field B to field A can report A first; Release's ⌘↩ stays given up
    /// while A has the keyboard, and comes back only once no field has it.
    func testFieldFocusMovingBetweenFieldsKeepsTheShortcutHeld() {
        let model = TaskFocusModel()
        model.fieldFocus("B", true)
        model.fieldFocus("A", true)    // the new field reports first
        model.fieldFocus("B", false)   // then the old one lets go
        XCTAssertTrue(model.editingField, "A still has the keyboard")
        model.fieldFocus("A", false)
        XCTAssertFalse(model.editingField)
    }

    /// I3: editability comes from the view that shows the set, and a republish of an edited set
    /// keeps it; the view going away takes it with it.
    func testEditableHoldsAcrossARepublishAndClearsWithTheView() {
        let a = set("a"), edited = set("a", "b")
        let model = TaskFocusModel()
        model.show(a, editable: true)
        model.fieldFocus("new:a|title", true)
        model.show(edited, editable: true)
        XCTAssertTrue(model.editable)
        XCTAssertTrue(model.editingField)
        model.clear(ifShowing: edited)
        XCTAssertFalse(model.editable)
        XCTAssertFalse(model.editingField)
    }
}
