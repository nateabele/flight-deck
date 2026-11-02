import Foundation

/// Every Flight Control screen reachable from the Sessions list's `NavigationPath`. One
/// `Hashable` enum beside the existing `UUID` destination, so a session id and an intake id
/// can never be confused on the path.
enum IntakeRoute: Hashable {
    case intake(UUID)
    case round(intake: UUID, checkpoint: Int)
    case plan(intake: UUID, checkpoint: Int?)
    case reader(intake: UUID, checkpoint: Int?, block: Int?, changes: Bool)
    case clarifications(UUID)
    /// One ask thread's conversation.
    case thread(intake: UUID, thread: UUID)
    /// The read-only Rounds inspector: the intake's own configuration, or the one `preset` would
    /// seat while the fidelity is still being chosen.
    case rounds(intake: UUID, preset: String?)
    /// One task of the review, read-only; `task` is its node id (`WireReviewTask.id`).
    case reviewTask(intake: UUID, task: String)
}
