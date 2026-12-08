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
    /// Really its check, by its first comment, and not a script of the user's by that name.
    static func isCheck(_ data: Data?) -> Bool {
        data?.split(separator: 0x0A, maxSplits: 2).dropFirst().first?.starts(with: Data("# mcp-agent-mail guard ".utf8)) ?? false
    }

    static func digest(_ data: Data, hooksDir: URL) -> String {
        var body = data
        let dir = Data(hooksDir.path.utf8)
        while let r = body.range(of: dir) { body.replaceSubrange(r, with: Data("@DIR@".utf8)) }
        return SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
    }

    /// Its runner in any version, by its first comment. A hook that only mentions it is the user's.
    static func looksLikeRunner(_ data: Data) -> Bool {
        data.split(separator: 0x0A, maxSplits: 2).dropFirst().first?.starts(with: Data("# mcp-agent-mail chain-runner".utf8)) ?? false
    }

    /// Its runner: one of the known ones, or any other version.
    static func isRunner(_ data: Data, in hooksDir: URL) -> Bool {
        looksLikeRunner(data) || knownRunners.contains(digest(data, hooksDir: hooksDir))
    }

    /// What the cutover leaves in these folders.
    static func leftBehind(in folders: [URL]) -> [String] {
        folders.flatMap { folder -> [String] in
            let yaml = folder.appendingPathComponent(".agent-mail.yaml"), agents = folder.appendingPathComponent("AGENTS.md")
            let text = (try? String(decoding: Data(contentsOf: agents), as: UTF8.self)) ?? ""
            return (access(yaml.path, F_OK) == 0 ? [yaml.path] : [])
                + (text.range(of: "agent[-_ ]?mail", options: [.regularExpression, .caseInsensitive]) == nil
                    ? [] : ["\(agents.path), which still names Agent Mail"])
        }
    }
    public static let leftOnThisMac = "Agent Mail's own program (am) and its data are left alone."

    // What the dry run says.
    static let whyRunnerReplaced = "Flight Deck's runner, in place of Agent Mail's"
    static let whyRestored = "Agent Mail's runner replaced it"
    static let whyRunnerDeleted = "Agent Mail's runner, with nothing else to run"
    static let whyCheckDeleted = "Agent Mail's check"
    static let whyNotCheck = "it has the name of Agent Mail's check, but is another script"
    static let inPlaceOfRunner = ", in place of Agent Mail's runner"
    static let whyUnknown = "Agent Mail's runner, in a version Flight Deck does not know"
    static let whyNotRestored = "Agent Mail's runner, but git's copy would not run everything it runs"
    static let whyOutside = "Agent Mail's hooks, in a folder outside this repository"
    static func whyOrigOff(_ hook: String) -> String { "Agent Mail's runner; \(hook).orig, which it runs, is not executable" }
    static func whyOrigRestored(_ hook: String) -> String { "the hook in \(hook).orig, in place of Agent Mail's runner" }

    // MARK: Runners still running

    /// Waits until no process is running the old runner that was at `hook`; false if one still is at
    /// `deadline`. Call it after that file was replaced, so that no new one can start.
    ///
    /// The runner looks for `<hook>.orig` only after its other scripts, and treats a missing one as
    /// nothing to run. Deleting `.orig` under it would let a commit through unscanned.
    static func waitForRunner(at hook: URL, until deadline: Date, processes: () -> [Candidate]? = AgentMailHooks.processes) -> Bool {
        while isRunning(hook, processes()) {
            if Date() >= deadline { return false }
            usleep(50_000)
        }
        return true
    }

    struct Candidate { var pid: pid_t; var name: String }

    /// Its runner is Python, so a process with a `python` argument and this file as another. Whatever
    /// cannot be told counts as running.
    private static func isRunning(_ hook: URL, _ processes: [Candidate]?) -> Bool {
        guard let processes else { return true }
        let name = hook.lastPathComponent, path = RepoHooks.resolved(hook.path)
        return processes.contains { process in
            guard let args = arguments(of: process.pid), !args.isEmpty else {
                // A process that has forked and not yet started its program cannot be read, and there are
                // always some. Only one named like the runner could be it.
                let mayBe = process.name.lowercased().hasPrefix("python") || process.name == "env"
                return mayBe && (kill(process.pid, 0) == 0 || errno != ESRCH)
            }
            guard args.contains(where: { ($0 as NSString).lastPathComponent.lowercased().hasPrefix("python") }) else { return false }
            return args.contains { arg in
                guard (arg as NSString).lastPathComponent == name else { return false }
                // git runs `.git/hooks/pre-commit` from the top of the checkout.
                guard !arg.hasPrefix("/") else { return RepoHooks.resolved(arg) == path }
                guard let cwd = directory(of: process.pid) else { return true }
                return RepoHooks.resolved(cwd + "/" + arg) == path
            }
        }
    }

    /// This user's processes, or nil when they cannot be listed.
    static func processes() -> [Candidate]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: geteuid())]
        let stride = MemoryLayout<kinfo_proc>.stride
        for _ in 0..<5 {
            var size = 0
            guard sysctl(&mib, 4, nil, &size, nil, 0) == 0 else { return nil }
            var list = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 64)
            size = list.count * stride
            if sysctl(&mib, 4, &list, &size, nil, 0) == 0 {
                return list.prefix(size / stride).filter { Int32($0.kp_proc.p_stat) != SZOMB }.map { info in
                    var name = info.kp_proc.p_comm
                    return Candidate(pid: info.kp_proc.p_pid, name: withUnsafeBytes(of: &name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) })
                }
            }
            // ENOMEM: more started than there was room for.
            guard errno == ENOMEM else { return nil }
        }
        return nil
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
    /// Flight Deck's runner is, or would go, in the repository's own hooks folder. Only there can it
    /// run a script of the app's.
    public var inPlace: Bool
    public init(guardInstalled: Bool, beadsSyncInstalled: Bool, agentMailInstalled: Bool, inPlace: Bool) {
        self.guardInstalled = guardInstalled
        self.beadsSyncInstalled = beadsSyncInstalled
        self.agentMailInstalled = agentMailInstalled
        self.inPlace = inPlace
    }
    /// Flight Deck's guard runs here, and nothing of the retired tool is left.
    var isMoved: Bool { guardInstalled && !agentMailInstalled }
    var hasRetired: Bool { agentMailInstalled }
}

