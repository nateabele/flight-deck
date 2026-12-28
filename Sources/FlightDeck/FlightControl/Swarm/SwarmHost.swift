import Foundation

/// What a swarm needs from the session store, and nothing more. `SessionStore` conforms below.
@MainActor
protocol SwarmHost: AnyObject {
    func sessionExists(_ id: UUID) -> Bool
    /// The tab's agent is idle right now. Reuse requires it: a `/clear` typed into a running turn
    /// queues behind work that was supposed to be finished (Review Focus: human-closed task).
    func isAgentIdle(_ id: UUID) -> Bool
    /// The tab's agent is mid-turn, or has subagents or background work running.
    func isAgentWorking(_ id: UUID) -> Bool
    /// The tab's agent process is known to have ended. False when that cannot be told.
    func agentProcessEnded(_ id: UUID) -> Bool
    /// The tab's agent asks whether to trust the folder it was started in.
    func waitsForFolderTrust(_ id: UUID) -> Bool
    /// Every open tab that works in the lane at `worktree`, whichever swarm opened it.
    func tabs(inLane worktree: String) -> [UUID]
    /// Whether it is known what the tab's agent does. Right after an app start it is not.
    func knowsActivity(_ id: UUID) -> Bool
    /// A prompt can get to the tab without lighting the display: it is awake, or can be woken.
    func canReach(_ id: UUID) -> Bool
    func wakeIfAsleep(_ id: UUID)
    /// Whether `tellAgent` may be tried now: the tab is awake, its agent is idle with no question for a
    /// person, and no prompt a person has half written there is in the way. False when that cannot be told.
    func canTell(_ id: UUID) async -> Bool
    /// The conversation the tab is in.
    func conversation(_ id: UUID) -> UUID?
    /// Tells the tab's agent something from Flight Deck, if that wakes neither the tab nor the
    /// display. Whether the agent has it.
    func tellAgent(_ id: UUID, _ text: String) async -> Bool
    /// Tells the person something about a tab's work in `project`.
    func alert(_ id: UUID, project: String, title: String, body: String)
    func lastActiveAt(for id: UUID) -> Date?
    /// Every tab in `project` (a standardized path) that has a Flight Control name.
    func flywheelAgents(inProject project: String) -> [(session: UUID, agentName: String)]
}

// The app's host. `Packages/FlightControlLinux` builds this file with a host that has no tabs.
#if canImport(AppKit)
extension SessionStore: SwarmHost {
    func isAgentIdle(_ id: UUID) -> Bool { status(for: id)?.activity == .idle }

    func isAgentWorking(_ id: UUID) -> Bool {
        guard let status = status(for: id) else { return false }
        return status.activity == .busy || status.subagentCount > 0 || backgroundWorkSessions.contains(id)
    }

    func agentProcessEnded(_ id: UUID) -> Bool { agentProcessWatch.ended(id) }

    func tabs(inLane worktree: String) -> [UUID] {
        repos.flatMap(\.sessions).filter { $0.lane?.worktree == worktree }.map(\.id)
    }

    func knowsActivity(_ id: UUID) -> Bool { status(for: id) != nil }

    func waitsForFolderTrust(_ id: UUID) -> Bool { status(for: id)?.waitingFor == "folder trust" }

    /// A frozen tab's terminal is built again when it wakes, which needs a display that is on.
    func canReach(_ id: UUID) -> Bool { !sleepController.asleep.contains(id) || canCreateTerminal }

    /// Claude, and a codex thread its daemon holds, get a notice in an inbox. Any other agent has it
    /// typed at its composer, which must then be seen to be empty.
    func conversation(_ id: UUID) -> UUID? { session(for: id)?.pinnedConversationID }

    func canTell(_ id: UUID) async -> Bool {
        func isFree() -> Bool { appNotice != nil && isAgentIdle(id) && !sleepController.asleep.contains(id) }
        guard isFree(), let session = session(for: id), await !isClosedToNotices(id), isFree() else { return false }
        if session.agent == .claude { return true }
        if let inbox = codexPeerInbox(for: id), await inbox.holdsThread() { return isFree() }
        return isFree() && promptTypingComposerState(for: id).hasPrefix("boxEmpty")
    }

    /// Typing at a frozen tab wakes it, and the display with it.
    func tellAgent(_ id: UUID, _ text: String) async -> Bool {
        guard let appNotice, !sleepController.asleep.contains(id) else { return false }
        return await appNotice(id, text)
    }

    func alert(_ id: UUID, project: String, title: String, body: String) {
        notifier?.notify(sessionID: id, title: title, subtitle: URL(fileURLWithPath: project).lastPathComponent, body: body)
    }

    func flywheelAgents(inProject project: String) -> [(session: UUID, agentName: String)] {
        let key = FlywheelObserveService.key(project)
        return repos.flatMap(\.sessions).compactMap { session in
            guard let identity = session.flywheelIdentity, FlywheelObserveService.key(identity.project) == key else { return nil }
            return (session.id, identity.agentName)
        }
    }
}
#endif
