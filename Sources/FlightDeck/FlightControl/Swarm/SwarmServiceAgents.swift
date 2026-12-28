import Foundation
import IntakeKit

/// Which agent a tab is. Apart from `SwarmAnnotations`, whose views do not build on a server.
extension SwarmService {
    func agentRecord(_ session: UUID) -> (SwarmRecord, SwarmAgentRecord)? {
        for record in allRecords {
            if let agent = record.agent(session) { return (record, agent) }
        }
        return nil
    }

    /// Whether the tab is an agent at work on a task, in a swarm that is not stopped. False while the
    /// task is being handed to another agent.
    func holdsTask(_ session: UUID) -> Bool {
        guard let (record, agent) = agentRecord(session), record.state != .stopped, agent.state == .working,
              let task = agent.task else { return false }
        return !isHandingOff(project: record.project, task: task)
    }

    /// An agent with no task, while its swarm is not stopped: it finished or lost its last one. It may go
    /// on editing, so it can still be refused what another agent has locked, and it has no task to lock
    /// files for. One that was never prompted has done nothing yet.
    func formerAgent(_ session: UUID) -> LockService.Managed? {
        guard let (record, agent) = agentRecord(session), record.state != .stopped,
              agent.task == nil, agent.neverPrompted != true else { return nil }
        return .init(holder: LockHolder(session: session, agentName: agent.agentName, task: nil, lane: record.lockLane),
                     project: record.project, root: record.checkout)
    }

    func lastActiveAt(for session: UUID) -> Date? { host?.lastActiveAt(for: session) }
}
