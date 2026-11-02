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

    // MARK: - D1: refit

    /// The first fit always happens; afterwards only a change the user did not make refits, so a
    /// review edit (or its undo) keeps the camera where the user put it.
    func testRefitsOnlyBeforeTheFirstFitOrOutsideReview() {
        XCTAssertTrue(TaskGraphCanvas.shouldRefit(fitted: nil, editing: true), "never fitted yet")
        XCTAssertTrue(TaskGraphCanvas.shouldRefit(fitted: nil, editing: false))
        XCTAssertTrue(TaskGraphCanvas.shouldRefit(fitted: 41, editing: false), "a new round's graph, outside review")
        XCTAssertFalse(TaskGraphCanvas.shouldRefit(fitted: 41, editing: true), "a review edit or undo")
    }

    // MARK: - D3: pan and zoom about a point

    private let viewport = CGSize(width: 600, height: 400)

    func testZoomKeepsTheGraphPointUnderThePointer() {
        let camera = DAGCamera(scale: 0.8, center: CGPoint(x: 120, y: -40))
        let pointer = CGPoint(x: 450, y: 90)
        let before = camera.graphPoint(fromViewPoint: pointer, viewport: viewport)
        let zoomed = TaskGraphCanvas.zoomed(camera, by: 2.5, about: pointer, viewport: viewport)
        XCTAssertEqual(zoomed.scale, 2, accuracy: 1e-9)
        let after = zoomed.graphPoint(fromViewPoint: pointer, viewport: viewport)
        XCTAssertEqual(after.x, before.x, accuracy: 1e-9)
        XCTAssertEqual(after.y, before.y, accuracy: 1e-9)
    }

    func testZoomAtTheCentreKeepsTheCentre() {
        let camera = DAGCamera(scale: 1, center: CGPoint(x: 10, y: 20))
        let zoomed = TaskGraphCanvas.zoomed(camera, by: 0.5, about: CGPoint(x: 300, y: 200), viewport: viewport)
        XCTAssertEqual(zoomed.center, camera.center)
        XCTAssertEqual(zoomed.scale, 0.5)
    }

    /// At the scale limit the zoom stops, and the point under the pointer still stays put.
    func testZoomClampsToTheScaleRange() {
        let camera = DAGCamera(scale: 3, center: .zero)
        let pointer = CGPoint(x: 100, y: 50)
        let before = camera.graphPoint(fromViewPoint: pointer, viewport: viewport)
        let zoomed = TaskGraphCanvas.zoomed(camera, by: 10, about: pointer, viewport: viewport)
        XCTAssertEqual(zoomed.scale, TaskGraphCanvas.scaleRange.upperBound)
        let after = zoomed.graphPoint(fromViewPoint: pointer, viewport: viewport)
        XCTAssertEqual(after.x, before.x, accuracy: 1e-9)
        XCTAssertEqual(after.y, before.y, accuracy: 1e-9)
        XCTAssertEqual(TaskGraphCanvas.zoomed(camera, by: 0.0001, about: pointer, viewport: viewport).scale,
                       TaskGraphCanvas.scaleRange.lowerBound)
    }

    /// The graph follows the fingers: a scroll of (dx, dy) screen points moves the picture by the same.
    func testPanMovesThePictureWithTheScroll() {
        let camera = DAGCamera(scale: 2, center: CGPoint(x: 50, y: 50))
        let panned = TaskGraphCanvas.panned(camera, by: CGSize(width: 40, height: -20))
        XCTAssertEqual(panned.center, CGPoint(x: 30, y: 60))
        XCTAssertEqual(panned.scale, 2)
        let g = CGPoint(x: 70, y: 10)
        let moved = g.applying(panned.transform(viewport: viewport))
        let was = g.applying(camera.transform(viewport: viewport))
        XCTAssertEqual(moved.x - was.x, 40, accuracy: 1e-9)
        XCTAssertEqual(moved.y - was.y, -20, accuracy: 1e-9)
    }

    // MARK: - D7: follow the focus

    func testFollowLeavesAVisibleCardAlone() {
        let camera = DAGCamera(scale: 1, center: .zero)
        XCTAssertNil(TaskGraphCanvas.following(camera, rect: CGRect(x: -90, y: -28, width: 180, height: 56), viewport: viewport))
    }

    func testFollowCentresAnOffScreenCardAtTheSameScale() throws {
        let camera = DAGCamera(scale: 0.8, center: .zero)
        let card = CGRect(x: 900, y: 300, width: 180, height: 56)
        let moved = try XCTUnwrap(TaskGraphCanvas.following(camera, rect: card, viewport: viewport))
        XCTAssertEqual(moved.scale, 0.8)
        XCTAssertEqual(moved.center, CGPoint(x: card.midX, y: card.midY))
        let edge = CGRect(x: 300 / 0.8 - 100, y: -28, width: 180, height: 56)
        XCTAssertNotNil(TaskGraphCanvas.following(camera, rect: edge, viewport: viewport), "half off the right edge")
    }

    // MARK: - D4, D6: what a card says

    private func node(_ set: TaskSet, _ id: String) throws -> TaskSet.Node { try XCTUnwrap(set.node(id)) }

    private var mixed: TaskSet {
        let pre = Precondition(status: "open", assignee: nil)
        return TaskSet(changeSet: ChangeSet(graphObservedAt: .distantPast, ops: [
            .createBead(NewBead(tempId: "t1", title: "Font menu", type: "task", priority: 2, description: "d")),
            .editBead(id: "fd-9", set: FieldSet(title: "Resolve font"), pre: pre, delivery: nil),
        ]), graph: GraphSnapshot(beads: ["fd-9": BeadSnapshot(id: "fd-9", title: "Font", status: "open")]))
    }

    /// The subline has the id a person knows, type and priority; never a raw `new:` id.
    func testSublineShowsTheShownIDAndNeverATempID() throws {
        var set = mixed
        let status = TaskGraphCanvas.statusWord(try node(set, "new:t1").status)
        XCTAssertEqual(TaskGraphCanvas.subline(try node(set, "new:t1")), "P2 · task · \(status)")
        XCTAssertTrue(TaskGraphCanvas.subline(try node(set, "fd-9")).hasPrefix("fd-9 · "))
        set.nodes[set.nodes.firstIndex { $0.id == "new:t1" }!].releasedID = "fd-123"
        XCTAssertEqual(TaskGraphCanvas.subline(try node(set, "new:t1")), "fd-123 · P2 · task · \(status)")
    }

    func testAccessibilityLabelOmitsATempIDAndSaysDrift() throws {
        var set = mixed
        let new = try node(set, "new:t1")
        XCTAssertEqual(TaskGraphCanvas.accessibilityLabel(new), "Font menu, new, \(TaskGraphCanvas.statusWord(new.status)), wave 1")
        XCTAssertFalse(TaskGraphCanvas.accessibilityLabel(new).contains("new:"))
        let i = set.nodes.firstIndex { $0.id == "fd-9" }!
        set.nodes[i].drift = .drifted(reason: "claimed", suggested: nil)
        let label = TaskGraphCanvas.accessibilityLabel(set.nodes[i])
        XCTAssertTrue(label.hasPrefix("Font, fd-9, edit, "), label)
        XCTAssertTrue(label.hasSuffix(", drifted"), label)
        set.nodes[i].drift = .impossible(reason: "gone")
        XCTAssertTrue(TaskGraphCanvas.accessibilityLabel(set.nodes[i]).hasSuffix(", can't apply"))
    }

    /// The card's corner badges: the change origin (an existing task has none, its dashed outline
    /// says it), then drift.
    func testCardBadgesAreOriginThenDrift() throws {
        var set = mixed
        XCTAssertEqual(TaskGraphCanvas.cardBadges(try node(set, "new:t1")).map(\.text), ["New"])
        let i = set.nodes.firstIndex { $0.id == "fd-9" }!
        set.nodes[i].drift = .drifted(reason: "claimed", suggested: nil)
        XCTAssertEqual(TaskGraphCanvas.cardBadges(set.nodes[i]).map(\.text), ["Edit", "Drifted"])
        set.nodes[i].drift = .impossible(reason: "gone")
        XCTAssertEqual(TaskGraphCanvas.cardBadges(set.nodes[i]).map(\.text), ["Edit", "Can't apply"])
        set.nodes[i].origin = .existing
        set.nodes[i].drift = .holds
        XCTAssertEqual(TaskGraphCanvas.cardBadges(set.nodes[i]).map(\.text), [])
    }

    // MARK: - D10: search dimming follows a rename

    func testSearchKeyChangesWithATitleOrLabel() {
        var set = mixed
        let before = TaskGraphCanvas.searchKey(set)
        set.nodes[0].title = "Typeface menu"
        XCTAssertNotEqual(TaskGraphCanvas.searchKey(set), before)
        let renamed = TaskGraphCanvas.searchKey(set)
        set.nodes[0].labels = ["ui"]
        XCTAssertNotEqual(TaskGraphCanvas.searchKey(set), renamed)
        let labelled = TaskGraphCanvas.searchKey(set)
        set.nodes[0].status = .done
        XCTAssertEqual(TaskGraphCanvas.searchKey(set), labelled, "a status change does not touch the search")
    }
}
