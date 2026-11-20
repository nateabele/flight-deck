import FleetKit
import Foundation
import IntakeKit

/// Task ETAs on the phone's review (spec §9.2): the Mac's numbers as whole minutes, nothing worded
/// or rounded to steps here (the phone does that, as `ETAFormat` does on the Mac).
extension IntakeService {
    /// The agents the review's simulation runs at (`reviewETA`'s default, as the Mac's review bar reads it).
    static let reviewETACap = 3

    /// `result` as the card shows it. `snapshot` adds the released swarm's own: when it lands, the
    /// wave in progress (1-based, as a person counts) and the re-estimate state.
    static func wireProjectETA(_ result: ETAResult, cap: Int, snapshot: ETASnapshot? = nil) -> WireProjectETA {
        WireProjectETA(
            minutes: Int(result.makespan.rounded()), floorMinutes: Int(result.floor.rounded()), cap: cap,
            unestimated: result.unestimated, waitingOutside: result.waitingOutside, etaAt: snapshot?.etaAt,
            paused: snapshot?.paused, currentWave: snapshot?.progress.displayIndex, waveCount: snapshot?.progress.displayCount,
            reestimatedAfterWave: snapshot?.reestimatedAfterWave, reestimating: snapshot?.reestimating)
    }

    /// Each wave's span, by 0-based wave (as `WireReviewTask.wave`).
    static func wireWaveSpans(_ result: ETAResult) -> [WireWaveSpan] {
        result.waveSpans.sorted { $0.key < $1.key }.map { WireWaveSpan(wave: $0.key, minutes: Int($0.value.rounded())) }
    }

    /// The row's estimate, and once released what it has taken: the snapshot's badge numbers
    /// (`ETASnapshot.badge`), elapsed floored and actual rounded. Nothing for a dropped task.
    func setETA(_ task: inout WireReviewTask, _ node: TaskSet.Node, review: ETAResult?, snapshot: ETASnapshot?) {
        guard !node.isDropped else { return }
        task.estimateMinutes = node.estimateMinutes
        if let snapshot {
            task.estimateIsFallback = snapshot.fallbacks.contains(node.id) ? true : nil
            if node.status == .inProgress { task.elapsedMinutes = snapshot.actuals.elapsed(node.taskID, now: now()).map { Int($0) } }
            if node.status == .done { task.actualMinutes = snapshot.actuals.actual(node.taskID).map { Int($0.rounded()) } }
            task.overrun = snapshot.badge(node, now: now())?.overrun == true ? true : nil
        } else {
            task.estimateIsFallback = node.estimateMinutes == nil && review?.start[node.id] != nil ? true : nil
        }
    }
}
