import Foundation
import HostKit
import OSLog

// Seeding a cloud host's repo store from the git remote, the controller half
// (`[infra.<name>] seed = { remote, ref }`; the host half is HostKit's `StoreSeed.swift`).
//
// When a machine with `seed` reaches `ready`, `InfraService.startSeed` asks the host, over its
// authenticated link, to fetch `ref` from the remote with a read-only deploy key that Flight
// Deck generated and keeps (`SeedKeyStore`). Until that fetch ends, every sync to the host
// waits at `SeedGate` (bounded), so the runs that reach a fresh machine first do not each send
// the whole history. Anything that goes wrong is one log line and a status in `infra ls`; the
// machine stays ready and syncs in full, as it always did.

/// A git remote on GitHub, the one host this pins a host key for. Any other remote is not
/// seeded (a clear "unsupported" status), never fetched on trust-on-first-use.
struct SeedRemote: Equatable, Sendable {
    let owner: String
    let repo: String

    /// `owner/repo`, as `gh --repo` takes it.
    var slug: String { "\(owner)/\(repo)" }
    /// What the host fetches: deploy keys are ssh keys, whatever URL the Mac itself uses.
    var sshURL: String { "git@github.com:\(owner)/\(repo).git" }

    /// `git@github.com:o/r.git`, `ssh://git@github.com/o/r`, `https://github.com/o/r.git`
    /// (with or without a user or `.git`); nil for anything not on github.com.
    init?(url: String) {
        let text = url.trimmingCharacters(in: .whitespacesAndNewlines)
        var path: Substring
        if let range = text.range(of: "github.com:"), !text.contains("://"), text[..<range.lowerBound].allSatisfy({ $0 != "/" }) {
            path = text[range.upperBound...]
        } else if let scheme = text.range(of: "://") {
            var rest = text[scheme.upperBound...]
            if let at = rest.firstIndex(of: "@"), rest[..<at].allSatisfy({ $0 != "/" }) { rest = rest[rest.index(after: at)...] }
            guard rest.lowercased().hasPrefix("github.com/") else { return nil }
            path = rest.dropFirst("github.com/".count)
        } else {
            return nil
        }
        if path.hasSuffix("/") { path = path.dropLast() }
        if path.hasSuffix(".git") { path = path.dropLast(4) }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && $0.allSatisfy(allowed.contains) }) else {
            return nil
        }
        owner = String(parts[0])
        repo = String(parts[1])
    }

    /// GitHub's published ed25519 host key (SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU,
    /// docs.github.com "GitHub's SSH key fingerprints"). The host checks the server against this
    /// and nothing else: a seed must never trust whatever answers on first use.
    static let knownHosts = "github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl\n"
}

/// One deploy key, as `seed-key` shows it.
struct SeedKey: Equatable, Sendable {
    let privateKey: URL
    /// The `.pub` line: `ssh-ed25519 AAAA… flightdeck-seed owner/repo`.
    let publicKey: String
    /// `SHA256:…`, as GitHub's deploy-key page lists it.
    let fingerprint: String
}

/// The deploy keys, one per (project, remote), in Flight Deck's own state directory:
/// `<state>/seed-keys/github.com/<owner>/<repo>/id_ed25519{,.pub}`, directories 0700 and the
/// private key 0600. Keyed by the remote rather than the worktree, so every worktree and clone
/// of one repo uses one key, registered once. No passphrase: the host uses it unattended, and
/// it can only read one repo.
///
/// Never in the repo, a log, user-data or terraform state: it leaves this directory only inside
/// a `sync.seed` request, over the host's TLS-PSK link.
struct SeedKeyStore: Sendable {
    let root: URL
    var keygen = URL(fileURLWithPath: "/usr/bin/ssh-keygen")

    func directory(_ remote: SeedRemote) -> URL {
        root.appendingPathComponent("github.com/\(remote.owner)/\(remote.repo)", isDirectory: true)
    }

