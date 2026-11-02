import IntakeKit
import XCTest
@testable import FlightDeck

final class TaskGraphCanvasTests: XCTestCase {
    private let rect = CGRect(x: 0, y: 0, width: 800, height: 400)
    private let start = DAGCamera(scale: 1, center: .zero)

    func testNoFitAtZeroSize() {
        XCTAssertNil(TaskGraphCanvas.fittedCamera(start, to: rect, viewport: .zero))
        XCTAssertNil(TaskGraphCanvas.fittedCamera(start, to: rect, viewport: CGSize(width: 0, height: 300)))
    }

    func testNoFitWithNothingToShow() {
        XCTAssertNil(TaskGraphCanvas.fittedCamera(start, to: .zero, viewport: CGSize(width: 600, height: 300)))
    }

    /// Zero size first, then a real one: the second still fits, and shows all of the rect.
    func testFitsOnceThereIsRoom() throws {
        XCTAssertNil(TaskGraphCanvas.fittedCamera(start, to: rect, viewport: .zero))
        let camera = try XCTUnwrap(TaskGraphCanvas.fittedCamera(start, to: rect, viewport: CGSize(width: 600, height: 300)))
        XCTAssertEqual(camera.center, CGPoint(x: 400, y: 200))
        XCTAssertLessThanOrEqual(rect.width * camera.scale, 600)
        XCTAssertLessThanOrEqual(rect.height * camera.scale, 300)
    }

    /// A card's handle is on its right edge, below where lines land; a dropped card has none.
    func testHandleHitsTheRightEdgeOfLiveCards() throws {
        var set = TaskSet(changeSet: ChangeSet(graphObservedAt: .distantPast, ops: [
            .createBead(NewBead(tempId: "a", title: "A", description: "d")),
            .createBead(NewBead(tempId: "b", title: "B", description: "d")),
        ]), graph: nil)
        let layout = TaskGraphLayout.make(set, showDropped: true)
        let rect = try XCTUnwrap(layout.positions["new:a"])
        let edge = TaskGraphCanvas.handlePoint(rect)
        XCTAssertEqual(edge.x, rect.maxX)
        XCTAssertGreaterThan(edge.y, rect.midY, "clear of the arrowheads at mid-height")
        XCTAssertEqual(TaskGraphCanvas.handle(at: edge, in: set, layout: layout, tolerance: 9), "new:a")
        XCTAssertEqual(TaskGraphCanvas.handle(at: CGPoint(x: edge.x + 8, y: edge.y), in: set, layout: layout, tolerance: 9), "new:a")
        XCTAssertNil(TaskGraphCanvas.handle(at: CGPoint(x: rect.midX, y: rect.midY), in: set, layout: layout, tolerance: 9),
                     "the middle of a card selects it; it is no handle")
        set.nodes[set.nodes.firstIndex { $0.id == "new:a" }!].isDropped = true
        XCTAssertNil(TaskGraphCanvas.handle(at: edge, in: set, layout: layout, tolerance: 9))
    }

    func testLinkLabelSaysWhichWayTheDependencyGoes() {
        XCTAssertEqual(TaskGraphCanvas.linkLabel(target: "Store font size"), "Depends on Store font size")
        XCTAssertEqual(TaskGraphCanvas.linkLabel(target: nil), "Drop on the task this one depends on")
    }

    /// m4: no handles once the cards are zoomed down to titles.
    func testHandlesOnlyAboveTheTitleOnlyZoom() {
        XCTAssertTrue(TaskGraphCanvas.showsHandles(scale: 1))
        XCTAssertTrue(TaskGraphCanvas.showsHandles(scale: TaskGraphCanvas.titleOnlyBelow))
        XCTAssertFalse(TaskGraphCanvas.showsHandles(scale: TaskGraphCanvas.titleOnlyBelow - 0.01))
    }
}
