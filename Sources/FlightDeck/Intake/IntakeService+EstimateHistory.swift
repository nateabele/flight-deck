import Foundation
import IntakeKit

extension IntakeService {
    /// The estimate changes a release wrote: one per created task that carries an estimate (from
    /// `plan`, or `review` when the human edited it), and one per `.update` that landed with a new
    /// estimate (from `intake:<id>`, with the estimate the task had before).
    ///
    /// - Parameters:
    ///   - reviewEdited: the fields the review changed, by the stable index of `ops`' source op.
    ///   - stable: for each op of `validated.ops`, its stable review index.
    static func estimateChanges(steps: [ApplyStep], applied: Int, idMap: [String: String],
                                ops: [ChangeOp], stable: [Int], reviewEdited: [Int: Set<TaskSet.Field>],
                                live: GraphSnapshot, intake: UUID, at date: Date) -> [EstimateChange] {
        var edited = Set<String>()
        for (n, op) in ops.enumerated() where reviewEdited[stable[n]]?.contains(.estimate) == true {
            switch op {
            case .createBead(let bead): edited.insert(bead.tempId)
            case .followUp(let tempId, _, _, _, _, _): edited.insert(tempId)
            default: break
            }
        }
        var out: [EstimateChange] = []
        for step in steps.prefix(applied) {
            switch step {
            case .create(let bead):
                guard let minutes = bead.estimateMinutes, let task = idMap[bead.tempId] else { continue }
                out.append(EstimateChange(task: task, from: nil, to: minutes,
                                          source: edited.contains(bead.tempId) ? "review" : "plan", at: date))
            case .update(let id, let set):
                guard let minutes = set.estimateMinutes else { continue }
                // `from` is the live graph read at release: the value this write overwrites, and
                // fresher than the triage-time `graph.json`.
                out.append(EstimateChange(task: id, from: live.beads[id]?.estimatedMinutes, to: minutes,
                                          source: "intake:\(intake.uuidString)", at: date))
            default: break
            }
        }
        return out
    }
}