    func key(_ remote: SeedRemote) -> SeedKey? {
        let priv = directory(remote).appendingPathComponent("id_ed25519")
        guard FileManager.default.fileExists(atPath: priv.path),
              let pub = try? String(contentsOf: priv.appendingPathExtension("pub"), encoding: .utf8) else { return nil }
        let line = pub.trimmingCharacters(in: .whitespacesAndNewlines)
        return SeedKey(privateKey: priv, publicKey: line, fingerprint: (try? fingerprint(priv.appendingPathExtension("pub"))) ?? "")
    }

    /// The key, made first if there is none.
    func ensure(_ remote: SeedRemote) throws -> SeedKey {
        if let key = key(remote) { return key }
        let dir = directory(remote)
        let fm = FileManager.default
        // Each level 0700, so nothing under the state directory leaks the repo list either.
        var level = root
        for part in [""] + ["github.com", remote.owner, remote.repo] {
            if !part.isEmpty { level = level.appendingPathComponent(part, isDirectory: true) }
            if !fm.fileExists(atPath: level.path) {
                try fm.createDirectory(at: level, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
        }
        let priv = dir.appendingPathComponent("id_ed25519")
        try? fm.removeItem(at: priv)
        try? fm.removeItem(at: priv.appendingPathExtension("pub"))
        _ = try run(keygen, ["-q", "-t", "ed25519", "-N", "", "-C", "flightdeck-seed \(remote.slug)", "-f", priv.path])
        // ssh-keygen writes 0600 already; set it anyway, since everything rests on it.
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: priv.path)
        guard let key = key(remote) else { throw SeedKeyError("ssh-keygen made no key at \(priv.path)") }
        return key
    }

    /// The old key (for its GitHub entry to be removed), and a new one.
    func rotate(_ remote: SeedRemote) throws -> (old: SeedKey?, new: SeedKey) {
        let old = key(remote)
        try remove(remote)
        return (old, try ensure(remote))
    }

    func remove(_ remote: SeedRemote) throws {
        let dir = directory(remote)
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        try FileManager.default.removeItem(at: dir)
    }

    private func fingerprint(_ pub: URL) throws -> String {
        // `256 SHA256:… comment (ED25519)`
        let out = try run(keygen, ["-l", "-E", "sha256", "-f", pub.path])
        return out.split(separator: " ").first { $0.hasPrefix("SHA256:") }.map(String.init) ?? ""
    }

    private func run(_ tool: URL, _ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = tool
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw SeedKeyError("\(tool.lastPathComponent) failed: \(String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return String(decoding: data, as: UTF8.self)
    }
}

struct SeedKeyError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Syncs to a host wait here while its seed fetches, so the runs that reach a fresh machine
/// first do not each send the history the host is fetching anyway (Quarry: five first runs,
/// 5 × 214 MB over Wi-Fi). Bounded: a seed that hangs costs a run `timeout` at most, then it
/// syncs as it always did.
@MainActor
final class SeedGate {
    static let shared = SeedGate()
    /// Longer than a datacenter fetch of a big repo takes, far shorter than sending it from a Mac.
    static let defaultTimeout: TimeInterval = 300

    private var open: [String: [UUID: CheckedContinuation<Void, Never>]] = [:]
    private var seeding: Set<String> = []

    func begin(host: String) { seeding.insert(host.lowercased()) }

    func end(host: String) {
        let key = host.lowercased()
        seeding.remove(key)
        for waiter in (open.removeValue(forKey: key) ?? [:]).values { waiter.resume() }
    }

    func isSeeding(_ host: String) -> Bool { seeding.contains(host.lowercased()) }

    /// Returns at once for a host with no seed running; otherwise when it ends or at `timeout`.
    /// True when it waited.
    @discardableResult
    func wait(host: String, timeout: TimeInterval = SeedGate.defaultTimeout) async -> Bool {
        let key = host.lowercased()
        guard seeding.contains(key) else { return false }
        let id = UUID()
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1e9))
            self?.open[key]?.removeValue(forKey: id)?.resume()
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in open[key, default: [:]][id] = c }
        timer.cancel()
        return true
    }
}

