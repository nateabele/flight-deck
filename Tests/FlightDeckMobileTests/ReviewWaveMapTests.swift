import FleetKit
import XCTest
@testable import FlightDeckMobile

/// The wave map's decisions: which page each task is on, which edge lines each page draws and
/// which are lit, where a swipe or a chip lands, and that an older Mac's review has no map.
@MainActor
final class ReviewWaveMapTests: XCTestCase {
    private typealias F = WaveMapFixture

    private func map(_ review: WireReleaseReview = F.review) throws -> ReviewWaveMap {
        try XCTUnwrap(ReviewWaveMap(review))
    }

    // MARK: grouping

    func testTasksGroupIntoWavesWithExistingContextAmongThem() throws {
        let map = try map()
        XCTAssertEqual(map.pages.map { $0.map(\.id) },
                       [[F.migrate, F.settings], [F.surface, F.store, F.menu, F.reset], [F.apply, F.document]])
        XCTAssertTrue(try XCTUnwrap(map.item(F.settings)).isContext)
        XCTAssertFalse(try XCTUnwrap(map.item(F.migrate)).isContext)
        XCTAssertEqual(map.title(page: 1), "Wave 2 of 3")
        XCTAssertEqual(map.neighbour(of: 1, by: -1), "Wave 1")
        XCTAssertEqual(map.neighbour(of: 1, by: 1), "Wave 3")
        XCTAssertNil(map.neighbour(of: 2, by: 1))
        XCTAssertNil(map.neighbour(of: 0, by: -1))
    }

    func testTheTitleCarriesTheWaveSpan() throws {
        let map = try map(F.reviewWithETA)
        XCTAssertEqual(map.title(page: 0), "Wave 1 of 3 · ~15m")
        XCTAssertEqual(map.title(page: 1), "Wave 2 of 3 · ~40m")
        XCTAssertEqual(try self.map(F.review).title(page: 1), "Wave 2 of 3", "no spans: the title as before")
    }

    func testPagesAreLabelledByTheirPlannedWaveNotTheirPage() throws {
        var review = F.review
        review.tasks = [F.task(0, "new:a", "A", wave: 0, status: "ready", neededBy: ["new:b"]),
                        F.task(1, "new:b", "B", wave: 3, status: "blocked", dependsOn: ["new:a"])]
        review.contextTasks = []
        review.waveSpans = [WireWaveSpan(wave: 0, minutes: 15), WireWaveSpan(wave: 3, minutes: 40)]
        let map = try map(review)
        XCTAssertEqual(map.pageCount, 2)
        XCTAssertEqual(map.title(page: 1), "Wave 4 of 4 · ~40m")
        XCTAssertEqual(map.title(page: 0), "Wave 1 of 4 · ~15m")
        XCTAssertEqual(map.neighbour(of: 0, by: 1), "Wave 4")
        XCTAssertEqual(map.neighbour(of: 1, by: -1), "Wave 1")
        review.projectETA = WireProjectETA(minutes: 60, floorMinutes: 55, cap: 3, unestimated: 0, waitingOutside: 0, waveCount: 5)
        XCTAssertEqual(try self.map(review).title(page: 1), "Wave 4 of 5 · ~40m", "the Mac's wave count wins")
    }

    func testTheEtaLineReadsAtTheCap() throws {
        XCTAssertEqual(try map(F.reviewWithETA).etaLine, "~2h 15m at 3 agents")
        XCTAssertNil(try map(F.review).etaLine)
        XCTAssertNil(try map(F.releasedWithETA).etaLine, "released: the progress line says it")
        var nothingLeft = F.reviewWithETA
        nothingLeft.projectETA?.minutes = 0
        XCTAssertNil(try map(nothingLeft).etaLine, "no work left is no ETA, not ~5m")
    }

    func testAWaveNothingSitsInIsSqueezedOut() throws {
        var review = F.review
        review.tasks = [F.task(0, "new:a", "A", wave: 0, status: "ready", neededBy: ["new:b"]),
                        F.task(1, "new:b", "B", wave: 3, status: "blocked", dependsOn: ["new:a"])]
        review.contextTasks = []
        let map = try map(review)
        XCTAssertEqual(map.pageCount, 2)
        XCTAssertEqual(map.item("new:b")?.wave, 1)
        XCTAssertEqual(map.item("new:b")?.dependsOn, ["new:a"])
    }

