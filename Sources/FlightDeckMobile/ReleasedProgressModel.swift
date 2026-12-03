import FleetKit
import Foundation

/// A released plan's ETA words, decided here so a test can run them: the progress line that counts
/// down from `etaAt`, "wave 2 of 4", and each task's badge. The Mac sends minutes and dates
/// (`WireProjectETA`, `WireReviewTask`); the phone words them with `ETAFormat`, as the Mac's
/// released bar does, and moves the clock itself so nothing is pushed per tick.
struct ReleasedProgressModel: Equatable {
    /// "~1h 15m left · done ≈ 4:40 PM · re-estimated after wave 2"
    let line: String
    /// "wave 2 of 4"; nil while the Mac has not said which wave is in progress.
    let waveLine: String?
    /// "ETA ~1h 15m": the short form, for the summary card.
    let eta: String

    /// nil unless the plan is released (whole or partway) and the Mac sent its live ETA (from a Mac
    /// that predates task ETAs, or before the swarm has one, the section says only that it is
    /// released), and nil once no work is left: every task done is no "~5m left".
    init?(review: WireReleaseReview, now: Date) {
        guard review.state == "released" || review.state == "partiallyReleased", let eta = review.projectETA,
              eta.minutes > 0 else { return nil }
        let paused = eta.paused ?? false
        // Paused, the clock is stopped: the work left, not a time that keeps moving away.
        let remaining = paused ? Double(eta.minutes) : eta.etaAt.map { max(0, $0.timeIntervalSince(now) / 60) } ?? Double(eta.minutes)
        line = ETAFormat.progressLine(remaining: remaining, etaAt: eta.etaAt, paused: paused,
                                      reestimatedAfterWave: eta.reestimatedAfterWave,
                                      reestimating: eta.reestimating ?? false, waitingOutside: eta.waitingOutside)
        waveLine = eta.currentWave.flatMap { wave in eta.waveCount.map { "wave \(wave) of \($0)" } }
        self.eta = paused ? "ETA paused" : "ETA " + (eta.waitingOutside > 0 ? "≥ " : "") + ETAFormat.duration(remaining)
    }

    /// The task's badge: "~25m" queued, "18m / ~25m" running, "32m (est ~25m)" done; nil with
    /// nothing to say. A running task has run `elapsedMinutes` as of `receivedAt`, and every minute
    /// since is counted here, so overrun is worked out again from the same numbers.
    static func badge(_ task: WireReviewTask, receivedAt: Date, now: Date) -> ETAFormat.Badge? {
        guard !task.isDropped else { return nil }
        let elapsed = task.elapsedMinutes.map { Double($0) + max(0, now.timeIntervalSince(receivedAt) / 60) }
        let badge = ETAFormat.badge(estimate: task.estimateMinutes, isFallback: task.estimateIsFallback ?? false,
                                    elapsed: elapsed, actual: task.actualMinutes.map(Double.init))
        return badge.text.isEmpty ? nil : badge
    }
}
