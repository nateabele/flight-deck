import FleetKit
import Foundation
import IntakeKit

/// One intake's project ETA as its swarm runs (spec §6, §9): the simulation over the live task
/// set, the clock time it lands at, the wave progress and the re-estimate state. Built by
/// `ETACoordinator` on the events that may move it (spec §5), never per tick.
struct ETASnapshot: Equatable {
    var result: ETAResult
    /// The cap `result` was simulated at (the swarm's, limited to what its pools can run together).
    var cap: Int
    var computedAt: Date
    /// `computedAt` + the makespan; nil while paused (the work left still shows).
    var etaAt: Date?
    var paused: Bool
    var progress: WaveProgress
    /// The wave after which the last re-estimate was applied, as "wave n of N" counts it
    /// (`Intake.lastReestimatedWave`).
    var reestimatedAfterWave: Int?
    /// A run is underway: it has its estimator and a lease (a deferred one never was).
    var reestimating: Bool
    /// Why the last re-estimate failed (`ReestimateRetry.lastError`), until a run applies; the
    /// released bar shows it.
    var reestimateError: String?
    var actuals: TaskActuals
    var set: TaskSet
    /// Node ids whose time is a median stand-in (`ETAInput.Task.isFallback`).
    var fallbacks: Set<String>
    /// Moves only on a spec §5 event: a task's status or estimate, a re-estimate, a pause or resume.
    private(set) var tag: String

    init(result: ETAResult, cap: Int = ProjectETA.defaultCap, computedAt: Date, etaAt: Date?, paused: Bool, progress: WaveProgress,
         reestimatedAfterWave: Int?, reestimating: Bool, actuals: TaskActuals, set: TaskSet, fallbacks: Set<String>,
         reestimateError: String? = nil) {
        self.result = result; self.cap = cap; self.computedAt = computedAt; self.etaAt = etaAt; self.paused = paused
        self.progress = progress; self.reestimatedAfterWave = reestimatedAfterWave; self.reestimating = reestimating
        self.actuals = actuals; self.set = set; self.fallbacks = fallbacks; self.reestimateError = reestimateError
        tag = Self.tag(set: set, reestimatedAfterWave: reestimatedAfterWave, reestimating: reestimating, paused: paused,
                       reestimateError: reestimateError)
    }

    /// The same snapshot with a run starting or ending, and the error it has as it was.
    func with(reestimating: Bool, reestimatedAfterWave: Int?) -> ETASnapshot {
        with(reestimating: reestimating, reestimatedAfterWave: reestimatedAfterWave, reestimateError: reestimateError)
    }

    func with(reestimating: Bool, reestimatedAfterWave: Int?, reestimateError: String?) -> ETASnapshot {
        ETASnapshot(result: result, cap: cap, computedAt: computedAt, etaAt: etaAt, paused: paused, progress: progress,
                    reestimatedAfterWave: reestimatedAfterWave, reestimating: reestimating, actuals: actuals,
                    set: set, fallbacks: fallbacks, reestimateError: reestimateError)
    }

    /// The node's estimate badge (spec §9.1); nil for a dropped task, or one with nothing to show.
    func badge(_ node: TaskSet.Node, now: Date) -> ETAFormat.Badge? {
        guard !node.isDropped else { return nil }
        let isFallback = fallbacks.contains(node.id)
        // A fallback reads "~?" whatever its number, so any stands in for the one it lacks.
        let badge = ETAFormat.badge(estimate: node.estimateMinutes ?? (isFallback ? 0 : nil), isFallback: isFallback,
                                    elapsed: node.status == .inProgress ? actuals.elapsed(node.taskID, now: now) : nil,
                                    actual: node.status == .done ? actuals.actual(node.taskID) : nil)
        return badge.text.isEmpty ? nil : badge
    }

    /// The released bar's and swarm popover's line (spec §9.1): the time left (counting down from
    /// `etaAt`; the work left while paused), when it lands, and the re-estimate state. Nil once no
    /// work is left: every swarm task is done, and "~5m left" would be wrong.
    func progressLine(now: Date) -> String? {
        guard result.makespan > 0 else { return nil }
        let remaining = paused ? result.makespan : max(0, etaAt.map { $0.timeIntervalSince(now) / 60 } ?? result.makespan)
        return ETAFormat.progressLine(remaining: remaining, etaAt: etaAt, paused: paused,
                                      reestimatedAfterWave: reestimatedAfterWave, reestimating: reestimating,
                                      waitingOutside: result.waitingOutside, reestimateError: reestimateError)
    }

    /// A digest of each node's status and estimate, in id order, and the run and pause state.
    static func tag(set: TaskSet, reestimatedAfterWave: Int?, reestimating: Bool, paused: Bool,
                    reestimateError: String? = nil) -> String {
        let nodes = set.nodes.sorted { $0.id < $1.id }
            .map { "\($0.id)=\($0.status.rawValue)/\($0.estimateMinutes.map(String.init) ?? "-")" }
        let text = nodes.joined(separator: ",") + "|\(reestimatedAfterWave.map(String.init) ?? "-")|\(reestimating)|\(paused)|\(reestimateError ?? "")"
        return IntakeDetailProjection.hash(Data(text.utf8))
    }
}
