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
    var history: [EstimateChange]
    var now: Date
    /// The swarm's waves as raw `TaskSet` waves, ascending: a wave's user-visible number is its
    /// 1-based position here, so an outside blocker's wave 0 does not number the swarm's.
    private(set) var waves: [Int]

    init(set: TaskSet, snapshot: ETASnapshot? = nil, review: ETAResult? = nil, history: [EstimateChange] = [], now: Date) {
        self.snapshot = snapshot; self.review = review; self.history = history; self.now = now
        waves = Self.displayWaves(set, progress: snapshot?.progress)
    }

    var result: ETAResult? { snapshot?.result ?? review }

    /// When the result's minutes count from.
    var origin: Date { snapshot?.computedAt ?? now }

    func badge(_ node: TaskSet.Node) -> ETAFormat.Badge? {
        TaskInspector.etaBadge(node, snapshot: snapshot, review: review, now: now)
    }

    /// "Wave 2 · ~40m" for a swarm wave, whose span is simulated; "Wave 1" (its plain, 1-based raw
    /// number) for a band of outside blockers only.
    func waveLabel(_ wave: Int) -> String {
        guard let index = Self.displayIndex(of: wave, in: waves) else { return ETAFormat.waveLabel(wave + 1, span: nil) }
        return ETAFormat.waveLabel(index, span: result?.waveSpans[wave])
    }

    /// The 1-based position of raw `wave` among the swarm's `waves`; nil for a wave with no swarm task.
    static func displayIndex(of wave: Int, in waves: [Int]) -> Int? {
        waves.firstIndex(of: wave).map { $0 + 1 }
    }

    /// The swarm's waves: a released plan's own progress, else those of its released tasks, else
    /// (before release) those of the tasks it would create.
    static func displayWaves(_ set: TaskSet, progress: WaveProgress?) -> [Int] {
        if let progress { return progress.waves }
        let released = WaveProgress.of(set).waves
        return released.isEmpty ? Set(set.swarmNodes(released: false).map(\.wave)).sorted() : released
    }

    /// One history row: "<who> · ~<to>m · <reason>"; the reason, when there is none, leaves no trailing " · ".
    static func historyRow(_ change: EstimateChange) -> String {
        ([sourceLabel(change.source), "~\(change.to)m"] + [change.reason].compactMap { $0 }).joined(separator: " · ")
    }

    static func sourceLabel(_ source: String) -> String {
        if source == "plan" { return "planned" }
        if source == "review" { return "edited in review" }
        if source.hasPrefix("intake:") { return "a later plan" }
        if source.hasPrefix("reestimate:") { return "after wave \(source.dropFirst("reestimate:".count))" }
        return source
    }
}
