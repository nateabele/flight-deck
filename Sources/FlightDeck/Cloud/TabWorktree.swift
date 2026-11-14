// Sources/FlightDeck/Cloud/TabWorktree.swift
import Foundation

/// Why `flightdeck new P --worktree NAME` refused. Each is a caller mistake or a git failure, and
/// none has touched the repository: every check runs before `worktree add`.
enum TabWorktreeError: Error, Equatable {
    case notARepo(String)
    case invalidName(String)
    case branchExists(String)
    case pathExists(String)
    case unknownBase(String)
    case gitFailed(String)

    /// The wire code. The CLI exits 2 for all but `worktree_failed`, which is git failing rather
    /// than the caller asking for something that cannot be.
    var code: String {
        switch self {
        case .notARepo: "worktree_not_repo"
        case .invalidName: "worktree_invalid_name"
        case .branchExists: "worktree_branch_exists"
        case .pathExists: "worktree_path_exists"
        case .unknownBase: "worktree_unknown_base"
        case .gitFailed: "worktree_failed"
        }
    }

    var message: String {
        switch self {
        case .notARepo(let path): "\(path) is not a git repository"
        case .invalidName(let name): "\"\(name)\" is not a valid new branch name"
        case .branchExists(let name): "branch \"\(name)\" already exists"
        case .pathExists(let path): "\(path) already exists"
        case .unknownBase(let ref): "\"\(ref)\" does not name a commit"
        case .gitFailed(let why): why
        }
    }
}

/// A fresh git worktree on a new branch, for a tab that runs a long job apart from the user's
/// checkout. It sits where `TeleportWorktree` and claude's own `EnterWorktree` already put
/// worktrees, `<checkout>/.claude/worktrees/<name>`, so one ignore entry covers all of them.
///
/// Like `TeleportWorktree`, the only commands run against the checkout are read-only lookups and
/// `worktree add`: never `checkout`, `reset`, `stash`, `switch`, `pull` or `clean`.
struct TabWorktree {
    static func path(checkout: String, name: String) -> String {
        (checkout as NSString).appendingPathComponent(".claude/worktrees/\(name)")
    }

    /// - Parameter base: what the branch starts from; the checkout's current `HEAD` when nil.
    /// - Returns: the new worktree's path.
    static func create(
        checkout: String, name: String, base: String?, git: GitRunning = ShellGit()
    ) throws -> String {
        // A throw here is git unable to start in `checkout`, which a folder that is gone causes.
        guard (try? git.output(["rev-parse", "--show-toplevel"], in: checkout))?.status == 0 else {
            throw TabWorktreeError.notARepo(checkout)
        }
        // `--branch` also expands `@{-1}` to a branch name, which is not the one asked for.
        let checked = try git.output(["check-ref-format", "--branch", name], in: checkout)
        guard !name.isEmpty, checked.status == 0,
              checked.output.trimmingCharacters(in: .whitespacesAndNewlines) == name
        else { throw TabWorktreeError.invalidName(name) }
        guard try git.output(["rev-parse", "--verify", "--quiet", "refs/heads/\(name)"], in: checkout).status != 0
        else { throw TabWorktreeError.branchExists(name) }

        let path = path(checkout: checkout, name: name)
        guard !FileManager.default.fileExists(atPath: path) else { throw TabWorktreeError.pathExists(path) }

        let start = base ?? "HEAD"
        guard try git.output(["rev-parse", "--verify", "--quiet", "\(start)^{commit}"], in: checkout).status == 0
        else { throw TabWorktreeError.unknownBase(start) }

        do {
            try FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            _ = try git.run(["worktree", "add", "-b", name, path, start], in: checkout)
        } catch let error as TeleportWorktreeError {
            // `run` only throws `gitFailed`, carrying git's own complaint.
            guard case .gitFailed(let why) = error else { throw error }
            throw TabWorktreeError.gitFailed(why)
        } catch {
            throw TabWorktreeError.gitFailed(error.localizedDescription)
        }
        TeleportWorktree.excludeWorktreesDirectory(of: checkout, git: git)
        return path
    }
}
