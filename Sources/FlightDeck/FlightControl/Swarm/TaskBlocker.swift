import Foundation
import IntakeKit

/// A swarm task whose agent said BLOCKED: and waits on a person: what the task card's Blocked
/// section shows and where its reply goes (`SwarmService.blockers(project:)`).
struct TaskBlocker: Equatable {
    let task: String
    let session: UUID
    let agentName: String
    /// The text after `BLOCKED:`.
    let summary: String
    /// The fields the agent asked for; nil when it asked in words only.
    let form: BlockerForm?
    /// When the block was seen: live, the moment its line was read; after a relaunch, when the
    /// transcript last changed. Nil when neither is known.
    let since: Date?
}
