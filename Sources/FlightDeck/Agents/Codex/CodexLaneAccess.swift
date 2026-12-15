import Foundation

/// The one folder outside its checkout that a codex tab in a lane may write: the main checkout's task
/// store. Codex's workspace-write sandbox stops at the checkout, so without it `br` could neither
/// claim nor close the agent's task.
///
/// Not what `git commit` needs, though a worktree's commits are written in the main checkout too. One
/// of those folders is the worktree's own part of the git folder, which codex protects on purpose: an
/// agent that can write it can have git run what it likes outside the sandbox. So codex asks before
/// it commits, as it does on main. `docs/superpowers/notes/2026-12-15-lane-probes.md` has the folders.
enum CodexLaneAccess {
    /// A real path, always: codex runs no command at all when a writable folder's path has a link in it.
    ///
    /// Nothing when `.beads` is a link itself. An agent in the main checkout can make one, and the
    /// folder it names would become writable from every lane.
    static func folders(project: String) -> [String] {
        guard let checkout = real(project), let tasks = real(project + "/.beads"), tasks == checkout + "/.beads" else { return [] }
        return [tasks]
    }

    /// `realpath(3)`, because `resolvingSymlinksInPath` takes `/private` off again.
    private static func real(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
