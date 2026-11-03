// Sources/FlightDeck/Cloud/TeleportWorktree.swift
import Foundation

protocol GitRunning {
    /// Runs `git <args>` in `dir` and returns stdout; throws `TeleportWorktreeError.gitFailed`
    /// on a non-zero exit.
    func run(_ args: [String], in dir: String) throws -> String
}

enum TeleportWorktreeError: Error, Equatable {
    case noMatchingRemote(String)
    case gitFailed(String)
}

struct ShellGit: GitRunning {
    func run(_ args: [String], in dir: String) throws -> String {
        let result: GitProcess.Result
        do {
            result = try GitProcess.run(args, in: dir)
        } catch {
            throw TeleportWorktreeError.gitFailed("git \(args.joined(separator: " ")): \(error.localizedDescription)")
        }
        guard result.status == 0 else {
            throw TeleportWorktreeError.gitFailed("git \(args.joined(separator: " ")) exited \(result.status)")
        }
        return result.output
    }
}

/// Makes a fresh git worktree for `claude --teleport`, so the session never lands on (or
/// disturbs) the user's main checkout. The only commands run against `checkout` are `fetch`,
/// `config`, `worktree list`/`add`, `rev-parse`, `symbolic-ref` and `ls-remote`; never
/// `checkout`, `reset`, `stash`, `switch`, `pull` or `clean`.
struct TeleportWorktree {
    /// - Returns: the new worktree's path, `<checkout>/.claude/worktrees/teleport-<shortID>` (with a
    ///   `-2`, `-3`... suffix when taken).
    static func prepare(
        checkout: String, repo: String, branch: String?, shortID: String, git: GitRunning = ShellGit()
    ) throws -> String {
        let wanted = repo.lowercased()
        let remotes = try git.run(["config", "--get-regexp", #"^remote\..*\.url$"#], in: checkout)
        let remote = remotes.split(separator: "\n").compactMap { line -> String? in
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, CheckoutRegistry.normalizedRepo(fromRemoteURL: String(parts[1])) == wanted
            else { return nil }
            // `remote.<name>.url`, where the name may itself contain dots.
            return String(parts[0].dropFirst("remote.".count).dropLast(".url".count))
        }.first
        guard let remote else { throw TeleportWorktreeError.noMatchingRemote(repo) }

        _ = try git.run(["fetch", remote], in: checkout)

        let path = try freePath(under: checkout, shortID: shortID)
        try excludeWorktreesDirectory(of: checkout, git: git)
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true
        )

        if let branch, !branch.isEmpty, try remoteHas(branch, remote: remote, in: checkout, git: git) {
            // A branch already checked out (or merely existing locally) can't be `-b`'d again.
            let taken = try checkedOutBranches(in: checkout, git: git).contains(branch)
                || localBranchExists(branch, in: checkout, git: git)
            let local = taken ? try freeBranch("teleport/\(shortID)", in: checkout, git: git) : branch
            _ = try git.run(["worktree", "add", "-b", local, path, "\(remote)/\(branch)"], in: checkout)
        } else {
            let head = try defaultRef(of: remote, in: checkout, git: git)
            _ = try git.run(["worktree", "add", "--detach", path, head], in: checkout)
        }
        return path
    }

    /// Keeps `.claude/worktrees/` out of the main checkout's `git status`, through the
    /// repository-local `info/exclude` rather than a tracked `.gitignore`.
    private static func excludeWorktreesDirectory(of checkout: String, git: GitRunning) throws {
        let relative = try git.run(["rev-parse", "--git-path", "info/exclude"], in: checkout)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let file = URL(fileURLWithPath: relative, relativeTo: URL(fileURLWithPath: checkout, isDirectory: true)).path
        let entry = ".claude/worktrees/"
        let existing = (try? String(contentsOfFile: file, encoding: .utf8)) ?? ""
        guard !existing.split(separator: "\n").contains(Substring(entry)) else { return }
        try FileManager.default.createDirectory(
            atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true
        )
        let separator = existing.isEmpty || existing.hasSuffix("\n") ? "" : "\n"
        try (existing + separator + entry + "\n").write(toFile: file, atomically: true, encoding: .utf8)
    }

    private static func freePath(under checkout: String, shortID: String) throws -> String {
        let base = (checkout as NSString).appendingPathComponent(".claude/worktrees/teleport-\(shortID)")
        var candidate = base
        var n = 2
        while FileManager.default.fileExists(atPath: candidate) {
            candidate = "\(base)-\(n)"
            n += 1
        }
        return candidate
    }

    private static func remoteHas(_ branch: String, remote: String, in dir: String, git: GitRunning) throws -> Bool {
        (try? git.run(["rev-parse", "--verify", "--quiet", "refs/remotes/\(remote)/\(branch)"], in: dir)) != nil
    }

    private static func localBranchExists(_ branch: String, in dir: String, git: GitRunning) throws -> Bool {
        (try? git.run(["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"], in: dir)) != nil
    }

    private static func checkedOutBranches(in dir: String, git: GitRunning) throws -> Set<String> {
        let listing = try git.run(["worktree", "list", "--porcelain"], in: dir)
        return Set(listing.split(separator: "\n").compactMap { line in
            line.hasPrefix("branch refs/heads/") ? String(line.dropFirst("branch refs/heads/".count)) : nil
        })
    }

    private static func freeBranch(_ base: String, in dir: String, git: GitRunning) throws -> String {
        var candidate = base
        var n = 2
        while try localBranchExists(candidate, in: dir, git: git) {
            candidate = "\(base)-\(n)"
            n += 1
        }
        return candidate
    }

    /// `<remote>/HEAD` when set locally; otherwise the remote's own default branch from
    /// `ls-remote --symref`.
    private static func defaultRef(of remote: String, in dir: String, git: GitRunning) throws -> String {
        if (try? git.run(["symbolic-ref", "--quiet", "refs/remotes/\(remote)/HEAD"], in: dir)) != nil {
            return "\(remote)/HEAD"
        }
        let symref = try git.run(["ls-remote", "--symref", remote, "HEAD"], in: dir)
        for line in symref.split(separator: "\n") where line.hasPrefix("ref: refs/heads/") {
            let name = line.dropFirst("ref: refs/heads/".count).split(separator: "\t").first.map(String.init)
            if let name { return "\(remote)/\(name)" }
        }
        throw TeleportWorktreeError.gitFailed("cannot determine the default branch of \(remote)")
    }
}
