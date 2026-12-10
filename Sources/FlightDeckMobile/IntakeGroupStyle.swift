import FleetKit
import Foundation

/// The loudest thing a closed intake's sessions are doing, drawn on its row so a closed group
/// never hides a session that needs you.
enum IntakeGroupStatus: Equatable { case waiting, busy }

/// The Sessions list's intake groups, as decisions (MOBILE-UI: a decision reachable without
/// SwiftUI is one a test can run). Grouping itself is FleetKit's (`IntakeSessionGrouping`), the
/// same rule the Mac's sidebar uses; open/closed is this phone's own, per intake, and never
/// reaches the Mac.
enum IntakeGroupStyle {
    /// One project's sessions split under the intake rows the list draws. Empty when the project
    /// is collapsed, like `FleetListScreen.intakeRows`.
    struct Layout: Equatable {
        /// Intake id → its sessions, in the project's order. Only intakes with a row and at least
        /// one session appear.
        var byIntake: [UUID: [WireSession]] = [:]
        /// Every other session, in the project's order.
        var loose: [WireSession] = []
    }

    static func layout(_ project: WireProject, intakeRows: [WireIntakeSummary]) -> Layout {
        guard !project.isCollapsed else { return Layout() }
        let owner = IntakeSessionGrouping.intakeBySession(project.swarms ?? project.swarm.map { [$0] } ?? [],
                                                          intakes: project.intakes ?? [])
        let result = IntakeSessionGrouping.group(sessions: project.sessions.map(\.id), intakes: intakeRows.map(\.id),
                                                 intakeOf: { owner[$0] })
        let byID = Dictionary(project.sessions.map { ($0.id, $0) }) { first, _ in first }
        var layout = Layout()
        for group in result.groups {
            layout.byIntake[group.intake] = group.sessions.compactMap { byID[$0] }
        }
        layout.loose = result.loose.compactMap { byID[$0] }
        return layout
    }

    /// Waiting beats busy; idle, unread and unstatused sessions say nothing.
    static func status(_ sessions: [WireSession]) -> IntakeGroupStatus? {
        if sessions.contains(where: { $0.activity == "waiting" }) { return .waiting }
        if sessions.contains(where: { $0.activity == "busy" || $0.moving != nil }) { return .busy }
        return nil
    }

    // MARK: Open/closed, stored as the COLLAPSED ids (default open)

    static let storageKey = "collapsedIntakeGroups"

    static func decode(_ raw: String) -> Set<UUID> {
        Set(raw.split(separator: ",").compactMap { UUID(uuidString: String($0)) })
    }

    /// Sorted, so the same set always writes the same string.
    static func encode(_ ids: Set<UUID>) -> String {
        ids.map(\.uuidString).sorted().joined(separator: ",")
    }

    /// `ids` with `intake` flipped, less any intake no project lists any more. `listed` is nil
    /// when the phone cannot vouch for the list (not connected): nothing is pruned then, so a
    /// cold launch showing a cached fleet never forgets a closed group.
    static func toggling(_ intake: UUID, in ids: Set<UUID>, listed: Set<UUID>?) -> Set<UUID> {
        var next = ids
        if next.contains(intake) { next.remove(intake) } else { next.insert(intake) }
        if let listed { next.formIntersection(listed.union([intake])) }
        return next
    }
}
