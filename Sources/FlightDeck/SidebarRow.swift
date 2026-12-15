import FleetKit
import Foundation

/// One row of the sidebar, flattened.
///
/// The sidebar deliberately does not use SwiftUI `Section`s. `.onMove` is not supported on
/// a `ForEach` that yields Sections, so section-level drag would need a hand-rolled
/// `.draggable`/`.dropDestination` pair with its own insertion indicator while session rows
/// used `.onMove` — two mechanisms with two different feels. Flattening gives one `.onMove`
/// over one list, and moves the whole reorder decision into `SidebarReorder`, where it is
/// testable without instantiating any SwiftUI.
///
/// The cost is the system's sticky, styled group header. `ProjectHeaderRow` replaces that
/// header's contents wholesale anyway, so the loss is nominal.
enum SidebarRow: Identifiable, Hashable {
    case project(Repo.ID)
    case session(Session.ID, project: Repo.ID)
    /// Stands in for "this project is expanded and has no sessions". Without it, an expanded
    /// empty project is indistinguishable from a collapsed one.
    case empty(Repo.ID)
    /// A Flight Control intake whose swarm has agent sessions in this project. Its sessions follow
    /// it as `.session` rows unless it is collapsed; a project's loose sessions come after every
    /// intake. Not selectable and not movable: membership comes from the swarm.
    case intake(UUID, project: Repo.ID)

    /// What `ForEach` and `List` key a row by. A (kind, UUID) pair rather than the old
    /// `"p:<uuid>"` string: `OutlineListCoordinator`'s diff asks for `id` O(n log n) times per
    /// render, and building a String each time measured ~0.5% CPU. This is two words, hashed
    /// without allocating.
    ///
    /// The kind is still part of it: a project and its placeholder carry the same `Repo.ID`, and
    /// two rows with the same identity make `ForEach` drop one of them. The enum itself is not
    /// used as the id because `.session` also carries its project, and a session dragged to
    /// another project must keep its identity (it is the same row, moved).
    struct ID: Hashable {
        fileprivate enum Kind: UInt8 { case project, session, empty, intake }
        fileprivate let kind: Kind
        fileprivate let uuid: UUID
    }

    var id: ID {
        switch self {
        case .project(let id): return ID(kind: .project, uuid: id)
        case .session(let id, _): return ID(kind: .session, uuid: id)
        case .empty(let id): return ID(kind: .empty, uuid: id)
        case .intake(let id, _): return ID(kind: .intake, uuid: id)
        }
    }

    /// The old string form of `id`, for the one consumer that wants a String
    /// (`SidebarInputMonitor.rowIdentity`, compared for equality on mouse events only, so the
    /// allocation is off the render path).
    var identityString: String {
        switch self {
        case .project(let id): return "p:\(id.uuidString)"
        case .session(let id, _): return "s:\(id.uuidString)"
        case .empty(let id): return "e:\(id.uuidString)"
        case .intake(let id, _): return "i:\(id.uuidString)"
        }
    }

    /// The project this row belongs to, however it belongs to it.
    var projectID: Repo.ID {
        switch self {
        case .project(let id), .empty(let id): return id
        case .session(_, let project), .intake(_, let project): return project
        }
    }

    /// The tab a `.session` row draws, found by its id alone, never through the project the
    /// row names. A row keeps its identity when its tab moves to another project (see `id`). If
    /// the table renders the row as it was before the move, a lookup through that old project
    /// finds no tab and the row draws empty. On 2026-11-07 a tab the store had moved from quarry
    /// to flight-deck was drawn under quarry, then not at all.
    static func session(_ id: Session.ID, in repos: [Repo]) -> Session? {
        repos.lazy.flatMap(\.sessions).first { $0.id == id }
    }

    /// `groups` names, per project, its intakes that have agent sessions here, in the order they
    /// draw (`SessionStore.intakeGroups(for:)`). Each draws as an `.intake` row followed by its
    /// sessions, unless its id is in `collapsedIntakes`; the project's other sessions follow.
    static func rows(
        for repos: [Repo],
        groups: (Repo) -> [IntakeSessionGrouping.Group] = { _ in [] },
        collapsedIntakes: Set<UUID> = []
    ) -> [SidebarRow] {
        repos.flatMap { repo -> [SidebarRow] in
            let header: SidebarRow = .project(repo.id)
            guard !repo.isCollapsed else { return [header] }
            guard !repo.sessions.isEmpty else { return [header, .empty(repo.id)] }
            let intakeGroups = groups(repo)
            guard !intakeGroups.isEmpty else {
                return [header] + repo.sessions.map { .session($0.id, project: repo.id) }
            }
            var rows: [SidebarRow] = [header]
            var grouped = Set<UUID>()
            for group in intakeGroups {
                rows.append(.intake(group.intake, project: repo.id))
                grouped.formUnion(group.sessions)
                if !collapsedIntakes.contains(group.intake) {
                    rows += group.sessions.map { .session($0, project: repo.id) }
                }
            }
            rows += repo.sessions.filter { !grouped.contains($0.id) }.map { .session($0.id, project: repo.id) }
            return rows
        }
    }

    /// Whether a session's stamped account differs from what its own project resolves to
    /// today, for the same agent. Pure so the sidebar's marker is testable without a window —
    /// the comparison is two already-resolved ids, and that has nothing to do with SwiftUI.
    ///
    /// Quiet whenever the two ids already match (the overwhelmingly common case) and quiet
    /// too when neither resolves to anything (nothing configured to compare), so the marker
    /// only ever fires when a tab is genuinely running as a login its project would not have
    /// picked — a work session left open in a personal repo, or the reverse.
    static func accountMismatched(session sessionAccount: UUID?, project projectAccount: UUID?) -> Bool {
        sessionAccount != projectAccount
    }
}
