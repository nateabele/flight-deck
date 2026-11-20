import FleetKit
import Foundation
import IntakeKit

/// Task ETAs on the phone's review (spec §9.2): the Mac's numbers as whole minutes, nothing worded
/// or rounded to steps here (the phone does that, as `ETAFormat` does on the Mac).
extension IntakeService {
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
    /// (`ETASnapshot.badge`), elapsed and actual floored to whole minutes as the Mac's badge shows
    /// them. With no swarm running (no `snapshot`), a done task's actual from its swarms' logs
    /// (`loggedActuals`). Nothing for a dropped task.
    func setETA(_ task: inout WireReviewTask, _ node: TaskSet.Node, review: ETAResult?, snapshot: ETASnapshot?,
                actuals logged: TaskActuals? = nil) {
        guard !node.isDropped else { return }
        task.estimateMinutes = node.estimateMinutes
        task.estimateIsFallback = TaskETA.isFallback(node, snapshot: snapshot, review: review) ? true : nil
        if let snapshot {
            if node.status == .inProgress {
                task.elapsedMinutes = snapshot.actuals.elapsed(node.taskID, now: now()).flatMap(ETAFormat.wholeMinutes)
            }
            if node.status == .done { task.actualMinutes = snapshot.actuals.actual(node.taskID).flatMap(ETAFormat.wholeMinutes) }
            task.overrun = snapshot.badge(node, now: now())?.overrun == true ? true : nil
        } else if node.status == .done {
            task.actualMinutes = logged?.actual(node.taskID).flatMap(ETAFormat.wholeMinutes)
        }
    }
}
