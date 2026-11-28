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
    ///   - basis: the wording the releasing intake's estimates were written under, which every line
    ///     carries. A review edit takes it too: it replaces an estimate of this same intake, so it
    ///     inherits that estimate's basis. An update to another intake's task is this intake's wording.
    static func estimateChanges(steps: [ApplyStep], applied: Int, idMap: [String: String],
                                ops: [ChangeOp], stable: [Int], reviewEdited: [Int: Set<TaskSet.Field>],
                                live: GraphSnapshot, intake: UUID, at date: Date,
                                basis: EstimateBasis? = nil) -> [EstimateChange] {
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
                                          source: edited.contains(bead.tempId) ? "review" : "plan", at: date, basis: basis))
            case .update(let id, let set):
                guard let minutes = set.estimateMinutes else { continue }
                // `from` is the live graph read at release: the value this write overwrites, and
                // fresher than the triage-time `graph.json`.
                out.append(EstimateChange(task: id, from: live.beads[id]?.estimatedMinutes, to: minutes,
                                          source: "intake:\(intake.uuidString)", at: date, basis: basis))
            default: break
            }
        }
        return out
    }

    /// Each change with the intake whose history it goes in, the releasing intake first. An update
    /// (`intake:<id>`) to a task an earlier intake of the project created (the task is in that
    /// intake's `release.idMap`) is that intake's, so its calibration and its inspector see it; every
    /// other line, and an update to a task no intake created, stays with the releasing intake.
    func historyOwners(_ changes: [EstimateChange], releasing id: UUID, project: String) -> [(intake: UUID, changes: [EstimateChange])] {
        let key = Self.projectKey(project)
        var creator: [String: UUID] = [:]
        for intake in intakes where intake.id != id && Self.projectKey(intake.projectPath) == key {
            guard let release = intake.release else { continue }
            for task in release.idMap.values where creator[task] == nil { creator[task] = intake.id }
        }
        var out: [(intake: UUID, changes: [EstimateChange])] = [(id, [])]
        for change in changes {
            let owner = change.source.hasPrefix("intake:") ? creator[change.task] ?? id : id
            if let at = out.firstIndex(where: { $0.intake == owner }) {
                out[at].changes.append(change)
            } else {
                out.append((owner, [change]))
            }
        }
        return out
    }
}
