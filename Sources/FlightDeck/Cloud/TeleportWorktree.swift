// Sources/FlightDeck/Cloud/TeleportWorktree.swift
import Foundation
import OSLog

protocol GitRunning {
    /// Runs `git <args>` in `dir` and returns what it did, whatever its exit status. Throws
    /// `TeleportWorktreeError.gitFailed` only when git could not be started.
    func output(_ args: [String], in dir: String) throws -> GitProcess.Output
}

extension GitRunning {
    /// Runs `git <args>` in `dir` and returns stdout; throws `TeleportWorktreeError.gitFailed`,
    /// carrying git's own complaint from stderr, on a non-zero exit.
    func run(_ args: [String], in dir: String) throws -> String {
        let result = try output(args, in: dir)
        guard result.status == 0 else {
            let reason = result.error.isEmpty ? "" : ": \(result.error)"
            throw TeleportWorktreeError.gitFailed("git \(args.joined(separator: " ")) exited \(result.status)\(reason)")
        }
        return result.output
    }
}

enum TeleportWorktreeError: Error, Equatable {
    case noMatchingRemote(String)
    case gitFailed(String)
}

struct ShellGit: GitRunning {
    /// How long a command that reaches the network (`fetch`, `ls-remote`) may run. A hung one
    /// would otherwise hold its teleport in flight forever.
    var networkTimeout: TimeInterval = 120
    /// What runs as `git`; a test points it at a stand-in.
    var command: [String] = ["git"]

    private static let networkCommands: Set<String> = ["fetch", "ls-remote"]

    func output(_ args: [String], in dir: String) throws -> GitProcess.Output {
        let network = args.first.map(Self.networkCommands.contains) ?? false
        do {
            return try GitProcess.run(
                args, in: dir, timeout: network ? networkTimeout : nil,
                environment: network ? sshEnvironment(in: dir) : [:], command: command
            )
        } catch let timedOut as GitProcess.TimedOut {
            throw TeleportWorktreeError.gitFailed(timedOut.message(for: args))
        } catch {
            throw TeleportWorktreeError.gitFailed("git \(args.joined(separator: " ")): \(error.localizedDescription)")
        }
    }

    /// `GIT_SSH_COMMAND` with `-o BatchMode=yes` added, so ssh fails instead of asking for a
    /// passphrase or a host-key answer nobody can type. Built on the checkout's own
    /// `core.sshCommand` when it sets one, which the variable would otherwise override; left
    /// alone when the environment already names an ssh command.
    private func sshEnvironment(in dir: String) -> [String: String] {
        let inherited = ProcessInfo.processInfo.environment
        guard inherited["GIT_SSH_COMMAND"] == nil, inherited["GIT_SSH"] == nil else { return [:] }
        let configured = (try? GitProcess.run(["config", "--get", "core.sshCommand"], in: dir, command: command))
            .flatMap { $0.status == 0 ? $0.output.trimmingCharacters(in: .whitespacesAndNewlines) : nil }
        let ssh = configured.flatMap { $0.isEmpty ? nil : $0 } ?? "ssh"
        return ["GIT_SSH_COMMAND": "\(ssh) -o BatchMode=yes"]
    }
}

