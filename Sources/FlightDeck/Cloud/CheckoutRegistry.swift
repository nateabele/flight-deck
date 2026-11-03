// Sources/FlightDeck/Cloud/CheckoutRegistry.swift
import Foundation

/// Reads the remote URLs configured at a checkout.
protocol GitRemoteReading: Sendable {
    func remoteURLs(at path: String) -> [String]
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
    /// that still exists on disk.
    func refresh() async {
        var recency: [String: Date] = [:]
        for project in known.all { recency[project.path] = project.lastUsed }
        for cwd in transcriptCWDs() where recency[cwd] == nil { recency[cwd] = .distantPast }
        var next: [String: [(path: String, lastUsed: Date)]] = [:]
        for (path, lastUsed) in recency where Self.exists(path) {
            for repo in repos(at: path) {
                next[repo, default: []].append((path, lastUsed))
            }
        }
        index = next
    }

    /// A sidebar path that matches wins; otherwise the most recently used match.
    func checkout(forRepo repo: String, sidebar: [String]) -> String? {
        let wanted = repo.lowercased()
        for path in sidebar where Self.exists(path) && repos(at: path).contains(wanted) {
            return path
        }
        return index[wanted]?
            .filter { Self.exists($0.path) }
            .max { $0.lastUsed < $1.lastUsed }?
            .path
    }

    private func repos(at path: String) -> Set<String> {
        Set(git.remoteURLs(at: path).compactMap { Self.normalizedRepo(fromRemoteURL: $0) })
    }

    private static func exists(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}
