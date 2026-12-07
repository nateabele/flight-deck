import CryptoKit
import Darwin
import Foundation

/// How to recognize what Agent Mail (`am`) left in a hooks folder: its runner at pre-commit and
/// pre-push, and its check in `hooks.d`. This is the only file that names it; the others say
/// `RetiredHooks`.
public enum AgentMailHooks {
    /// SHA-256 of each runner found in the enabled projects, with the hooks folder's own path
    /// replaced by `@DIR@`. The third is a pre-push that passes its arguments on.
    public static let knownRunners: Set<String> = [
        "b10af394747bdc3d0a06e1662e30da9f1f12d03ef049cdc7c77de46e2e4692d3",
        "72e136cd554380b7d8d5cd5f597c07787ed8c59cb4580764e9e6a23165d34f7b",
        "4fc2829298939392dea9c1c71c4624ffa74004f6c9f2138b37449e6114c9c62c",
    ]
    /// The hooks it installs at.
    static let hooks = ["pre-commit", "pre-push"]
    static func check(_ hook: String) -> String { "hooks.d/\(hook)/50-agent-mail.py" }

    static func digest(_ data: Data, hooksDir: URL) -> String {
        var body = data
        let dir = Data(hooksDir.path.utf8)
        while let r = body.range(of: dir) { body.replaceSubrange(r, with: Data("@DIR@".utf8)) }
        return SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
    }

    /// Its runner in any version, by what the runner calls itself.
    static func looksLikeRunner(_ data: Data) -> Bool {
        data.range(of: Data("mcp-agent-mail chain-runner".utf8)) != nil
    }

    // What the dry run says.
    static let whyRunnerReplaced = "Flight Deck's runner, in place of Agent Mail's"
    static let whyRestored = "Agent Mail's runner replaced it"
    static let whyRunnerDeleted = "Agent Mail's runner, with nothing else to run"
    static let whyCheckDeleted = "Agent Mail's check"
    static let whyUnknown = "Agent Mail's runner, in a version Flight Deck does not know"
    static let whyNotRestored = "Agent Mail's runner, but git's copy would not run everything it runs"
    static func whyOrigRestored(_ hook: String) -> String { "the hook in \(hook).orig, in place of Agent Mail's runner" }

    // MARK: Runners still running

    /// Waits until no process is running the old runner that was at `hook`; false if one still is at
    /// `deadline`. Call it after that file was replaced, so that no new one can start.
    ///
    /// The runner looks for `<hook>.orig` only after its other scripts, and treats a missing one as
    /// nothing to run. Deleting `.orig` under it would let a commit through unscanned.
    static func waitForRunner(at hook: URL, until deadline: Date) -> Bool {
        while isRunning(hook) {
            if Date() >= deadline { return false }
            usleep(50_000)
        }
        return true
    }

    /// Its runner is Python, so a process with a `python` argument and this file as another.
    private static func isRunning(_ hook: URL) -> Bool {
        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return false }
        var pids = [pid_t](repeating: 0, count: Int(capacity) + 64)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        let name = hook.lastPathComponent, path = RepoHooks.resolved(hook.path)
        return pids.prefix(max(0, Int(count))).contains { pid in
            guard pid > 0, let args = arguments(of: pid),
                  args.contains(where: { ($0 as NSString).lastPathComponent.lowercased().hasPrefix("python") }) else { return false }
            return args.contains { arg in
                guard (arg as NSString).lastPathComponent == name else { return false }
                // git runs `.git/hooks/pre-commit` from the top of the checkout.
                guard !arg.hasPrefix("/") else { return RepoHooks.resolved(arg) == path }
                // A directory that cannot be read might be this one.
                guard let cwd = directory(of: pid) else { return true }
                return RepoHooks.resolved(cwd + "/" + arg) == path
            }
        }
    }

    private static func directory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    /// nil when the process is gone or is another user's. `KERN_PROCARGS2` is argc, the executable's
    /// path, NULs, then argv.
    private static func arguments(of pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let argc = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        var i = MemoryLayout<Int32>.size
        while i < size, bytes[i] != 0 { i += 1 }
        while i < size, bytes[i] == 0 { i += 1 }
        var out: [String] = []
        while out.count < Int(argc), i < size {
            let start = i
            while i < size, bytes[i] != 0 { i += 1 }
            out.append(String(decoding: bytes[start..<i], as: UTF8.self))
            i += 1
        }
        return out
    }
}

public typealias RetiredHooks = AgentMailHooks

// MARK: Status

public struct HookStatus: Equatable, Sendable {
    public var guardInstalled: Bool
    public var beadsSyncInstalled: Bool
    public var agentMailInstalled: Bool
    public init(guardInstalled: Bool, beadsSyncInstalled: Bool, agentMailInstalled: Bool) {
        self.guardInstalled = guardInstalled
        self.beadsSyncInstalled = beadsSyncInstalled
        self.agentMailInstalled = agentMailInstalled
    }
}

extension RepoHooks {
    /// What runs in this repository now. All false when it cannot be read.
    public func status() -> HookStatus {
        guard let f = try? read() else {
            return HookStatus(guardInstalled: false, beadsSyncInstalled: false, agentMailInstalled: false)
        }
        // A runner of theirs that was left in place runs `hooks.d` too, the guard included.
        let runsScripts = f.files["pre-commit"].map { HookScripts.isRunner($0) || AgentMailHooks.looksLikeRunner($0) } ?? false
        return HookStatus(
            guardInstalled: f.dispatching
                ? f.dispatcher[HookScripts.guardPath] != nil && f.dispatcher["pre-commit"] != nil
                : runsScripts && f.canRun("pre-commit") && f.canRun(HookScripts.guardPath),
            beadsSyncInstalled: f.files.contains { $0.key.hasPrefix("hooks.d/pre-commit/") && $0.value.range(of: Data("br sync".utf8)) != nil },
            agentMailInstalled: AgentMailHooks.hooks.contains {
                f.files[AgentMailHooks.check($0)] != nil || f.files[$0].map(AgentMailHooks.looksLikeRunner) == true
            })
    }
}
