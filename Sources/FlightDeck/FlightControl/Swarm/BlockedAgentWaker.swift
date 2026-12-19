import Foundation
import IntakeKit

/// Wakes a swarm agent that stopped (`BLOCKED:` or `WAITING:`) once what it waits for has landed.
/// What to wake it for is `WorkWait`'s; this reads br, types the wake, and keeps the wait in the
/// agent's record, so what lands while the app is down is still seen.
///
/// A wake counts as given only when the agent starts a turn (`turnStarted`): one that was typed may
/// be lost, and is typed again.
@MainActor
final class BlockedAgentWaker {
    static let period: TimeInterval = 60
    /// Longer than a queued prompt lives, so a wake is never in the queue twice.
    static let resendAfter: TimeInterval = SessionStore.phonePromptWindow + 300

    private unowned let service: SwarmService
    private var lastPass = Date.distantPast
    private var isRunning = false
    private var sentAt: [UUID: Date] = [:]

    init(service: SwarmService) { self.service = service }

    /// One look at every stopped agent, at most once a `period`.
    func passIfDue() async {
        let now = service.currentTime
        // A clock set back must not stop the passes until it catches up.
        guard !isRunning, !(0..<Self.period).contains(now.timeIntervalSince(lastPass)) else { return }
        lastPass = now
        isRunning = true
        defer { isRunning = false }
        await pass()
    }

    func pass() async {
        var statuses: [String: [String: String]] = [:]
        for record in service.allRecords where record.state != .stopped {
            for agent in record.agents where agent.state == .working {
                guard let task = agent.task, let said = stopped(agent.session, on: task) else { continue }
                let project = URL(fileURLWithPath: record.project, isDirectory: true)
                if statuses[record.project] == nil { statuses[record.project] = await service.backend.taskStatuses(project: project) ?? [:] }
                // Unreadable is not "nothing to wait for": the next pass asks again.
                guard let known = statuses[record.project], !known.isEmpty,
                      let dependencies = await service.backend.dependencies(of: task, project: project) else { continue }
                // Closed for br is not closed here: a task that an agent on another branch closed has not reached
                // this checkout until that branch is merged, and the agent could not use its code before.
                let wanted = WorkWait.tasks(in: said.blocked ?? "", known: Set(known.keys)).union(dependencies).subtracting([task])
                let notThere = await service.codeNotThere(wanted.filter { known[$0] == "closed" }, swarm: record)
                look(at: agent.session, task: task, statuses: known, dependencies: Set(dependencies), notThere: notThere)
            }
        }
    }

    /// What the agent said, if it still holds `task` and sits idle since it said it.
    private func stopped(_ session: UUID, on task: String) -> SessionSignals? {
        guard let (record, agent) = service.agentRecord(session), record.state != .stopped, agent.state == .working,
              agent.task == task, !service.isHandingOff(project: record.project, task: task), service.isStopped(session)
        else { return nil }
        return service.signals[session]
    }

    /// After br answered, so everything about the agent is read again.
    private func look(at session: UUID, task: String, statuses: [String: String], dependencies: Set<String>, notThere: Set<String>) {
        guard let said = stopped(session, on: task), let text = said.blocked,
              let (record, agent) = service.agentRecord(session), let controller = service.controller(id: record.id) else { return }
        var statuses = statuses
        for id in notThere { statuses[id] = "closed elsewhere" }
        let now = service.currentTime
        let stoppedAt = said.blockedAt ?? now
        var wait = agent.workWait.flatMap { $0.task == task ? $0 : nil } ?? WorkWait(task: task, since: stoppedAt)
        wait.since = max(wait.since, stoppedAt)
        let named = WorkWait.tasks(in: text, known: Set(statuses.keys))
        let wake = wait.step(.init(isForWork: said.isForWork, named: named, dependencies: dependencies), statuses: statuses, now: now)
        // Saved before anything is typed: the turn it starts reads it.
        controller.setWorkWait(wait, for: session)
        guard let wake, sentAt[session].map({ abs(now.timeIntervalSince($0)) >= Self.resendAfter }) ?? true else { return }
        // Work that landed may light the display to thaw a frozen tab, as a new task may. A look round may not.
        if wake == .lookAgain, service.host?.canReach(session) != true { return }
        guard service.sendText(WorkWait.text(wake, task: task, isForWork: said.isForWork), session) == nil else { return }
        sentAt[session] = now
        if wake == .lookAgain {
            wait.lookedAgain(now: now)
            controller.setWorkWait(wait, for: session)
        }
        controller.logWake(session, task: task, wake)
    }

    /// The agent started a turn, whoever began it.
    func turnStarted(_ session: UUID) {
        sentAt[session] = nil
        guard let (record, agent) = service.agentRecord(session), var wait = agent.workWait else { return }
        wait.turnStarted(now: service.currentTime)
        service.controller(id: record.id)?.setWorkWait(wait, for: session)
    }
}
