import Foundation

/// Translates a move expressed in flattened sidebar-row indices into a new `[Repo]`.
///
/// Kept as a free function over plain values rather than a method on `SessionStore` so the
/// whole reorder policy — what may move where, and what a drag does to the projects it
/// passes over — is testable without a store, a surface provider, or SwiftUI.
///
/// `nil` means "illegal move; change nothing". A legal move that happens to resolve to no
/// change returns the array unchanged, which is what `Array.move` already does.
enum SidebarReorder {
    static func apply(
        to repos: [Repo],
        rows: [SidebarRow],
        from source: IndexSet,
        to destination: Int,
        intakeOf: (Session.ID) -> UUID? = { _ in nil }
    ) -> [Repo]? {
        // The sidebar drags exactly one row; a multi-row move is not a gesture we model.
        guard source.count == 1, let from = source.first else { return nil }
        guard rows.indices.contains(from) else { return nil }
        // `destination == rows.count` is "append", and is legal.
        guard destination >= 0, destination <= rows.count else { return nil }

        switch rows[from] {
        case .empty, .intake:
            // A placeholder is a label, not a thing; an intake's place is decided by its swarm.
            return nil

        case .project(let projectID):
            guard let source = repos.firstIndex(where: { $0.id == projectID }) else { return nil }
            // The destination in *project* space is however many project headers precede it
            // in row space. This is what makes a project drag move its whole block: the
            // sessions between two headers never contribute to the count.
            let insertion = rows.prefix(destination).filter { row in
                if case .project = row { return true }
                return false
            }.count
            var updated = repos
            updated.move(fromOffsets: IndexSet(integer: source), toOffset: insertion)
            return updated

        case .session(let sessionID, let projectID):
            guard let projectIndex = repos.firstIndex(where: { $0.id == projectID }),
                  repos[projectIndex].sessions.contains(where: { $0.id == sessionID })
            else { return nil }

            // A session moves only inside its run: the unbroken stretch of session rows of the
            // same intake (`intakeOf`, nil for the project's loose sessions) it sits in. Any other
            // row ends a run, and so does a session of another intake — the last intake's sessions
            // and the loose ones that follow them have no row between them. The slot just past the run's last row is legal — it is
            // "move to the end of this run" — and anything else is refused, never clamped:
            // clamping would turn "drag into the project (or intake) below" into "drop at the
            // bottom of this one", which reads as the app ignoring the gesture it was given.
            let owner = intakeOf(sessionID)
            func isSession(_ index: Int) -> Bool {
                if case .session(let id, _) = rows[index] { return intakeOf(id) == owner }
                return false
            }
            var first = from
            while first > rows.startIndex, isSession(first - 1) { first -= 1 }
            var end = from + 1
            while end < rows.endIndex, isSession(end) { end += 1 }
            guard destination >= first, destination <= end else { return nil }

            var run: [Session.ID] = rows[first..<end].compactMap { row in
                if case .session(let id, _) = row { return id }
                return nil
            }
            run.move(fromOffsets: IndexSet(integer: from - first), toOffset: destination - first)

            // The run's sessions keep the slots they hold in the project's order and trade places
            // among themselves, so sessions in other runs (and in a collapsed intake, which draws
            // no rows) never move. With no intake rows the run is the whole project, as before.
            var updated = repos
            let members = Set(run)
            let slots = updated[projectIndex].sessions.indices.filter { members.contains(updated[projectIndex].sessions[$0].id) }
            let byID = Dictionary(uniqueKeysWithValues: updated[projectIndex].sessions.map { ($0.id, $0) })
            for (slot, id) in zip(slots, run) {
                guard let session = byID[id] else { return nil }
                updated[projectIndex].sessions[slot] = session
            }
            return updated
        }
    }
}