/// What one seed ended as, recorded on the machine (`infra.json`) and shown in `infra ls`.
struct SeedRun: Codable, Equatable, Sendable {
    var startedAt: Date
    /// Once per instance, as `on_online`: a spot reclaim recreated under the name seeds again.
    var instanceID: String?
    var finishedAt: Date? = nil
    /// The seeded commit, when it worked.
    var commit: String? = nil
    /// How long the host's fetch took.
    var seconds: Double? = nil
    /// Why nothing was seeded: skipped (no key, no remote, an older host, already synced) or failed.
    var skipped: String? = nil
    var failure: String? = nil

    /// `running | seeded <commit> in 21s | skipped (…) | failed (…) | interrupted`.
    func status(supervised: Bool) -> String {
        if let commit { return "seeded \(commit.prefix(10)) in \(Int((seconds ?? 0).rounded()))s" }
        if let skipped { return "skipped (\(skipped))" }
        if let failure { return "failed (\(failure))" }
        return supervised && finishedAt == nil ? "running" : "interrupted"
    }
}

/// The result of one attempt, before it is recorded.
enum SeedResult: Equatable, Sendable {
    case seeded(commit: String, seconds: Double)
    case skipped(String)
    case failed(String)
}

/// The seam `InfraService` seeds through, so its tests use a fake and no test reaches GitHub.
@MainActor
protocol StoreSeeding {
    func seed(repo: URL, config: InfraConfig.SeedConfig, host: String, slot: UUID) async -> SeedResult
}

/// The real seeder: the repo's remote and root commit from git, the deploy key from the store,
/// and `sync.seed` over the host's live link.
@MainActor
struct LiveStoreSeeder: StoreSeeding {
    let keys: SeedKeyStore
    let hosts: HostService
    /// The host's fetch is bounded at 15 minutes (`Workspace.seedTimeout`); this only outlasts it.
    static let replyTimeout: TimeInterval = 16 * 60

    func seed(repo: URL, config: InfraConfig.SeedConfig, host: String, slot: UUID) async -> SeedResult {
        let git = GitRunner()
        let url: String
        do { url = try await offloaded { try git.text(["remote", "get-url", config.remote], in: repo) } } catch {
            return .skipped("no remote \(config.remote) in \(repo.lastPathComponent): \(error)")
        }
        guard let remote = SeedRemote(url: url) else {
            // The URL as git gave it, so a skip that should not have happened can be diagnosed.
            return .skipped("\(config.remote) is \"\(url)\", not a github.com remote")
        }
        // Exactly the store `Snapshotter` syncs into: the oldest of the repo's roots. A repo
        // with several (Quarry has five) would otherwise be seeded into a store nobody reads.
        let root: String
        do { root = try await offloaded { try Snapshotter().repoRoot(worktree: repo) } } catch {
            return .failed("could not read \(repo.lastPathComponent)'s root commit: \(error)")
        }
        guard let key = keys.key(remote), let pem = try? String(contentsOf: key.privateKey, encoding: .utf8) else {
            return .skipped("no deploy key; flightdeck infra seed-key \(host) register")
        }
        guard let link = hosts.link(slot: slot), link.isOnline else { return .skipped("\(host) is not connected") }
        guard link.capabilities?.contains(.seed) == true else { return .skipped("\(host)'s hostd predates seeding") }
        let request = SeedRequest(repoRoot: root, url: remote.sshURL, branch: config.ref, key: pem,
                                  knownHosts: SeedRemote.knownHosts)
        do {
            switch try await link.send(.syncSeed(request), timeout: Self.replyTimeout, progress: nil) {
            case .syncSeed(.seeded(let commit, let seconds)): return .seeded(commit: commit, seconds: seconds)
            case .syncSeed(.skipped(let reason)): return .skipped(reason)
            default: return .failed("unexpected reply")
            }
        } catch HostLinkError.remote(_, let message) {
            return .failed(message.hasPrefix("seed: ") ? String(message.dropFirst(6)) : message)
        } catch {
            return .failed(String(describing: error))
        }
    }
}
