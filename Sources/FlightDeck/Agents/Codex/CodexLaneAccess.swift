import Foundation
import IntakeKit

/// The folders outside its checkout that a codex tab in a lane may write.
///
/// Codex's workspace-write sandbox stops at the checkout. In a lane that leaves out the main
/// checkout's `.beads`, so `br` could not claim or close the agent's task, and everything that
/// `git commit` writes, because a worktree's index, objects and branch are in the main checkout's
/// git folder. Probed with `codex sandbox` on codex-cli 0.177.4
/// (`docs/superpowers/notes/2026-12-15-lane-probes.md`): each folder below was needed, and the whole
/// git folder was not enough, because codex keeps the worktree's own part of it read-only unless
/// that part is named. Not among them: the git config, the hooks, and main's branch.
enum CodexLaneAccess {
    /// Real paths, always. Codex runs no command at all when a writable folder's path has a link in it.
    static func folders(for lane: LaneRef, project: String) -> [String] {
        let tasks = real(project + "/.beads").map { [$0] } ?? []
        return tasks + gitFolders(for: lane, project: project)
    }

    private static func gitFolders(for lane: LaneRef, project: String) -> [String] {
        // The branches' own folder (`fc`), so that a commit can move no branch outside it.
        let parts = lane.branch.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count > 1, !parts.contains(where: { $0.isEmpty || $0.hasPrefix(".") }),
              let git = commonGitFolder(of: project), let own = pointer(in: lane.worktree),
              // The file that names it can be edited, so it must be a worktree of this repository.
              (own as NSString).deletingLastPathComponent == git + "/worktrees"
        else { return [] }
        let space = parts.dropLast().joined(separator: "/")
        return [own, git + "/objects", git + "/refs/heads/" + space, git + "/logs/refs/heads/" + space]
    }

    /// The git folder that a checkout shares with its worktrees. The project can be a worktree or a
    /// submodule itself.
    private static func commonGitFolder(of checkout: String) -> String? {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: checkout + "/.git", isDirectory: &isFolder) else { return nil }
        if isFolder.boolValue { return real(checkout + "/.git") }
        guard let own = pointer(in: checkout) else { return nil }
        let parent = (own as NSString).deletingLastPathComponent
        return (parent as NSString).lastPathComponent == "worktrees" ? (parent as NSString).deletingLastPathComponent : own
    }

    /// Where a checkout's `.git` file points.
    private static func pointer(in checkout: String) -> String? {
        guard let text = try? String(contentsOfFile: checkout + "/.git", encoding: .utf8), text.hasPrefix("gitdir: ") else { return nil }
        let path = text.dropFirst("gitdir: ".count).trimmingCharacters(in: .newlines)
        return real(path.hasPrefix("/") ? path : checkout + "/" + path)
    }

    /// `realpath(3)`, because `resolvingSymlinksInPath` takes `/private` off again.
    private static func real(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