    func testAnEdgeToAnUnknownTaskOrOneNotRunningBackwardsDrawsNoLine() throws {
        var review = F.review
        review.tasks = [F.task(0, "new:a", "A", wave: 0, status: "ready", dependsOn: ["fd-gone"], neededBy: ["new:b"]),
                        F.task(1, "new:b", "B", wave: 0, status: "ready", dependsOn: ["new:a"])]
        review.contextTasks = nil
        let map = try map(review)
        XCTAssertEqual(map.item("new:a")?.dependsOn, [])
        XCTAssertEqual(map.item("new:a")?.neededBy, [], "same wave: not a line across an edge")
        XCTAssertEqual(map.item("new:b")?.dependsOn, [])
    }

    func testAReviewWithoutWavesHasNoMap() {
        var older = F.review
        older.tasks = older.tasks.map { var t = $0; t.wave = nil; return t }
        XCTAssertNil(ReviewWaveMap(older), "an older Mac: the list alone")
        var partial = F.review
        partial.tasks[3].neededByIDs = nil
        XCTAssertNil(ReviewWaveMap(partial))
        var empty = F.review
        empty.tasks = []
        XCTAssertNil(ReviewWaveMap(empty))
    }

    // MARK: lines

    func testThePageDrawsEachEdgeCrossingLineAndLightsOnlyTheOpenTasks() throws {
        let map = try map()
        let lines = map.lines(page: 1, selected: F.store)
        XCTAssertEqual(lines.left, [
            .init(task: F.surface, other: F.migrate, lit: false),
            .init(task: F.store, other: F.migrate, lit: true),
            .init(task: F.store, other: F.settings, lit: true),
            .init(task: F.menu, other: F.settings, lit: false),
            .init(task: F.reset, other: F.migrate, lit: false),
        ])
        XCTAssertEqual(lines.right, [
            .init(task: F.surface, other: F.apply, lit: false),
            .init(task: F.store, other: F.apply, lit: true),
            .init(task: F.store, other: F.document, lit: true),
            .init(task: F.menu, other: F.document, lit: false),
        ])
        // Menu items tapped: Store's lines dim, Menu's light.
        let swapped = map.lines(page: 1, selected: F.menu)
        XCTAssertEqual(swapped.left.filter(\.lit).map(\.other), [F.settings])
        XCTAssertEqual(swapped.right.filter(\.lit).map(\.other), [F.document])
        XCTAssertFalse(swapped.left.contains { $0.task == F.store && $0.lit })
        // The last wave has nothing leaving on the right; the first nothing coming in.
        XCTAssertEqual(map.lines(page: 2, selected: F.document).right, [])
        XCTAssertEqual(map.lines(page: 0, selected: F.migrate).left, [])
    }

    // MARK: selection

    func testAPageOpensItsFocusElseWhereASwipeFromItLands() throws {
        let map = try map()
        XCTAssertEqual(map.selection(on: 0, focus: nil), F.migrate, "nothing chosen: the first task")
        XCTAssertEqual(map.selection(on: 1, focus: F.menu), F.menu)
        XCTAssertEqual(map.selection(on: 2, focus: F.menu), F.document, "forward: what needs it")
        XCTAssertEqual(map.selection(on: 2, focus: F.store), F.apply, "the first such task in page order")
        XCTAssertEqual(map.selection(on: 0, focus: F.menu), F.settings, "back: what it waits on")
        XCTAssertEqual(map.selection(on: 2, focus: F.reset), F.apply, "nothing connects: the page's first")
        XCTAssertEqual(map.selection(on: 2, focus: F.migrate), F.apply, "two waves on, nothing direct: the first")
        XCTAssertNil(map.selection(on: 3, focus: F.migrate))
    }

    func testSwipingFollowsTheLineFromTheTaskShownNotOnlyTheOneTapped() throws {
        let map = try map()
        let model = IntakeReviewModel(id: UUID(), fetcher: nil)
        model.load(F.review)
        XCTAssertEqual(model.shownPage(in: map), 0)
        model.turn(to: 1, in: map)
        XCTAssertEqual(model.mapFocus, F.surface, "from the shown Migrate to the first task that needs it")
        model.select(F.menu, in: map)
        model.turn(to: 2, in: map)
        XCTAssertEqual(model.shownPage(in: map), 2)
        XCTAssertEqual(model.mapFocus, F.document)
        model.turn(to: 1, in: map)
        XCTAssertEqual(model.mapFocus, F.store, "back from Document: the first thing it waits on")
        model.turn(to: 1, in: map)
        XCTAssertEqual(model.mapFocus, F.store, "a turn to the page already shown moves nothing")
        model.turn(to: nil, in: map)
        XCTAssertEqual(model.shownPage(in: map), 1)
    }