/// Makes a fresh git worktree for `claude --teleport`, so the session never lands on (or
/// disturbs) the user's main checkout. The only commands run against `checkout` are `fetch`,
/// `config`, `worktree list`/`add`/`prune`, `rev-parse`, `symbolic-ref` and `ls-remote` (`prune`
/// only to reclaim the path of a worktree being rebuilt); never `checkout`, `reset`, `stash`,
/// `switch`, `pull` or `clean`. `fetch` and `ls-remote` are killed after `ShellGit.networkTimeout`.
struct TeleportWorktree {
    private static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "teleport")

    /// - Parameter preferredPath: where to put the worktree when that path is free — a restored
    ///   tab recreating the one it lost. Honoured only for a `teleport-*` directory directly
    ///   under `<checkout>/.claude/worktrees/`; otherwise, or when taken, the usual path is used.
    /// - Returns: the new worktree's path, `<checkout>/.claude/worktrees/teleport-<shortID>` (with a
    ///   `-2`, `-3`... suffix when taken).
    static func prepare(
        checkout: String, repo: String, branch: String?, shortID: String, preferredPath: String? = nil,
        git: GitRunning = ShellGit()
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

        var worktrees = try git.run(["worktree", "list", "--porcelain"], in: checkout)
        // The worktree being rebuilt was deleted by hand (rm, Finder): git still lists it, so its
        // path would look taken and the rebuild land in `-2`, where `--resume` finds no
        // transcript. `prune` forgets worktrees whose directories are gone — it touches only the
        // admin data under `.git/worktrees`, never a checkout — and the path is free again.
        if let preferredPath, isTeleportPath(preferredPath, under: checkout),
           !FileManager.default.fileExists(atPath: preferredPath),
           isRegistered(preferredPath, in: registeredPaths(worktrees), checkout: checkout) {
            _ = try git.run(["worktree", "prune"], in: checkout)
            worktrees = try git.run(["worktree", "list", "--porcelain"], in: checkout)
        }
        let path = freePath(
            under: checkout, shortID: shortID, preferred: preferredPath, registered: registeredPaths(worktrees))
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true
        )

        if let branch, !branch.isEmpty, try refExists("refs/remotes/\(remote)/\(branch)", in: checkout, git: git) {
            // A branch already checked out (or merely existing locally) can't be `-b`'d again.
            let taken = try checkedOutBranches(worktrees).contains(branch)
                || refExists("refs/heads/\(branch)", in: checkout, git: git)
            let local = taken ? try freeBranch("teleport/\(shortID)", in: checkout, git: git) : branch
            _ = try git.run(["worktree", "add", "-b", local, path, "\(remote)/\(branch)"], in: checkout)
        } else {
            let head = try defaultRef(of: remote, in: checkout, git: git)
            _ = try git.run(["worktree", "add", "--detach", path, head], in: checkout)
        }
        excludeWorktreesDirectory(of: checkout, git: git)
        return path
    }

    /// Keeps `.claude/worktrees/` out of the main checkout's `git status`, through the
    /// repository-local `info/exclude` rather than a tracked `.gitignore`. Best effort, and
    /// only once the worktree exists: an unwritable `info/` costs some `git status` noise,
    /// never the teleport.
    private static func excludeWorktreesDirectory(of checkout: String, git: GitRunning) {
        do {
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
        } catch {
            logger.error("could not add .claude/worktrees/ to info/exclude: \(String(describing: error), privacy: .public)")
        }
    }

    /// The first of `preferred` (when eligible), `teleport-<shortID>`, `teleport-<shortID>-2`...
    /// that is neither on disk nor a registered worktree. A worktree whose directory was deleted
    /// stays registered, and `worktree add` refuses its path.
    private static func freePath(
        under checkout: String, shortID: String, preferred: String?, registered: Set<String>
    ) -> String {
        let parent = (checkout as NSString).appendingPathComponent(".claude/worktrees")
        func isFree(_ candidate: String) -> Bool {
            !FileManager.default.fileExists(atPath: candidate)
                && !isRegistered(candidate, in: registered, checkout: checkout)
        }
        if let preferred, isTeleportPath(preferred, under: checkout), isFree(preferred) {
            return preferred
        }
        let base = (parent as NSString).appendingPathComponent("teleport-\(shortID)")
        var candidate = base
        var n = 2
        while !isFree(candidate) {
            candidate = "\(base)-\(n)"
            n += 1
        }
        return candidate
    }

    /// A `teleport-*` directory directly under `<checkout>/.claude/worktrees/`: the only kind of
    /// path a rebuild may ask for.
    private static func isTeleportPath(_ path: String, under checkout: String) -> Bool {
        (path as NSString).deletingLastPathComponent == (checkout as NSString).appendingPathComponent(".claude/worktrees")
            && (path as NSString).lastPathComponent.hasPrefix("teleport-")
    }

    /// Whether git lists `path` — which it does by real path (`/private/var/...` for `/var/...`).
    private static func isRegistered(_ path: String, in registered: Set<String>, checkout: String) -> Bool {
        let realParent = (realPath(checkout) as NSString).appendingPathComponent(".claude/worktrees")
        return registered.contains(path)
            || registered.contains((realParent as NSString).appendingPathComponent((path as NSString).lastPathComponent))
    }

    private static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// `rev-parse --verify --quiet` answers 1 for a ref that is not there; anything else
    /// non-zero is git failing to look (a corrupt `packed-refs`, say), which must not be read
    /// as "absent" and quietly turn a branch teleport into a detached one.
    private static func refExists(_ ref: String, in dir: String, git: GitRunning) throws -> Bool {
        let args = ["rev-parse", "--verify", "--quiet", ref]
        let result = try git.output(args, in: dir)
        switch result.status {
        case 0: return true
        case 1: return false
        default:
            let reason = result.error.isEmpty ? "" : ": \(result.error)"
            throw TeleportWorktreeError.gitFailed("git \(args.joined(separator: " ")) exited \(result.status)\(reason)")
        }
    }

    private static func registeredPaths(_ listing: String) -> Set<String> {
        Set(listing.split(separator: "\n").compactMap { line in
            line.hasPrefix("worktree ") ? String(line.dropFirst("worktree ".count)) : nil
        })
    }

    private static func checkedOutBranches(_ listing: String) -> Set<String> {
        Set(listing.split(separator: "\n").compactMap { line in
            line.hasPrefix("branch refs/heads/") ? String(line.dropFirst("branch refs/heads/".count)) : nil
        })
    }

    private static func freeBranch(_ base: String, in dir: String, git: GitRunning) throws -> String {
        var candidate = base
        var n = 2
        while try refExists("refs/heads/\(candidate)", in: dir, git: git) {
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
