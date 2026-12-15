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
    /// orders them. A tab's own stamp (`Session.intake`) decides first, so a done agent and a
    /// stopped swarm's agents stay under their intake; a live swarm's agent not stamped yet is
    /// grouped by its swarm. Empty, without building any service, when neither names an intake.
    func intakeGroups(for repo: Repo) -> [IntakeSessionGrouping.Group] {
        if let override = intakeGroupsOverride { return override(repo) }
        guard !repo.sessions.isEmpty else { return [] }
        var owner: [UUID: UUID] = [:]
        if let swarms = swarmServiceIfBuilt {
            // Newest first, so an agent named by two swarms belongs to the newer one.
            for record in swarms.liveRecords(forProject: repo.url.standardizedFileURL.path).reversed() {
                guard let intake = record.intake else { continue }
                for agent in record.agents where agent.state != .done && owner[agent.session] == nil {
                    owner[agent.session] = intake
                }
            }
        }
        for session in repo.sessions { if let intake = session.intake { owner[session.id] = intake } }
        guard !owner.isEmpty else { return [] }
        let intakes = Set(owner.values)
            .compactMap { id in intakeService.intake(id).map { (id: id, created: $0.createdAt) } }
            .sorted { $0.created != $1.created ? $0.created > $1.created : $0.id.uuidString < $1.id.uuidString }
            .map(\.id)
        return IntakeSessionGrouping.group(sessions: repo.sessions.map(\.id), intakes: intakes,
                                           intakeOf: { owner[$0] }).groups
    }

    /// Stamps every open tab that is an agent of an intake's swarm, in any state, with that intake.
    /// Runs after each swarm change; a tab already stamped keeps its stamp.
    func stampSessionIntakes() {
        guard let swarms = swarmServiceIfBuilt else { return }
        setSessionIntakes(Self.intakeStamps(records: swarms.allRecords, logs: [:], taskIntakes: [:]))
    }

    /// The one-time pass for tabs from before stamps, or from a swarm whose record a newer one
    /// replaced: the swarm records, then every swarm log's spawns, claims and reuses — by the log's
    /// own swarm when its record names an intake, else by the task, through the intakes' releases.
    func backfillSessionIntakes() {
        guard let swarms = swarmServiceIfBuilt,
              repos.contains(where: { $0.sessions.contains { $0.intake == nil } }) else { return }
        let store = SwarmStore(root: resolvedSwarmsRoot)
        let files = (try? FileManager.default.contentsOfDirectory(at: store.logDirectory, includingPropertiesForKeys: nil)) ?? []
        var logs: [UUID: [SwarmLogEntry]] = [:]
        for file in files where file.pathExtension == "jsonl" {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { continue }
            logs[id] = store.log(swarm: id)
        }
        var taskIntakes: [String: UUID] = [:]
        for intake in intakeService.intakes {
            guard let tasks = intake.release?.idMap.values else { continue }
            for task in tasks { taskIntakes[task] = intake.id }
        }
        setSessionIntakes(Self.intakeStamps(records: swarms.allRecords, logs: logs, taskIntakes: taskIntakes))
    }

    /// Session → intake from swarm records and logs. Pure, for the tests. A record's own agents win
    /// over a log; a log entry is placed by its swarm's record when that names an intake, else by
    /// its task's release.
    static func intakeStamps(records: [SwarmRecord], logs: [UUID: [SwarmLogEntry]],
                             taskIntakes: [String: UUID]) -> [UUID: UUID] {
        var stamps: [UUID: UUID] = [:]
        let byID = Dictionary(records.map { ($0.id, $0) }) { first, _ in first }
        for (swarm, entries) in logs {
            let swarmIntake = byID[swarm]?.intake
            for entry in entries where [.spawn, .claim, .reuse].contains(entry.kind) {
                guard let session = entry.session, stamps[session] == nil,
                      let intake = swarmIntake ?? entry.task.flatMap({ taskIntakes[$0] }) else { continue }
                stamps[session] = intake
            }
        }
        for record in records {
            guard let intake = record.intake else { continue }
            for agent in record.agents { stamps[agent.session] = intake }
        }
        return stamps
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
        if let selected = selectedIntakeRow() {
            setIntakeCollapsed(collapsed, intake: selected)
            return true
        }
        guard selectedProjectID == nil, let session = selectedSessionID,
              let (_, group) = intakeGroup(containing: session) else { return false }
        setIntakeCollapsed(collapsed, intake: group.intake)
        return true
    }

    /// The row ← and → open and close: what `setSelectedProjectCollapsed` and then
    /// `setSelectedIntakeCollapsed` act on.
    var selectedDisclosureRow: SidebarRow? {
        if let project = selectedProjectID {
            return selectedIntakeRow().map { .intake($0, project: project) } ?? .project(project)
        }
        guard let session = selectedSessionID, let (project, group) = intakeGroup(containing: session) else { return nil }
        return .intake(group.intake, project: project)
    }

    /// The intake whose sidebar row draws as selected in place of its project's header: the
    /// project's view is up, its Intakes list has that intake selected, and the intake has a row
    /// (it has sessions here and the project is open). Nil otherwise, and the header stays
    /// selected — an intake with no row has nowhere else to show it.
    func selectedIntakeRow(in repo: Repo) -> UUID? {
        guard selectedProjectID == repo.id else { return nil }
        let groups = intakeGroups(for: repo)
        guard !groups.isEmpty else { return nil }
        return Self.selectedIntakeRow(
            projectCollapsed: repo.isCollapsed, rows: groups.map(\.intake),
            listSelection: intakeListSelectionOverrides.map { $0[repo.id] }
                ?? intakeService.selectedIntake[IntakeService.projectKey(repo.url.path)])
    }

    /// The selected project's `selectedIntakeRow(in:)`, if a project is selected.
    func selectedIntakeRow() -> UUID? {
        guard let id = selectedProjectID, let repo = repos.first(where: { $0.id == id }) else { return nil }
        return selectedIntakeRow(in: repo)
    }

    /// Pure, for the tests: the Intakes list's selection when it has a visible row.
    static func selectedIntakeRow(projectCollapsed: Bool, rows: [UUID], listSelection: UUID?) -> UUID? {
        guard !projectCollapsed, let listSelection, rows.contains(listSelection) else { return nil }
        return listSelection
    }

    /// A closed intake row stands in for its sessions the way a closed project's header does: the
    /// most demanding thing any of them is doing (`collapsedStatus(forProjectAt:)`).
    func collapsedStatus(forSessions ids: [UUID]) -> SessionStatus? {
        guard var best = ids
            .compactMap({ sidebarStatus(for: $0) })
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
