import XCTest
@testable import FleetKit

final class ETAFormatTests: XCTestCase {
    private let posix = Locale(identifier: "en_US_POSIX")
    private let utc = TimeZone(identifier: "UTC")!

    /// 2026-11-20 16:40 UTC.
    private var t1640: Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        return cal.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 16, minute: 40))!
    }

    private func line(remaining: Double, etaAt: Date?, paused: Bool = false,
                      reestimatedAfterWave: Int? = nil, reestimating: Bool = false,
                      waitingOutside: Int = 0) -> String {
        ETAFormat.progressLine(remaining: remaining, etaAt: etaAt, paused: paused,
                               reestimatedAfterWave: reestimatedAfterWave, reestimating: reestimating,
                               waitingOutside: waitingOutside, locale: posix, timeZone: utc)
    }

    func testAFailedReestimateShowsItsError() {
        func failed(_ error: String?, reestimating: Bool = false) -> String {
            ETAFormat.progressLine(remaining: 30, etaAt: nil, paused: false, reestimatedAfterWave: nil, reestimating: reestimating,
                                   waitingOutside: 0, reestimateError: error, locale: posix, timeZone: utc)
        }
        XCTAssertEqual(failed("Codex exited 255"), "~30m left · re-estimate failed: Codex exited 255")
        XCTAssertEqual(failed(nil), "~30m left")
        XCTAssertEqual(failed("Codex exited 255", reestimating: true), "~30m left · re-estimating…", "a retry under way shows that")
        XCTAssertLessThan(failed(String(repeating: "x", count: 500)).count, 150, "a long error is cut")
    }

    func testDuration() {
        XCTAssertEqual(ETAFormat.duration(23), "~25m")
        XCTAssertEqual(ETAFormat.duration(2), "~5m")
        XCTAssertEqual(ETAFormat.duration(62), "~1h")
        XCTAssertEqual(ETAFormat.duration(160), "~2h 45m")
    }

    func testBadge() {
        XCTAssertEqual(ETAFormat.badge(estimate: 25, isFallback: false, elapsed: nil, actual: nil),
                       .init(text: "~25m", overrun: false))
        XCTAssertEqual(ETAFormat.badge(estimate: 25, isFallback: true, elapsed: nil, actual: nil).text, "~?")
        XCTAssertEqual(ETAFormat.badge(estimate: 25, isFallback: false, elapsed: 18.7, actual: nil),
                       .init(text: "18m / ~25m", overrun: false))
        XCTAssertEqual(ETAFormat.badge(estimate: 25, isFallback: false, elapsed: 31, actual: nil).overrun, true)
        XCTAssertEqual(ETAFormat.badge(estimate: 25, isFallback: false, elapsed: nil, actual: 32).text,
                       "32m (est ~25m)")
        XCTAssertEqual(ETAFormat.badge(estimate: nil, isFallback: false, elapsed: nil, actual: 32).text, "32m")
    }

    /// A badge's estimate is rounded like every other ETA (spec §5), in all three states.
    func testBadgeEstimatesAreRounded() {
        for (minutes, shown) in [(23, "~25m"), (90, "~1h 30m"), (240, "~4h")] {
            XCTAssertEqual(ETAFormat.badge(estimate: minutes, isFallback: false, elapsed: nil, actual: nil).text, shown)
            XCTAssertEqual(ETAFormat.badge(estimate: minutes, isFallback: false, elapsed: 10, actual: nil).text, "10m / \(shown)")
            XCTAssertEqual(ETAFormat.badge(estimate: minutes, isFallback: false, elapsed: nil, actual: 32).text, "32m (est \(shown))")
        }
    }

    func testNonFiniteAndNegativeTimesNeverTrap() {
        XCTAssertEqual(ETAFormat.duration(.nan), "~5m")
        XCTAssertEqual(ETAFormat.duration(.infinity), "~5m")
        XCTAssertEqual(ETAFormat.duration(-.infinity), "~5m")
        XCTAssertEqual(ETAFormat.badge(estimate: 25, isFallback: false, elapsed: .nan, actual: nil),
                       .init(text: "~25m", overrun: false), "a non-finite elapsed is not available")
        XCTAssertEqual(ETAFormat.badge(estimate: 25, isFallback: false, elapsed: 12, actual: .infinity).text, "12m / ~25m",
                       "a non-finite actual is not available")
        XCTAssertEqual(ETAFormat.badge(estimate: 25, isFallback: false, elapsed: -3, actual: nil).text, "0m / ~25m")
        XCTAssertEqual(ETAFormat.badge(estimate: 25, isFallback: false, elapsed: nil, actual: -1).text, "0m (est ~25m)")
        XCTAssertNil(ETAFormat.wholeMinutes(.nan))
        XCTAssertEqual(ETAFormat.wholeMinutes(-2), 0)
        XCTAssertEqual(ETAFormat.wholeMinutes(18.9), 18)
    }

    /// The badge shows whole minutes, so overrun is judged on them: 25.5 against 25 reads "25m".
    func testOverrunIsJudgedOnTheFlooredElapsed() {
        XCTAssertFalse(ETAFormat.badge(estimate: 25, isFallback: false, elapsed: 25.5, actual: nil).overrun)
        XCTAssertTrue(ETAFormat.badge(estimate: 25, isFallback: false, elapsed: 26, actual: nil).overrun)
    }

    func testWaveLabel() {
        XCTAssertEqual(ETAFormat.waveLabel(2, span: 38), "Wave 2 · ~40m")
        XCTAssertEqual(ETAFormat.waveLabel(2, span: nil), "Wave 2")
        XCTAssertEqual(ETAFormat.waveLabel(2, of: 3, span: 38), "Wave 2 of 3 · ~40m")
        XCTAssertEqual(ETAFormat.waveLabel(2, of: 3, span: nil), "Wave 2 of 3")
    }

    func testClock() {
        XCTAssertEqual(ETAFormat.clock(t1640, locale: posix, timeZone: utc), "4:40 PM")
    }

    func testProgressLine() {
        XCTAssertEqual(line(remaining: 110, etaAt: t1640, reestimatedAfterWave: 2),
                       "~1h 45m left · done ≈ 4:40 PM · re-estimated after wave 2")
        XCTAssertEqual(line(remaining: 110, etaAt: nil, paused: true), "~1h 45m of work left · paused")
        XCTAssertEqual(line(remaining: 110, etaAt: t1640, reestimating: true),
                       "~1h 45m left · done ≈ 4:40 PM · re-estimating…")
        XCTAssertEqual(line(remaining: 30, etaAt: t1640, waitingOutside: 2),
                       "at least ~30m left · done ≈ 4:40 PM · waiting on 2 outside tasks")
        XCTAssertEqual(line(remaining: 30, etaAt: t1640, waitingOutside: 1),
                       "at least ~30m left · done ≈ 4:40 PM · waiting on 1 outside task")
    }

    func testReviewLine() {
        XCTAssertEqual(ETAFormat.reviewLine(minutes: 160, cap: 3), "~2h 45m at 3 agents")
    }
}
