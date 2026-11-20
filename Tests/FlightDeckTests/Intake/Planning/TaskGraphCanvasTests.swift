import AppKit
import FleetKit
import IntakeKit
import SwiftUI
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

    func testCardBadgesIncludeTheEstimate() throws {
        let set = mixed
        let queued = ETAFormat.Badge(text: "~25m", overrun: false)
        let cards = TaskGraphCanvas.cardBadges(try node(set, "new:t1"), eta: queued)
        XCTAssertEqual(cards.map(\.text), ["New", "~25m"], "after the origin and drift")
        XCTAssertEqual(cards.last?.color, .secondary)
        let late = TaskGraphCanvas.cardBadges(try node(set, "new:t1"), eta: ETAFormat.Badge(text: "31m / ~25m", overrun: true))
        XCTAssertEqual(late.last?.color, .orange)
        XCTAssertEqual(TaskGraphCanvas.cardBadges(try node(set, "new:t1"), eta: nil).map(\.text), ["New"])
    }

    /// Wave 1 holds an outside blocker only; the swarm's first wave is "Wave 2". Every label is unique.
    func testBandLabelCarriesTheWaveSpan() throws {
        let set = TaskSet(changeSet: ChangeSet(graphObservedAt: .distantPast, ops: [
            .createBead(NewBead(tempId: "a", title: "A", description: "d", estimateMinutes: 30)),
            .createBead(NewBead(tempId: "b", title: "B", description: "d", estimateMinutes: 10)),
            .addEdge(from: .new("a"), to: .existing("fd-9"), kind: .blocks),
            .addEdge(from: .new("b"), to: .new("a"), kind: .blocks),
        ]), graph: GraphSnapshot(beads: ["fd-9": BeadSnapshot(id: "fd-9", title: "Font", status: "open")]))
        let a = try node(set, "new:a"), b = try node(set, "new:b")
        XCTAssertEqual([try node(set, "fd-9").wave, a.wave, b.wave], [0, 1, 2])
        let input = ETAInput(tasks: [.init(id: a.id, state: .queued(work: 30)), .init(id: b.id, dependsOn: [a.id], state: .queued(work: 10))], cap: 3)
        let review = ProjectETA.simulate(input, waves: [a.id: a.wave, b.id: b.wave])
        let eta = TaskETA(review: review, now: Date(timeIntervalSince1970: 0))
        let labels = (0...2).map { TaskGraphCanvas.bandLabel($0, eta: eta) }
        XCTAssertEqual(labels, ["Wave 1", "Wave 2 · ~30m", "Wave 3 · ~10m"], "the blocker's band: plain, no span")
        XCTAssertEqual(Set(labels).count, labels.count)
    }

    /// With no estimates there is no ETA, and the bands are numbered exactly as before the feature.
    func testBandLabelsAreUnchangedWithNoEstimates() throws {
        let set = TaskSet(changeSet: ChangeSet(graphObservedAt: .distantPast, ops: [
            .createBead(NewBead(tempId: "a", title: "A", description: "d")),
            .createBead(NewBead(tempId: "b", title: "B", description: "d")),
            .addEdge(from: .new("a"), to: .existing("fd-9"), kind: .blocks),
            .addEdge(from: .new("b"), to: .new("a"), kind: .blocks),
        ]), graph: GraphSnapshot(beads: ["fd-9": BeadSnapshot(id: "fd-9", title: "Font", status: "open")]))
        XCTAssertNil(IntakeService.reviewETA(set), "nothing estimated, nothing simulated")
        let eta = TaskETA(review: IntakeService.reviewETA(set), now: Date(timeIntervalSince1970: 0))
        XCTAssertEqual((0...2).map { TaskGraphCanvas.bandLabel($0, eta: eta) }, ["Wave 1", "Wave 2", "Wave 3"])
        XCTAssertEqual((0...2).map { TaskGraphCanvas.bandLabel($0, eta: nil) }, ["Wave 1", "Wave 2", "Wave 3"])
        XCTAssertEqual(set.nodes.map { TaskGraphCanvas.bandLabel($0.wave, eta: eta) }.sorted(), ["Wave 1", "Wave 2", "Wave 3"],
                       "the Outline's rows read the same label")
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

    // MARK: - Round 2, m3: a filter change refits, except the review's own show-dropped after a drop

    func testAFilterChangeRefitsUnlessItShowsTheDropJustMade() {
        typealias F = TaskGraphCanvas.Filters
        let off = F(related: false, dropped: false)
        XCTAssertTrue(TaskGraphCanvas.filterChangeRefits(from: off, to: F(related: true, dropped: false), afterDrop: false))
        XCTAssertTrue(TaskGraphCanvas.filterChangeRefits(from: off, to: F(related: false, dropped: true), afterDrop: false),
                      "the user showed Dropped")
        XCTAssertFalse(TaskGraphCanvas.filterChangeRefits(from: off, to: F(related: false, dropped: true), afterDrop: true),
                       "the review showed the ghost of the drop just made")
        XCTAssertTrue(TaskGraphCanvas.filterChangeRefits(from: off, to: F(related: true, dropped: false), afterDrop: true),
                      "a drop does not excuse a Related change")
        XCTAssertTrue(TaskGraphCanvas.filterChangeRefits(from: F(related: false, dropped: true), to: off, afterDrop: true))
    }

    // MARK: - Round 2, I1 and I2: who a scroll belongs to

    typealias Route = CanvasScrollRoute

    func testStepsFromThePhases() {
        XCTAssertEqual(Route.step(phase: .began, momentum: []), .begin)
        XCTAssertEqual(Route.step(phase: .mayBegin, momentum: []), .begin)
        XCTAssertEqual(Route.step(phase: .changed, momentum: []), .change)
        XCTAssertEqual(Route.step(phase: .ended, momentum: []), .lift, "momentum may follow; the gesture is not over")
        XCTAssertEqual(Route.step(phase: [], momentum: .began), .momentum)
        XCTAssertEqual(Route.step(phase: [], momentum: .changed), .momentum)
        XCTAssertEqual(Route.step(phase: [], momentum: .ended), .end)
        XCTAssertEqual(Route.step(phase: [], momentum: .cancelled), .end)
        XCTAssertEqual(Route.step(phase: [], momentum: []), .single, "a mouse wheel's notch")
    }

    /// In the review takeover a plain scroll pans; in the page only ⌘-scroll is the canvas's.
    func testWhatAScrollOverTheCanvasDoes() {
        XCTAssertEqual(Route.action(over: true, command: false, inPage: false), .pan)
        XCTAssertEqual(Route.action(over: true, command: true, inPage: false), .zoom)
        XCTAssertEqual(Route.action(over: true, command: false, inPage: true), .pass, "the page scrolls")
        XCTAssertEqual(Route.action(over: true, command: true, inPage: true), .zoom)
        XCTAssertEqual(Route.action(over: false, command: true, inPage: false), .pass)
    }

    /// Decided once, when the gesture begins, and kept through its momentum.
    func testAGestureKeepsItsOwnerToTheEndOfItsMomentum() {
        var route = Route()
        XCTAssertEqual(route.route(.begin, over: true, command: false, inPage: false), .pan)
        XCTAssertEqual(route.route(.change, over: false, command: false, inPage: false), .pan, "the pointer left the canvas")
        XCTAssertEqual(route.route(.change, over: false, command: true, inPage: false), .pan, "⌘ pressed mid-gesture")
        XCTAssertEqual(route.route(.end, over: false, command: false, inPage: false), .pan, "the last momentum event")
        XCTAssertEqual(route.route(.change, over: true, command: false, inPage: false), .pass, "no gesture: nothing latched")

        XCTAssertEqual(route.route(.begin, over: false, command: false, inPage: false), .pass, "began over the inspector")
        XCTAssertEqual(route.route(.change, over: true, command: false, inPage: false), .pass, "its momentum crossing the canvas")
        XCTAssertEqual(route.route(.end, over: true, command: false, inPage: false), .pass)

        XCTAssertEqual(route.route(.begin, over: true, command: true, inPage: true), .zoom)
        XCTAssertEqual(route.route(.change, over: true, command: false, inPage: true), .zoom, "⌘ let go during momentum")
    }

    /// A gesture that lifts with no momentum does not lend its owner to the next one, even when
    /// the next one's `began` was taken by another monitor (the pinned bar's).
    func testALiftedGestureDoesNotLatchTheNext() {
        var route = Route()
        XCTAssertEqual(route.route(.begin, over: true, command: true, inPage: true), .zoom)
        XCTAssertEqual(route.route(.lift, over: true, command: false, inPage: true), .zoom)
        XCTAssertEqual(route.route(.change, over: true, command: false, inPage: true), .pass, "a new gesture, its began unseen")
        XCTAssertEqual(route.route(.change, over: true, command: false, inPage: true), .pass)

        _ = route.route(.begin, over: true, command: false, inPage: false)
        XCTAssertEqual(route.route(.lift, over: false, command: false, inPage: false), .pan)
        XCTAssertEqual(route.route(.momentum, over: false, command: false, inPage: false), .pan, "momentum after the lift")
        XCTAssertEqual(route.route(.momentum, over: false, command: false, inPage: false), .pan)
        XCTAssertEqual(route.route(.end, over: false, command: false, inPage: false), .pan)
    }

    func testAWheelNotchIsDecidedOnItsOwn() {
        var route = Route()
        _ = route.route(.begin, over: true, command: false, inPage: false)
        XCTAssertEqual(route.route(.single, over: false, command: false, inPage: false), .pass)
        XCTAssertEqual(route.route(.change, over: true, command: false, inPage: false), .pass, "a notch clears the latch")
        XCTAssertEqual(route.route(.single, over: true, command: false, inPage: false), .pan)
    }

    // MARK: - Round 2: the catcher, hosted

    private struct Hosted: View {
        let inPage: Bool
        var body: some View {
            if inPage {
                ScrollView {
                    VStack(spacing: 0) {
                        Color.gray.frame(height: 200).background(CanvasScrollCatcher { _ in })
                        Color.clear.frame(height: 800)
                    }
                }
                .overlay(alignment: .top) { Color.red.frame(height: 40) }
            } else {
                Color.gray.background(CanvasScrollCatcher { _ in })
            }
        }
    }

    private func host(inPage: Bool) -> (NSWindow, CanvasScrollCatcher.CatcherView) {
        let host = NSHostingView(rootView: Hosted(inPage: inPage).frame(width: 400, height: 300))
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 400, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        host.layoutSubtreeIfNeeded()
        func find(_ view: NSView) -> CanvasScrollCatcher.CatcherView? {
            (view as? CanvasScrollCatcher.CatcherView) ?? view.subviews.lazy.compactMap(find).first
        }
        return (window, find(host)!)
    }

    /// I1: only the part of the canvas on screen and on top is the canvas's; a bar pinned over it is not.
    @MainActor
    func testTheCatcherOwnsOnlyItsVisibleTopmostPart() throws {
        let (window, page) = host(inPage: true)
        defer { window.close() }
        XCTAssertTrue(page.isInPage)
        // Window points: origin bottom-left, 300 high. The pinned bar covers y 260...300.
        XCTAssertTrue(page.owns(windowPoint: NSPoint(x: 200, y: 200)), "the canvas, in view")
        XCTAssertFalse(page.owns(windowPoint: NSPoint(x: 200, y: 285)), "under the pinned bar")
        XCTAssertFalse(page.owns(windowPoint: NSPoint(x: 200, y: 40)), "below the canvas")

        let (other, takeover) = host(inPage: false)
        defer { other.close() }
        XCTAssertFalse(takeover.isInPage)
        XCTAssertTrue(takeover.owns(windowPoint: NSPoint(x: 200, y: 150)))
    }

    /// I1: scrolled half out of the page, the hidden half is not the canvas's.
    @MainActor
    func testTheCatcherDoesNotOwnItsScrolledAwayPart() throws {
        let (window, page) = host(inPage: true)
        defer { window.close() }
        let scroll = try XCTUnwrap(page.enclosingScrollView)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 150))
        scroll.reflectScrolledClipView(scroll.contentView)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        // The canvas's lower 50 points are now at window y 250...300 — under the bar — and its top is off screen.
        XCTAssertFalse(page.owns(windowPoint: NSPoint(x: 200, y: 285)))
        XCTAssertFalse(page.owns(windowPoint: NSPoint(x: 200, y: 200)), "below what is left of it")
    }
}
