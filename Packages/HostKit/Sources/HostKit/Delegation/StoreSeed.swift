import Foundation

// Seeding a host's repo store from the git remote (`sync.seed`, `[infra.<name>] seed`).
//
// A fresh cloud host's store is empty, so `sync.tips` returns nothing and the controller's first
// bundle is the repo's whole history, sent over the Mac's uplink: 214 MB for Quarry, 2–3 minutes
// on Wi-Fi, and five times that when five first runs raced. Most of that history is already on
// the remote, which a datacenter host fetches far faster. So the controller sends the host, over
// the authenticated link, a read-only deploy key and the remote's URL; the host fetches one
// branch into `refs/fd/heads/seed-<branch>` of the store, which `tips` then reports like any
// worktree's head, and the controller's first bundle carries only what the remote lacks.
//
// The key is in memory on the wire and on disk only for the fetch: a 0700 directory under the
// state root with the key at 0600, removed when the fetch ends however it ended, and swept at the
// next seed if a crash left it. It is never put in user-data (readable through IMDS for the
// instance's life, and kept by the cloud).
//
// **Never fatal.** The controller treats every failure as "no seed" and syncs the full history,
// as it always did. The host refuses only what it should not run: a URL that is not ssh, a branch
// or key that does not look like one.

/// What the controller asks the host to fetch.
public struct SeedRequest: Codable, Sendable, Equatable {
    /// The repo's root commit, which names its store (`workspaces/<controller>/<root>/`).
    public var repoRoot: String
    /// An ssh URL: `git@github.com:owner/repo.git` or `ssh://git@host/path`.
    public var url: String
    /// The branch to fetch, as `refs/heads/<branch>` on the remote.
    public var branch: String
    /// The OpenSSH private key, PEM text.
    public var key: String
    /// `known_hosts` lines for the remote's host. The host never trusts on first use.
    public var knownHosts: String

    public init(repoRoot: String, url: String, branch: String, key: String, knownHosts: String) {
        self.repoRoot = repoRoot
        self.url = url
        self.branch = branch
        self.key = key
        self.knownHosts = knownHosts
    }

    /// Never prints the key, so a request that reaches a log or an assertion message is safe.
    public var redacted: String { "seed \(repoRoot.prefix(12)) from \(url) \(branch)" }
}

/// What a seed did.
public enum SeedOutcome: Codable, Sendable, Equatable {
    /// The branch was fetched: the store now has `commit` as a tip.
    case seeded(commit: String, seconds: Double)
    /// Nothing was fetched, and nothing was wrong: the store already holds this repo.
    case skipped(reason: String)
}

/// The names a seed puts into a git command line, checked on both ends.
public enum SeedName {
    /// A remote name as `git remote add` takes one, narrowed to what anyone actually uses.
    public static func isRemote(_ name: String) -> Bool {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        return !name.isEmpty && name.count <= 100 && !name.hasPrefix("-") && !name.hasPrefix(".")
            && name.allSatisfy(allowed.contains)
    }

    /// A branch name that is safe inside `+refs/heads/<branch>:<dst>`: `git check-ref-format`'s
    /// rules, on a narrower character set (no `:`, which would split the refspec, nor `*`).
    public static func isBranch(_ name: String) -> Bool {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-/+@")
        guard !name.isEmpty, name.count <= 200, name.allSatisfy(allowed.contains), !name.hasPrefix("-"),
              !name.contains(".."), !name.contains("//"), !name.contains("@{"), !name.hasSuffix("/"),
              !name.hasSuffix(".") else { return false }
        return name.split(separator: "/").allSatisfy { !$0.hasPrefix(".") && !$0.hasSuffix(".lock") }
    }

    /// Where the seeded branch lands in the store: beside the worktrees' heads, so `tips` lists it
    /// with no change. Flattened, so `release/1.0` cannot collide as a directory with a head.
    public static func storeRef(_ branch: String) -> String {
        "refs/fd/heads/seed-" + branch.replacingOccurrences(of: "/", with: "-")
    }

    /// An ssh URL with no character a shell or git option parser could read as something else.
    /// Only ssh: a deploy key is an ssh key, and an http URL would ignore it.
    public static func isSSHURL(_ url: String) -> Bool {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._~/:@-")
        guard !url.isEmpty, url.count <= 500, !url.hasPrefix("-"), url.allSatisfy(allowed.contains) else { return false }
        if url.hasPrefix("ssh://") { return url.dropFirst(6).contains("/") }
        // scp-like `user@host:path`, which git reads as ssh when the part before `:` has no `/`.
        guard let colon = url.firstIndex(of: ":"), !url.contains("://") else { return false }
        let host = url[..<colon]
        return host.contains("@") && !host.contains("/") && url.index(after: colon) < url.endIndex
    }
}

extension Workspace {
    /// How long one seed fetch may take. A datacenter host fetches Quarry's 214 MB in well under
    /// a minute; this only bounds a fetch that hangs without the connection dying (ssh's own
    /// keepalives end a dead one in about a minute).
    static let seedTimeout: TimeInterval = 900

