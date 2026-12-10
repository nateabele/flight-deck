import FleetKit
import Foundation
import IntakeKit

/// Agent sessions grouped under their Flight Control intake in the sidebar.
///
/// A session is in an intake's group when it is an agent of a live (not stopped) swarm working for
/// that intake, and the agent is not done. That is the rule the phone sees too: `SwarmWireProjection`
/// sends exactly those swarms and agents, and the phone groups them with the same
/// `IntakeSessionGrouping`. Sessions opened by hand and Run Ready Tasks agents stay loose.
///
/// Open/closed is this Mac's own state (`collapsedIntakes`); the phone keeps its own.
extension SessionStore {
    static let collapsedIntakesKey = "SidebarCollapsedIntakes"

    static func loadCollapsedIntakes(_ defaults: UserDefaults = .standard) -> Set<UUID> {
        Set((defaults.stringArray(forKey: collapsedIntakesKey) ?? []).compactMap(UUID.init(uuidString:)))
    }

    /// The project's intake groups in the order they draw: newest intake first, as the Intakes list
    /// orders them. Empty when Flight Control has no swarm here, without building any service.
    func intakeGroups(for repo: Repo) -> [IntakeSessionGrouping.Group] {
        if let override = intakeGroupsOverride { return override(repo) }
        guard !repo.sessions.isEmpty, let swarms = swarmServiceIfBuilt else { return [] }
        // Newest first, so an agent named by two swarms belongs to the newer one.
        let records = swarms.liveRecords(forProject: repo.url.standardizedFileURL.path).reversed()
        var owner: [UUID: UUID] = [:]
        for record in records {
            guard let intake = record.intake else { continue }
            for agent in record.agents where agent.state != .done && owner[agent.session] == nil {
                owner[agent.session] = intake
            }
        }
        guard !owner.isEmpty else { return [] }
        let intakes = Set(owner.values)
            .compactMap { id in intakeService.intake(id).map { (id: id, created: $0.createdAt) } }
            .sorted { $0.created != $1.created ? $0.created > $1.created : $0.id.uuidString < $1.id.uuidString }
            .map(\.id)
        return IntakeSessionGrouping.group(sessions: repo.sessions.map(\.id), intakes: intakes,
                                           intakeOf: { owner[$0] }).groups
    }

    /// The group a session is drawn in, if any.
    func intakeGroup(containing session: UUID) -> (repo: Repo.ID, group: IntakeSessionGrouping.Group)? {
        guard let repo = repos.first(where: { $0.sessions.contains { $0.id == session } }) else { return nil }
        return intakeGroups(for: repo).first { $0.sessions.contains(session) }.map { (repo.id, $0) }
    }

    func isIntakeCollapsed(_ intake: UUID) -> Bool { collapsedIntakes.contains(intake) }

    /// Closes or opens one intake's group. Ids of intakes that no longer exist are dropped on the
    /// way, so the saved set never outgrows the intakes there are.
    func setIntakeCollapsed(_ collapsed: Bool, intake: UUID) {
        var next = collapsedIntakes.filter { $0 == intake || intakeService.intake($0) != nil }
        if collapsed { next.insert(intake) } else { next.remove(intake) }
        storeCollapsedIntakes(next)
    }

    func toggleIntakeCollapsed(_ intake: UUID) {
        setIntakeCollapsed(!isIntakeCollapsed(intake), intake: intake)
    }

    /// ← and → with a session selected that is drawn in an intake's group: close or open that
    /// group, the way ← and → close and open a selected project. Returns whether the key was the
    /// sidebar's (a session in a group was selected), not whether anything changed.
    @discardableResult
    func setSelectedIntakeCollapsed(_ collapsed: Bool) -> Bool {
        guard selectedProjectID == nil, let session = selectedSessionID,
              let (_, group) = intakeGroup(containing: session) else { return false }
        setIntakeCollapsed(collapsed, intake: group.intake)
        return true
    }

    /// A closed intake row stands in for its sessions the way a closed project's header does: the
    /// most demanding thing any of them is doing (`collapsedStatus(forProjectAt:)`).
    func collapsedStatus(forSessions ids: [UUID]) -> SessionStatus? {
        guard var best = ids
            .compactMap({ statuses[$0] })
            .filter({ $0.activity != .idle })
            .max(by: { $0.activity.summaryRank < $1.activity.summaryRank })
        else { return nil }
        best.subagentCount = 0
        return best
    }

    /// Opens the intake in its project's view, selected in the Intakes list: what a click on the
    /// row's title does (the chevron toggles instead).
    func openIntake(_ intake: UUID, inProject id: Repo.ID) {
        guard let repo = repos.first(where: { $0.id == id }) else { return }
        selectProject(id)
        intakeService.select(intake, inProject: repo.url.standardizedFileURL.path)
    }
}
