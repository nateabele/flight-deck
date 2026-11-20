import FleetKit
import Foundation
import IntakeKit

/// What the task views and the inspector show of a plan's ETA (spec §9.1): the live snapshot once
/// the intake is released, the review's own simulation before that, and the estimate history.
struct TaskETA: Equatable {
    /// Released only.
    var snapshot: ETASnapshot?
    /// Review only: the simulation over the review's tasks at the default cap.
    var review: ETAResult?
    /// Released with no swarm running it (no `snapshot`): what its swarms' logs say the tasks took
    /// (`IntakeService.loggedActuals`), so a done task keeps its actual.
    var actuals: TaskActuals?
    var history: [EstimateChange]
    var now: Date

    init(snapshot: ETASnapshot? = nil, review: ETAResult? = nil, actuals: TaskActuals? = nil,
         history: [EstimateChange] = [], now: Date) {
        self.snapshot = snapshot; self.review = review; self.actuals = actuals; self.history = history; self.now = now
    }

    var result: ETAResult? { snapshot?.result ?? review }

    /// When the result's minutes count from.
    var origin: Date { snapshot?.computedAt ?? now }

    func badge(_ node: TaskSet.Node) -> ETAFormat.Badge? {
        TaskInspector.etaBadge(node, snapshot: snapshot, review: review, actuals: actuals, now: now)
    }

    /// The node's time is a median stand-in ("~?"): the swarm's snapshot says so once released;
    /// before that, the review simulated a task that has no estimate of its own.
    static func isFallback(_ node: TaskSet.Node, snapshot: ETASnapshot?, review: ETAResult?) -> Bool {
        snapshot?.fallbacks.contains(node.id) ?? (node.estimateMinutes == nil && review?.start[node.id] != nil)
    }

    /// "Wave 2 · ~40m": the planned wave number (`wave` is the raw `TaskSet` wave, so always
    /// `wave + 1`) and, for a wave with swarm tasks the simulation ran, its span. A band of outside
    /// blockers only, or no result at all, gives the plain "Wave 2".
    func waveLabel(_ wave: Int) -> String {
        ETAFormat.waveLabel(wave + 1, span: result?.waveSpans[wave])
    }

    /// One history row: "<who> · ~25m · <reason>", the estimate rounded as every ETA is; the reason,
    /// when there is none, leaves no trailing " · ".
    static func historyRow(_ change: EstimateChange) -> String {
        ([sourceLabel(change.source), ETAFormat.duration(Double(change.to))] + [change.reason].compactMap { $0 })
            .joined(separator: " · ")
    }

    static func sourceLabel(_ source: String) -> String {
        if source == "plan" { return "planned" }
        if source == "review" { return "edited in review" }
        if source.hasPrefix("intake:") { return "a later plan" }
        if source.hasPrefix("reestimate:") { return "after wave \(source.dropFirst("reestimate:".count))" }
        return source
    }
}
