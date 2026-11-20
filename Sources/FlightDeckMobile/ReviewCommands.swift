import FleetKit
import Foundation

/// The review's three commands, each sent only to a Mac whose detail says `review == true` (the
/// screen draws nothing that sends otherwise), and a released task's reply to its blocked agent,
/// sent only when it says `blockerReply == true`. An ack means the Mac took it; the caller reads the
/// review again, which is what shows the effect.
extension IntakeCommandModel {
    /// `action` is `drop`, `restore` or `confirm`; `op` the task's stable index (`WireReviewTask.op`).
    func reviewOp(_ op: Int, _ action: String, onAck: @escaping () -> Void) {
        let id = intake
        send(.reviewOp(op, action), command: { .intakeReviewOp(id: id, token: $0, op: op, action: action) }, onAck: onAck)
    }

    /// Acked once release has started, not when it ends: the detail then says `releasing`.
    func release(onAck: @escaping () -> Void) {
        let id = intake
        send(.release, command: { .intakeRelease(id: id, token: $0) }, onAck: onAck)
    }

    /// The Mac's refusal is a sentence ("Write a note saying what to change."), shown as it came.
    func sendBack(note: String, chosen: [String], onAck: @escaping () -> Void) {
        let id = intake
        send(.sendBack(note: note, chosen: chosen),
             command: { .intakeSendBack(id: id, token: $0, note: note, chosen: chosen) }, onAck: onAck)
    }

    /// `task` is the row's node id. The Mac words and types the reply; its refusal ("The agent's
    /// tab is closed.") shows as it came.
    func blockerReply(task: String, blocker: WireTaskBlocker, answers: [String: [String]], note: String,
                      onAck: @escaping () -> Void) {
        let id = intake
        send(.blockerReply(task: task, blockerKey: blocker.key, answers: answers, note: note),
             command: { .intakeBlockerReply(id: id, token: $0, task: task, blockerKey: blocker.key, answers: answers, note: note) },
             onAck: onAck)
    }
}