extension RepoHooks {
    /// What runs in this repository now. All false when it cannot be read.
    public func status() -> HookStatus {
        (try? facts()).map { HookStatus($0) }
            ?? HookStatus(guardInstalled: false, beadsSyncInstalled: false, agentMailInstalled: false, inPlace: false)
    }
}

extension HookStatus {
    public init(_ f: HookFacts) {
        func installed(_ file: HookFacts.File?, _ data: Data) -> Bool { file.map { $0.link == nil && $0.canRun && $0.data == data } ?? false }
        func here(_ name: String) -> HookFacts.File? { f.seen[f.hooksDir.appendingPathComponent(name).path] }
        let runner = installed(here("pre-commit"), HookScripts.runner("pre-commit"))
        self.init(
            guardInstalled: f.dispatching
                ? installed(f.dispatcher[HookScripts.guardPath], HookScripts.commitGuard)
                    && installed(f.dispatcher["pre-commit"], HookScripts.dispatcher("pre-commit", original: f.passThrough))
                : f.hooksPath == nil && runner && installed(here(HookScripts.guardPath), HookScripts.commitGuard),
            // Only a runner runs it.
            beadsSyncInstalled: (runner || f.files["pre-commit"].map(AgentMailHooks.looksLikeRunner) == true)
                && f.files.contains { $0.key.hasPrefix("hooks.d/pre-commit/") && f.canRun($0.key) && $0.value.range(of: Data("br sync".utf8)) != nil },
            agentMailInstalled: AgentMailHooks.hooks.contains { hook in
                // Its installer follows core.hooksPath, so it may be in Flight Deck's own folder.
                [f.files, f.dispatching ? f.dispatcher.mapValues(\.data) : [:]].contains {
                    AgentMailHooks.isCheck($0[AgentMailHooks.check(hook)]) || $0[hook].map(AgentMailHooks.looksLikeRunner) == true
                }
            },
            inPlace: Planner(f, RetiredHooks.knownRunners).inPlace)
    }
}