    /// Fetches `request.branch` from `request.url` into this controller's store for the repo,
    /// as `SeedName.storeRef`. Skips (and fetches nothing) when the store already holds any
    /// worktree's head: the controller's next bundle is then a diff anyway.
    ///
    /// Runs under the store's lock, so a `sync.push` that races it waits and fetches its bundle
    /// into the seeded store; `tips` waits too while a seed is running (`seedsInFlight`), so a
    /// sync that asks mid-seed is answered with the seeded tip, not an empty list.
    public func seed(controller: UUID, request: SeedRequest) async throws -> SeedOutcome {
        let repoRoot = try SyncName.objectID(request.repoRoot)
        guard SeedName.isSSHURL(request.url) else {
            throw DelegationError(code: "seed_failed", message: "seed: \(request.url) is not an ssh URL")
        }
        guard SeedName.isBranch(request.branch) else {
            throw DelegationError(code: "seed_failed", message: "seed: \"\(request.branch)\" is not a branch name")
        }
        guard request.key.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----") else {
            throw DelegationError(code: "seed_failed", message: "seed: the key is not an OpenSSH private key")
        }
        let store = storeURL(controller: controller, repoRoot: repoRoot)
        let keysRoot = root.appendingPathComponent("seed-keys", isDirectory: true)
        beginSeed(store)
        defer { endSeed(store) }
        return try await GitRunner.offload { [self] in
            try withStore(store) {
                let fm = FileManager.default
                if fm.fileExists(atPath: store.path),
                   !(try git.text(["for-each-ref", "--count=1", "--format=%(objectname)", "refs/fd/heads/"], in: store)).isEmpty {
                    return .skipped(reason: "the host already holds this repo")
                }
                // One directory per store, which only this store's lock holder touches: a key a
                // crash left behind is removed here, and a seed of another repo running beside
                // this one keeps its own.
                let dir = keysRoot.appendingPathComponent("\(controller.uuidString)-\(repoRoot)", isDirectory: true)
                if fm.fileExists(atPath: dir.path) { try FileManager.default.removeTree(at: dir) }
                try fm.createDirectory(at: keysRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeTree(at: dir) }
                let keyFile = dir.appendingPathComponent("id")
                let knownHosts = dir.appendingPathComponent("known_hosts")
                // Created at 0600 before a byte is written, never chmod-ed after.
                guard fm.createFile(atPath: keyFile.path, contents: Data((request.key.hasSuffix("\n") ? request.key : request.key + "\n").utf8),
                                    attributes: [.posixPermissions: 0o600]),
                      fm.createFile(atPath: knownHosts.path, contents: Data(request.knownHosts.utf8),
                                    attributes: [.posixPermissions: 0o600]) else {
                    throw DelegationError(code: "seed_failed", message: "seed: could not write the key under \(dir.path)")
                }
                let created = !fm.fileExists(atPath: store.path)
                if created {
                    try fm.createDirectory(at: store, withIntermediateDirectories: true)
                    try git.run(["init", "-q", "--bare", store.path])
                }
                let started = Date()
                do {
                    try git.run(["fetch", "-q", "--no-tags", "--no-write-fetch-head", request.url,
                                 "+refs/heads/\(request.branch):\(SeedName.storeRef(request.branch))"],
                                in: store, env: ["GIT_SSH_COMMAND": try seedSSHHook?(keyFile, knownHosts)
                                    ?? Self.sshCommand(key: keyFile, knownHosts: knownHosts)],
                                timeout: Self.seedTimeout)
                } catch {
                    // An empty store left behind would be harmless, but it is not ours to keep.
                    if created { try? FileManager.default.removeTree(at: store) }
                    throw DelegationError(code: "seed_failed", message: "seed: fetch of \(request.branch) from \(request.url) failed: \(Self.reason(error))")
                }
                let commit = try git.text(["rev-parse", SeedName.storeRef(request.branch)], in: store)
                return .seeded(commit: commit, seconds: Date().timeIntervalSince(started))
            }
        }
    }

    /// ssh with exactly this key and this host's pinned key: no agent, no other identity, no
    /// user config, no prompt, a bounded connect and keepalives, so a dead link fails in about a
    /// minute instead of holding the store lock until `seedTimeout`.
    static func sshCommand(key: URL, knownHosts: URL) throws -> String {
        for path in [key.path, knownHosts.path] where path.contains("'") {
            throw DelegationError(code: "seed_failed", message: "seed: the state directory's path has a quote in it")
        }
        return ["ssh", "-F", "/dev/null", "-i", "'\(key.path)'", "-o", "IdentitiesOnly=yes", "-o", "IdentityAgent=none",
                "-o", "UserKnownHostsFile='\(knownHosts.path)'", "-o", "GlobalKnownHostsFile=/dev/null",
                "-o", "StrictHostKeyChecking=yes", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15",
                "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=4"].joined(separator: " ")
    }

    /// git's last stderr line, which says why ("Permission denied (publickey)", "Host key
    /// verification failed", "couldn't find remote ref"), without the command line.
    static func reason(_ error: Error) -> String {
        switch error {
        case GitError.failed(_, let status, let stderr):
            let lines = stderr.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            // git closes an ssh failure with three generic lines; the reason is the one before.
            let generic = ["fatal: Could not read from remote", "Please make sure you have", "and the repository exists"]
            return lines.last(where: { line in !generic.contains { line.hasPrefix($0) } }) ?? lines.last ?? "git exited \(status)"
        case GitError.timedOut(_, let seconds): return "timed out after \(Int(seconds))s"
        default: return String(describing: error)
        }
    }
}