    func testANewReviewThatRenumbersThePagesKeepsTheOpenTaskInView() throws {
        let model = IntakeReviewModel(id: UUID(), fetcher: nil)
        model.load(F.review)
        model.select(F.menu, in: try map())
        XCTAssertEqual(model.shownPage(in: try map()), 1)
        // Wave 1 empties (its tasks gone), so it is squeezed out and Menu's wave is page 0 now.
        var next = F.review
        next.tasks.removeAll { $0.id == F.migrate }
        next.contextTasks = []
        let renumbered = try map(next)
        XCTAssertEqual(renumbered.pageCount, 2)
        XCTAssertEqual(model.shownPage(in: renumbered), 0)
        XCTAssertEqual(renumbered.selection(on: model.shownPage(in: renumbered), focus: model.mapFocus), F.menu)
    }

    func testAChipSwipesToItsTaskAndOpensIt() throws {
        let map = try map()
        XCTAssertEqual(map.hop(to: F.settings), .init(page: 0, task: F.settings))
        XCTAssertNil(map.hop(to: "fd-unknown"))
        let model = IntakeReviewModel(id: UUID(), fetcher: nil)
        model.select(F.store, in: map)
        model.hop(to: F.settings, in: map)
        XCTAssertEqual(model.shownPage(in: map), 0)
        XCTAssertEqual(map.selection(on: 0, focus: model.mapFocus), F.settings, "the chip's task, not the swipe rule's")
        // The scroll view reports the page it was moved to; nothing more changes.
        model.turn(to: 0, in: map)
        XCTAssertEqual(model.mapFocus, F.settings)
    }

    func testADroppedRowNeverOpens() throws {
        let map = try map(F.withDrop)
        XCTAssertEqual(map.item(F.reset)?.isDropped, true)
        XCTAssertEqual(map.pages[1].map(\.id).last, F.reset, "it stays in its wave")
        let model = IntakeReviewModel(id: UUID(), fetcher: nil)
        model.select(F.reset, in: map)
        XCTAssertNil(model.mapFocus)
        XCTAssertEqual(map.selection(on: 1, focus: F.reset), F.surface)

        var allDropped = F.review
        allDropped.tasks = [F.task(0, "new:a", "A", wave: 0, status: "ready", dropped: true)]
        allDropped.contextTasks = nil
        XCTAssertNil(try self.map(allDropped).selection(on: 0, focus: nil), "nothing to open")
    }

    func testResetForgetsThePresentation() throws {
        let map = try map()
        let model = IntakeReviewModel(id: UUID(), fetcher: nil)
        model.taskView = .list
        model.hop(to: F.document, in: map)
        model.reset()
        XCTAssertEqual(model.taskView, .map)
        XCTAssertNil(model.mapFocus)
        XCTAssertEqual(model.shownPage(in: map), 0)
    }

    // MARK: words

    func testTheCardsWords() throws {
        let map = try map()
        XCTAssertEqual(ReviewWaveMap.facts(try XCTUnwrap(map.item(F.store))), "P1 · task · blocked")
        XCTAssertEqual(ReviewWaveMap.facts(try XCTUnwrap(map.item(F.settings))), "in progress")
        XCTAssertEqual(ReviewWaveMap.originBadge(try XCTUnwrap(map.item(F.store))), "New")
        XCTAssertEqual(ReviewWaveMap.originBadge(try XCTUnwrap(map.item(F.surface))), "Edit")
        XCTAssertEqual(ReviewWaveMap.originBadge(try XCTUnwrap(map.item(F.settings))), "Existing")
        XCTAssertEqual(map.chipLabel(F.settings), "Settings window · fd-12")
        XCTAssertEqual(map.chipLabel(F.store), "Store font size per project")
        XCTAssertEqual(ReviewWaveMap.statusWord("somethingNewer"), "somethingNewer")
    }
}
