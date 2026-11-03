// Sources/FlightDeck/Cloud/CheckoutRegistry.swift
import Foundation

/// Reads the remote URLs configured at a checkout, and which main checkout a linked worktree
/// belongs to.
protocol GitRemoteReading: Sendable {
    func remoteURLs(at path: String) -> [String]
    /// The main checkout of the repository `path` is in — for a linked worktree, the checkout
    /// it was added from — or nil when git cannot say.
    func mainCheckout(of path: String) -> String?
}

/// `git -C <path> config --get-regexp ^remote\..*\.url$`, cached by path and the mtime of the
/// config file that answers it, so a refresh over hundreds of projects spawns `git` only for
/// the ones whose remotes changed.
final class ShellGitRemoteReader: GitRemoteReading, @unchecked Sendable {
    private struct Cached {
        let modified: Date?
        let urls: [String]
    }

    private let lock = NSLock()
    private var cache: [String: Cached] = [:]
    /// A linked worktree never moves to another repository, so this needs no invalidation.
    private var mains: [String: String] = [:]

    /// The parent of `git rev-parse --git-common-dir`, which is the main checkout's `.git` for
    /// every worktree of a non-bare repository.
    func mainCheckout(of path: String) -> String? {
        if let hit = lock.withLock({ mains[path] }) { return hit }
        guard let result = try? GitProcess.run(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: path),
              result.status == 0
        else { return nil }
        let common = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (common as NSString).lastPathComponent == ".git" else { return nil }
        let main = (common as NSString).deletingLastPathComponent
        lock.withLock { mains[path] = main }
        return main
    }

    func remoteURLs(at path: String) -> [String] {
        let modified = Self.configModificationDate(at: path)
        lock.lock()
        if let hit = cache[path], hit.modified == modified {
            lock.unlock()
            return hit.urls
        }
        lock.unlock()
        let urls = Self.readRemoteURLs(at: path)
        lock.lock()
        cache[path] = Cached(modified: modified, urls: urls)
        lock.unlock()
        return urls
    }

