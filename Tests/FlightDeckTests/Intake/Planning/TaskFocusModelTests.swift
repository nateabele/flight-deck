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
}
