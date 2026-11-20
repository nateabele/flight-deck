import FleetKit
import XCTest
@testable import FlightDeckMobile

/// A released plan's ETA words: the line that counts down, the wave line, and the task badges
/// that count up from when the review arrived.
final class ReleasedProgressModelTests: XCTestCase {
    private typealias F = WaveMapFixture
    private let now = F.etaNow

    private func progress(_ review: WireReleaseReview = F.releasedWithETA, at now: Date? = nil) -> ReleasedProgressModel? {
        ReleasedProgressModel(review: review, now: now ?? self.now)
    }

    private func task(_ id: String) -> WireReviewTask { F.releasedWithETA.tasks.first { $0.id == id }! }

    func testTheLineAndWaveLineWordTheSwarm() throws {
        let model = try XCTUnwrap(progress())
        XCTAssertTrue(model.line.hasPrefix("~1h 30m left · done ≈ "), model.line)
        XCTAssertTrue(model.line.hasSuffix(" · re-estimated after wave 1"), model.line)
        XCTAssertEqual(model.waveLine, "wave 2 of 3")
    }

    func testTheLineCountsDownFromEtaAt() throws {
        let later = try XCTUnwrap(progress(at: now.addingTimeInterval(30 * 60)))
        XCTAssertTrue(later.line.hasPrefix("~1h left · done ≈ "), later.line)
        let over = try XCTUnwrap(progress(at: now.addingTimeInterval(200 * 60)))
        XCTAssertTrue(over.line.hasPrefix("~5m left"), "never below ~5m, never negative: \(over.line)")
    }

    func testPausedSaysPaused() throws {
        var review = F.releasedWithETA
        review.projectETA?.paused = true
        review.projectETA?.etaAt = nil
        let model = try XCTUnwrap(progress(review, at: now.addingTimeInterval(30 * 60)))
        XCTAssertEqual(model.line, "~1h 30m of work left · paused · re-estimated after wave 1")
    }

    func testReestimatingAndWaitingOutsideAreSaid() throws {
        var review = F.releasedWithETA
        review.projectETA?.reestimating = true
        review.projectETA?.waitingOutside = 2
        let model = try XCTUnwrap(progress(review))
        XCTAssertTrue(model.line.hasPrefix("at least ~1h 30m left"), model.line)
        XCTAssertTrue(model.line.contains("re-estimating…"), model.line)
        XCTAssertTrue(model.line.hasSuffix("waiting on 2 outside tasks"), model.line)
    }

    func testNoProjectETABuildsNothing() {
        var review = F.releasedWithETA
        review.projectETA = nil
        XCTAssertNil(progress(review), "a Mac that predates task ETAs, or a swarm with none yet")
        XCTAssertNil(progress(F.reviewWithETA), "in review the map's header carries the ETA")
    }

    /// A plan released partway runs its released tasks like any other: the line shows for it too.
    func testAPartlyReleasedPlanHasTheLine() throws {
        var review = F.releasedWithETA
        review.state = "partiallyReleased"
        let model = try XCTUnwrap(progress(review))
        XCTAssertTrue(model.line.hasPrefix("~1h 30m left · done ≈ "), model.line)
    }

    /// Every task done: nothing is left, so there is no line, not "~5m left".
    func testNothingLeftBuildsNothing() {
        var review = F.releasedWithETA
        review.projectETA?.minutes = 0
        XCTAssertNil(progress(review))
    }

    func testBadgesFollowTheTaskThroughItsLife() {
        XCTAssertEqual(ReleasedProgressModel.badge(task(F.menu), receivedAt: now, now: now)?.text, "~25m")
        XCTAssertEqual(ReleasedProgressModel.badge(task(F.surface), receivedAt: now, now: now)?.text, "12m / ~20m")
        XCTAssertEqual(ReleasedProgressModel.badge(task(F.migrate), receivedAt: now, now: now)?.text, "18m (est ~15m)")
    }

    func testARunningBadgeCountsUpFromWhenTheReviewArrivedAndOverrunIsWorkedOutAgain() throws {
        let surface = task(F.surface)
        let at = now.addingTimeInterval(7 * 60 + 30)
        let early = try XCTUnwrap(ReleasedProgressModel.badge(surface, receivedAt: now, now: at))
        XCTAssertEqual(early.text, "19m / ~20m")
        XCTAssertFalse(early.overrun)
        let late = try XCTUnwrap(ReleasedProgressModel.badge(surface, receivedAt: now, now: now.addingTimeInterval(9 * 60)))
        XCTAssertEqual(late.text, "21m / ~20m")
        XCTAssertTrue(late.overrun, "ran past the estimate since the Mac last said")
    }

    func testAFallbackEstimateIsAQuestionMarkAndAnUnestimatedTaskHasNoBadge() throws {
        var fallback = task(F.menu)
        fallback.estimateIsFallback = true
        XCTAssertEqual(ReleasedProgressModel.badge(fallback, receivedAt: now, now: now)?.text, "~?")
        var none = task(F.menu)
        none.estimateMinutes = nil
        XCTAssertNil(ReleasedProgressModel.badge(none, receivedAt: now, now: now))
        var dropped = task(F.menu)
        dropped.isDropped = true
        XCTAssertNil(ReleasedProgressModel.badge(dropped, receivedAt: now, now: now))
    }
}