    private static func readRemoteURLs(at path: String) -> [String] {
        guard let result = try? GitProcess.run(["config", "--get-regexp", #"^remote\..*\.url$"#], in: path),
              result.status == 0
        else { return [] }
        return result.output.split(separator: "\n").compactMap { line in
            line.split(separator: " ", maxSplits: 1).last.map { String($0).trimmingCharacters(in: .whitespaces) }
        }
    }

    /// mtime of the `config` that holds this checkout's remotes. A linked worktree's `.git` is
    /// a file pointing at a private git dir whose `commondir` file points at the shared one.
    private static func configModificationDate(at path: String) -> Date? {
        let fm = FileManager.default
        let dotGit = (path as NSString).appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: dotGit, isDirectory: &isDirectory) else { return nil }
        var gitDir = dotGit
        if !isDirectory.boolValue {
            guard let text = try? String(contentsOfFile: dotGit, encoding: .utf8),
                  let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") })
            else { return nil }
            let target = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
            gitDir = URL(fileURLWithPath: target, relativeTo: URL(fileURLWithPath: path, isDirectory: true)).path
            if let common = try? String(contentsOfFile: (gitDir as NSString).appendingPathComponent("commondir"), encoding: .utf8) {
                gitDir = URL(
                    fileURLWithPath: common.trimmingCharacters(in: .whitespacesAndNewlines),
                    relativeTo: URL(fileURLWithPath: gitDir, isDirectory: true)
                ).path
            }
        }
        let config = (gitDir as NSString).appendingPathComponent("config")
        return (try? fm.attributesOfItem(atPath: config))?[.modificationDate] as? Date
    }
}

/// Finds a local checkout for a cloud session's GitHub repo by reading the remotes of every
/// project Flight Deck has seen: the known-projects file plus the working directories in
/// Claude transcripts.
actor CheckoutRegistry {
    private let known: KnownProjects
    private let git: GitRemoteReading
    private let transcriptCWDs: @Sendable () -> [String]
    /// Normalised repo -> candidate paths with their recency, built by `refresh()`.
    private var index: [String: [(path: String, lastUsed: Date)]] = [:]

    init(
        known: KnownProjects,
        git: GitRemoteReading = ShellGitRemoteReader(),
        transcriptCWDs: @escaping @Sendable () -> [String]
    ) {
        self.known = known
        self.git = git
        self.transcriptCWDs = transcriptCWDs
    }

    /// `git@github.com:Owner/name.git`, `https://github.com/Owner/name` and
    /// `ssh://git@github.com/owner/name` all become `owner/name`; anything not on github.com is nil.
    static func normalizedRepo(fromRemoteURL remote: String) -> String? {
        var text = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        if text.hasSuffix(".git") { text.removeLast(4) }
        let path: String
        if text.hasPrefix("git@github.com:") {
            path = String(text.dropFirst("git@github.com:".count))
        } else if let url = URL(string: text), let host = url.host?.lowercased(),
                  host == "github.com" || host == "www.github.com" {
            path = url.path
        } else {
            return nil
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count == 2 else { return nil }
        return "\(parts[0])/\(parts[1])".lowercased()
    }

    /// Rebuilds the repo index from every known project and transcript working directory
    /// that still exists on disk, each standing for the checkout `candidate(for:)` names.
    func refresh() async {
        var recency: [String: Date] = [:]
        for project in known.all { recency[project.path] = project.lastUsed }
        for cwd in transcriptCWDs() where recency[cwd] == nil { recency[cwd] = .distantPast }
        var latest: [String: Date] = [:]
        for (path, lastUsed) in recency {
            guard let checkout = candidate(for: path) else { continue }
            latest[checkout] = max(latest[checkout] ?? .distantPast, lastUsed)
        }
        var next: [String: [(path: String, lastUsed: Date)]] = [:]
        for (path, lastUsed) in latest {
            for repo in repos(at: path) {
                next[repo, default: []].append((path, lastUsed))
            }
        }
        index = next
    }

    /// A sidebar path that matches wins; otherwise a main checkout over anything else, then
    /// the most recently used, then the first by path, so equal candidates always give the
    /// same answer. Never a linked worktree whose main checkout is known, and never a path
    /// inside `.claude/worktrees/`: the answer is what a teleport worktree is added from.
    func checkout(forRepo repo: String, sidebar: [String]) -> String? {
        let wanted = repo.lowercased()
        let fromSidebar = sidebar.compactMap(candidate(for:)).filter { repos(at: $0).contains(wanted) }
        if let match = fromSidebar.first(where: Self.isMainCheckout) ?? fromSidebar.first {
            return match
        }
        return index[wanted]?
            .filter { Self.exists($0.path) }
            .map { (path: $0.path, lastUsed: $0.lastUsed, main: Self.isMainCheckout($0.path)) }
            .min { a, b in
                if a.main != b.main { return a.main }
                if a.lastUsed != b.lastUsed { return a.lastUsed > b.lastUsed }
                return a.path < b.path
            }?
            .path
    }

    /// The checkout `path` stands for, or nil when it stands for none. A main checkout stands
    /// for itself. A linked worktree — a teleport's under `.claude/worktrees/` included — stands
    /// for the main checkout it was added from, when that still exists. A teleport path whose
    /// main checkout cannot be found stands for nothing: adding a worktree inside it would nest
    /// one teleport in another. Anything else (a plain directory, a linked worktree git cannot
    /// place) stands for itself, behind every main checkout.
    private func candidate(for path: String) -> String? {
        guard Self.exists(path) else { return nil }
        if Self.isMainCheckout(path) { return path }
        let teleport = Self.isInsideTeleportWorktrees(path)
        guard teleport || Self.isLinkedWorktree(path) else { return path }
        if let main = git.mainCheckout(of: path), main != path, Self.exists(main),
           !Self.isInsideTeleportWorktrees(main) {
            return main
        }
        return teleport ? nil : path
    }

    /// The main checkout a folder someone named — a picked folder, a CLI `--project` — belongs
    /// to: itself when it is one, else the checkout git says its repository lives in, so a
    /// linked (or teleport) worktree or a subfolder never becomes the place a teleport worktree
    /// is added from. A folder git cannot place stands for itself. Runs git; off the main actor.
    nonisolated static func mainCheckout(for path: String, git: GitRemoteReading) -> String {
        if isMainCheckout(path), !isInsideTeleportWorktrees(path) { return path }
        guard let main = git.mainCheckout(of: path), exists(main), !isInsideTeleportWorktrees(main) else { return path }
        return main
    }

    private func repos(at path: String) -> Set<String> {
        Set(git.remoteURLs(at: path).compactMap { Self.normalizedRepo(fromRemoteURL: $0) })
    }

    private static func exists(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// `.git` is a directory: the checkout that owns the repository.
    private static func isMainCheckout(_ path: String) -> Bool {
        exists((path as NSString).appendingPathComponent(".git"))
    }

    /// `.git` is a file pointing at a private git dir: `git worktree add`'s doing.
    private static func isLinkedWorktree(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(
            atPath: (path as NSString).appendingPathComponent(".git"), isDirectory: &isDirectory
        ) && !isDirectory.boolValue
    }

    private static func isInsideTeleportWorktrees(_ path: String) -> Bool {
        (path + "/").contains("/.claude/worktrees/")
    }
}
