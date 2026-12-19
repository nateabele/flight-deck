import FleetKit
import Foundation

/// The closed rows' counts (`ProjectTally`) from this Mac's own state. The phone builds the same
/// value from the wire; the rules live in FleetKit, so only the facts are gathered here.
extension SessionStore {
    /// The tally of these tabs alone: what a closed intake row says, whose plan has its own badge.
    func tally(forSessions ids: [UUID], agents: Set<UUID>? = nil, plans: Int = 0, workingPlans: Int = 0,
               swarms: Int = 0) -> ProjectTally {
        ProjectTally(tabs: ids.map { id in
            // As its own row would say it: a direction waiting on its card counts as waiting for you.
            let status = sidebarStatus(for: id)
            return .init(activity: status?.activity.rawValue, answerless: status?.answerless ?? false,
                         failed: apiErrors[id].map { $0.nextRetryAt == nil } ?? false,
                         unread: unreadIdle.contains(id), isAgent: agents?.contains(id) ?? true)
        }, plans: plans, workingPlans: workingPlans, swarms: swarms)
    }

    /// A closed project's tally. `plans` is the row's own Flight Control status: it is absorbed and
    /// published apart (`FlightControlSidebarModel`), so reading it here would build the service.
    func tally(for repo: Repo, plans: FlightControlSidebarStatus = .idle) -> ProjectTally {
        let live = swarmServiceIfBuilt?.liveRecords(forProject: repo.url.standardizedFileURL.path) ?? []
        var agents = Set(repo.sessions.filter { $0.intake != nil }.map(\.id))
        for record in live { agents.formUnion(record.agents.map(\.session)) }
        let stopped = live.filter { record in
            guard record.banner?.isEmpty == false else { return false }
            return record.intake.map { !plans.attention.contains($0) } ?? true
        }
        return tally(forSessions: repo.sessions.map(\.id), agents: agents, plans: plans.attentionCount,
                     workingPlans: plans.workingCount, swarms: stopped.count)
    }

    /// Opens a closed project on its first tab that waits on you. False when none does.
    func openWaitingSession(in repo: Repo) -> Bool {
        guard let id = repo.sessions.map(\.id).first(where: { tally(forSessions: [$0]).needsYou > 0 }) else { return false }
        setCollapsed(false, forProjectAt: repo.id)
        if let group = intakeGroup(containing: id)?.group { setIntakeCollapsed(false, intake: group.intake) }
        selectSession(id)
        return true
    }
}
