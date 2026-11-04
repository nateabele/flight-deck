import CryptoKit
import Darwin
import Foundation
import os

/// Where a planning agent's turn ran (planning v2 wave 2, stream F): recorded on a round seat's
/// `run.json` and a thread turn, and shown in the thread header.
public enum AgentConfinement: String, Codable, Sendable, Equatable {
    /// A fresh Linux container (`AgentContainer`): no Mac process, file, keychain or loopback.
    case container
    /// Stream C's `sandbox-exec` profile, the fallback when no container runtime works.
    case sandbox

    public var label: String {
        switch self {
        case .container: "in a container"
        case .sandbox: "sandboxed"
        }
    }
}

/// One bind mount. `target` is the path inside the container.
public struct AgentMount: Sendable, Equatable {
    public var source: String
    public var target: String
    public var readOnly: Bool

    public init(source: String, target: String, readOnly: Bool) {
        self.source = source; self.target = target; self.readOnly = readOnly
    }

    /// `--mount`'s value. It is CSV: a field holding a comma or a quote is quoted, its quotes doubled.
    public var argument: String {
        func field(_ text: String) -> String {
            text.contains(",") || text.contains("\"") ? "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : text
        }
        return ["type=bind", field("src=\(source)"), field("dst=\(target)")].joined(separator: ",") + (readOnly ? ",readonly" : "")
    }
}

public enum AgentContainerError: Error, Equatable, Sendable, CustomStringConvertible {
    /// A folder whose mount would expose the disk or the home folder.
    case refusedMount(String)
    /// The CLI's login could not be handed to the container: the turn runs in the sandbox.
    case loginUnavailable(AgentID, String)
    /// No container runtime answers, or the image is not built yet.
    case unavailable(String)

    public var description: String {
        switch self {
        case .refusedMount(let path): "\(path) would expose the Mac's disk or home folder to the agent"
        case .loginUnavailable(let agent, let why): "\(agent.displayName)'s login can't be handed to a container: \(why)"
        case .unavailable(let why): why
        }
    }
}

/// Runs a headless planning agent in a fresh Linux container (planning v2 wave 2, stream F).
/// Measured on this Mac on 2026-11-04 (`docs/superpowers/research/2026-11-04-agent-containers.md`):
/// inside, no Mac process, environment, keychain, ssh-agent or home is visible, and the image's
/// `fd-agent-init` firewall leaves the internet open but the Mac (its loopback through the
/// runtime, its LAN and Tailscale addresses) unreachable. The container:
/// - mounts only the repo and the workspace (read-only, a worktree's main `.git` too), the
///   writable folders and the scratch (read-write, the task copy is there), the agent's own home
///   (`agentHome`: sessions survive for `--resume`) and the turn's login folder; every Mac path
///   keeps its path inside, so citations, diffs and quotes need no translation;
/// - gets the sandbox's environment allow-list, with every CLI home moved to `/home/agent`;
/// - gets its CLI's login alone (`AgentLogin`), which its tools' shells cannot read;
/// - is fresh, removed after the turn (`--rm`, then `docker rm -f` on cleanup), labelled
///   Flight Deck's, and swept if the runner that started it has gone (`reapOrphans`).
public struct AgentContainer: Sendable {
    public static let imageName = "flightdeck-agent"
    public static let label = "dev.flightdeck.agent"
    public static let runnerLabel = "dev.flightdeck.agent.runner"
    /// The container's own paths.
    public static let home = "/home/agent"
    public static let loginMount = "/run/fd-login"
    public static let path = "/opt/fd/bin:/usr/local/bin:/usr/bin:/bin"
    /// No turn outlives this, even if the runner that started it dies without cleaning up.
    public static let ceilingSeconds = 3 * 60 * 60
    static let log = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "AgentContainer")

    /// The runtime's CLI (`docker`, OrbStack's included) and the image tag it runs.
    public let runtime: AgentContainerRuntime
    /// Where each agent's persistent container home lives on the Mac.
    public let homesRoot: URL
    public let login: AgentLogin
    /// Agents whose own in-process file tools would read the login the CLI must keep readable:
    /// agy (`AgentSandbox.unconfinableAgents`; measured, its `view_file` reads anything the
    /// process can). Only a probe passes `[]`.
    public let refusedAgents: Set<AgentID>

    public init(runtime: AgentContainerRuntime, homesRoot: URL = AgentContainer.defaultHomesRoot, login: AgentLogin = .system,
                refusedAgents: Set<AgentID> = AgentSandbox.unconfinableAgents) {
        self.runtime = runtime; self.homesRoot = homesRoot; self.login = login; self.refusedAgents = refusedAgents
    }

    /// What every production launch uses: docker on the PATH (OrbStack or Docker Desktop).
    public static let system = AgentContainer(runtime: .system)

    public static var defaultHomesRoot: URL {
        AgentSandbox.accountHome.appendingPathComponent("Library/Application Support/Flight Deck/agent-containers", isDirectory: true)
    }

    // MARK: - The image

    /// The committed Dockerfile, a resource of IntakeKit (project.yml).
    public static var dockerfile: Data? {
        final class Anchor {}
        for bundle in [Bundle(for: Anchor.self), Bundle.main] + Bundle.allFrameworks {
            if let url = bundle.url(forResource: "Dockerfile", withExtension: nil), let data = try? Data(contentsOf: url) { return data }
        }
        return nil
    }

    /// `flightdeck-agent:<first 16 hex of the Dockerfile's sha256>`: any edit is a new tag and a
    /// rebuild, and the tag is never `latest`.
    public static func imageTag(dockerfile: Data) -> String {
        imageName + ":" + SHA256.hash(data: dockerfile).map { String(format: "%02x", $0) }.joined().prefix(16)
    }

    // MARK: - Mounts

    /// Every mount, sorted by target so a folder's parent mounts first. A folder inside a mount
    /// with the same or stronger access is left to it; a folder both readable and writable is
    /// writable; a writable folder inside a read-only one is its own mount. Each Mac path keeps
    /// its path. The disk, `/Users` and the home folder or any parent of it are refused.
    public static func mounts(readable: [String], writable: [String], scratch: String, agentHome: String,
                              logins: [AgentMount], userHome: String) throws(AgentContainerError) -> [AgentMount] {
        func clean(_ path: String) -> String {
            let lexical = AgentSandbox.lexical(path)
            return lexical.count > 1 && lexical.hasSuffix("/") ? String(lexical.dropLast()) : lexical
        }
        let home = clean(userHome)
        for path in (readable + writable).map(clean) where path == "/" || path == "/Users" || path == "/Volumes"
            || path == home || home.hasPrefix(path + "/") {
            throw .refusedMount(path)
        }
        func inside(_ path: String, _ folder: String) -> Bool { path == folder || path.hasPrefix(folder + "/") }
        let rw = AgentSandbox.unique(writable.map(clean) + [clean(scratch)])
        let ro = AgentSandbox.unique(readable.map(clean))
        var mounts = [AgentMount(source: agentHome, target: AgentContainer.home, readOnly: false)]
        for path in rw where !rw.contains(where: { $0 != path && inside(path, $0) }) {
            mounts.append(AgentMount(source: path, target: path, readOnly: false))
        }
        for path in ro where !rw.contains(where: { inside(path, $0) }) && !ro.contains(where: { $0 != path && inside(path, $0) }) {
            mounts.append(AgentMount(source: path, target: path, readOnly: true))
        }
        let head = mounts.removeFirst()
        return [head] + mounts.sorted { $0.target < $1.target } + logins
    }

    // MARK: - Environment

    /// The sandbox's allow-list (`AgentSandbox.allowListed`), with every home a CLI reads moved
    /// to the container's: no Mac path to a home survives.
    public static func environment(_ environment: [String: String]) -> [String: String] {
        var env = AgentSandbox.allowListed(environment).filter { key, _ in
            key != "DEVELOPER_DIR" && key != "__CF_USER_TEXT_ENCODING" && !key.hasPrefix("XDG_")
        }
        env["HOME"] = home
        env["USER"] = "agent"
        env["LOGNAME"] = "agent"
        env["SHELL"] = "/bin/bash"
        env["PATH"] = path
        for key in ["TMPDIR", "TMP", "TEMP", "CLAUDE_CODE_TMPDIR"] { env[key] = "/tmp" }
        if environment[ClaudeProfile.homeEnvironmentKey] != nil { env[ClaudeProfile.homeEnvironmentKey] = home + "/.claude" }
        if environment[CodexProfile.homeEnvironmentKey] != nil { env[CodexProfile.homeEnvironmentKey] = home + "/.codex" }
        if environment[GrokProfile.homeEnvironmentKey] != nil { env[GrokProfile.homeEnvironmentKey] = home + "/.grok" }
        env["XDG_DATA_HOME"] = home + "/.local/share"
        env["XDG_CONFIG_HOME"] = home + "/.config"
        env["XDG_STATE_HOME"] = home + "/.local/state"
        env["XDG_CACHE_HOME"] = home + "/.cache"
        return env
    }

    /// Git inside: the repo is another uid's (the mount), so `safe.directory` is `*`, and the
    /// sandbox's overrides (`AgentSandbox.gitOverrides`) turn off every setting that runs a
    /// command. No user config exists in the container to read.
    static func isolateGit(_ env: inout [String: String]) {
        let overrides = [("safe.directory", "*")] + AgentSandbox.gitOverrides
        env["GIT_CONFIG_NOSYSTEM"] = "1"
        env["GIT_ATTR_NOSYSTEM"] = "1"
        env["GIT_CONFIG_COUNT"] = "\(overrides.count)"
        for (i, (key, value)) in overrides.enumerated() {
            env["GIT_CONFIG_KEY_\(i)"] = key
            env["GIT_CONFIG_VALUE_\(i)"] = value
        }
    }

    // MARK: - docker run

    /// `docker run`'s arguments: fresh, removed after, Flight Deck's labels, every capability
    /// dropped but the ones `fd-agent-init` needs before it drops them all, read-only root,
    /// IPv6 off, no image pull, never a tty or stdin.
    public static func runArguments(name: String, image: String, cwd: String, mounts: [AgentMount],
                                    environment: [String: String], runnerPID: Int32, runnerStart: Int = 0,
                                    command: [String]) -> [String] {
        var args = ["run", "--rm", "--init", "--name", name, "--pull", "never",
                    "--label", "\(label)=1", "--label", "\(runnerLabel)=\(runnerPID)" + (runnerStart > 0 ? ":\(runnerStart)" : ""),
                    "--network", "bridge", "--cap-drop", "ALL"]
        for cap in ["NET_ADMIN", "SETUID", "SETGID", "SETPCAP"] { args += ["--cap-add", cap] }
        args += ["--security-opt", "no-new-privileges", "--read-only",
                 "--tmpfs", "/tmp:rw,exec,size=2g", "--tmpfs", "/run:rw,size=16m",
                 "--sysctl", "net.ipv6.conf.all.disable_ipv6=1", "--pids-limit", "2048", "-w", cwd]
        for mount in mounts { args += ["--mount", mount.argument] }
        for key in environment.keys.sorted() { args += ["-e", "\(key)=\(environment[key]!)"] }
        return args + [image] + command
    }

    /// The command inside: the CLI under a hard ceiling (`ceilingSeconds`), and the nested
    /// sandboxes it would start given way, as in the Mac sandbox (codex's Linux sandbox needs
    /// namespaces the container does not grant; the container is the boundary).
    static func command(_ executable: String, _ arguments: [String], agent: AgentID?) -> [String] {
        ["timeout", "-k", "10", "\(ceilingSeconds)", (executable as NSString).lastPathComponent]
            + AgentSandbox.yieldingNestedSandboxes(agent, arguments)
    }

    // MARK: - The launch

    /// `command` in a container, or the reason it cannot run in one (the caller then uses the
    /// sandbox). `scratch` is made by the caller's sandbox, with the task copy in it.
    func launch(_ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
                environment: [String: String], cwd: URL, policy: AgentSandboxPolicy, image: String,
                docker: String, scratch: URL, userHome: URL) throws(AgentContainerError) -> AgentLaunch {
        let agent = AgentID.allCases.first { AgentProfiles.profile(for: $0).binaryName == command.executable }
        if let agent, refusedAgents.contains(agent) { throw .unavailable("\(agent.displayName)'s own file tools would read its login") }
        let real = { (url: URL) in AgentSandbox.real(url.path) }
        var readable = policy.readable.map(real)
        readable += readable.compactMap(AgentSandbox.commonGitFolder)
        // A path the caller named through a link (`/var/folders` for `/private/var/folders`) is
        // mounted at that name too, so a path in a prompt resolves inside as it does on the Mac.
        let named = policy.readable.map { AgentSandbox.lexical($0.path) }.filter { !readable.contains($0) }
        let writable = policy.writable.map(real)
        let namedWritable = policy.writable.map { AgentSandbox.lexical($0.path) }.filter { !writable.contains($0) }

        let homeKey = agentHomeKey(agent: agent, environment: environment, project: real(cwd))
        let agentHome = homesRoot.appendingPathComponent(homeKey, isDirectory: true)
        var mounts = try Self.mounts(readable: readable, writable: writable, scratch: scratch.path, agentHome: agentHome.path,
                                     logins: [], userHome: userHome.path)
        do { try FileManager.default.createDirectory(at: agentHome, withIntermediateDirectories: true) } catch {
            throw .unavailable("could not make the agent's container home: \(error.localizedDescription)")
        }
        // Last, so nothing after it can fail and leave a login behind.
        let loginFolder = Self.loginFolder(for: scratch)
        var staged: [AgentLogin.Staged] = []
        if let agent {
            do { staged = try login.stage(agent, environment: environment, arguments: command.arguments, into: loginFolder) } catch {
                AgentSandbox.remove(loginFolder)
                throw error
            }
        }
        for alias in named + namedWritable {
            guard let source = mounts.first(where: { $0.target == AgentSandbox.real(alias) }) else { continue }
            mounts.append(AgentMount(source: source.source, target: alias, readOnly: source.readOnly))
        }
        if !staged.isEmpty { mounts.append(AgentMount(source: loginFolder.path, target: Self.loginMount, readOnly: false)) }

        var env = Self.environment(environment)
        Self.isolateGit(&env)
        if let beads = environment["BEADS_DIR"] { env["BEADS_DIR"] = beads; env["BEADS_DB"] = beads + "/beads.db" }
        let name = "\(Self.imageName)-\(UUID().uuidString.prefix(12).lowercased())"
        let start = Self.processStart(getpid()) ?? 0
        let arguments = Self.runArguments(name: name, image: image, cwd: real(cwd), mounts: mounts, environment: env,
                                          runnerPID: getpid(), runnerStart: start,
                                          command: Self.command(command.executable, command.arguments, agent: agent))
        let targets = staged.map { agentHome.path + "/" + $0.target.dropFirst(Self.home.count + 1) }
        let runtime = self.runtime
        var launch = AgentLaunch(executable: docker, arguments: arguments, environment: runtime.clientEnvironment(environment),
                                 scratch: scratch)
        launch.confinement = .container
        launch.teardown = {
            // `--rm` removes a container whose CLI exited; one whose `docker run` was killed
            // (a stopped turn) is removed here. Never anything but this turn's container.
            Self.remove(name, runtime: runtime, docker: docker)
            AgentSandbox.remove(loginFolder)
            // The login's place in the home: a link to a file that is gone, or a copy a CLI
            // wrote back. Neither stays.
            for target in targets { unlink(target) }
        }
        return launch
    }

    /// The turn's login folder, beside its scratch (never inside it: the scratch is mounted
    /// where the agent reads it).
    public static func loginFolder(for scratch: URL) -> URL {
        scratch.deletingLastPathComponent().appendingPathComponent(scratch.lastPathComponent + "-login", isDirectory: true)
    }

    /// One persistent home per agent, account and project: sessions survive for `--resume`,
    /// and nothing one project's turn leaves there reaches another project's.
    func agentHomeKey(agent: AgentID?, environment: [String: String], project: String) -> String {
        let account = agent.map { environment[$0.homeVariable] ?? "" } ?? ""
        let digest = SHA256.hash(data: Data("\(agent?.rawValue ?? "tool")\n\(account)\n\(project)".utf8))
        return "\(agent?.rawValue ?? "tool")-" + digest.map { String(format: "%02x", $0) }.joined().prefix(16)
    }

    /// `docker rm -f <name>`, then waits up to ten seconds for it to be gone: a killed
    /// `docker run --rm` may still be removing it, and "removed after the turn" means gone.
    static func remove(_ name: String, runtime: AgentContainerRuntime, docker: String) {
        for _ in 0..<20 {
            _ = runtime.exec(["rm", "-f", name], docker: docker, timeout: 20)
            guard let left = runtime.exec(["ps", "-a", "-q", "--filter", "name=^\(name)$"], docker: docker, timeout: 10),
                  !left.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            Thread.sleep(forTimeInterval: 0.5)
        }
        log.error("an agent container outlived its turn: \(name, privacy: .public)")
    }

    /// `pid`'s start time in seconds, so a reused pid is not taken for the runner.
    static func processStart(_ pid: Int32) -> Int? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return Int(info.kp_proc.p_starttime.tv_sec)
    }

    /// Removes every Flight Deck agent container whose runner (`runnerLabel`: pid and start
    /// time) is no longer running. Only containers carrying Flight Deck's label are listed.
    public func reapOrphans(docker: String) {
        guard let listing = runtime.exec(["ps", "-a", "--filter", "label=\(Self.label)=1", "--format",
                                          "{{.Names}} {{.Label \"\(Self.runnerLabel)\"}}"], docker: docker, timeout: 10),
              listing.status == 0 else { return }
        for line in listing.stdout.split(separator: "\n") {
            let parts = line.split(separator: " ")
            guard parts.count == 2, parts[0].hasPrefix(Self.imageName + "-") else { continue }
            let owner = parts[1].split(separator: ":")
            guard let pid = Int32(owner[0]) else { continue }
            let started = owner.count > 1 ? Int(owner[1]) : nil
            let alive = kill(pid, 0) == 0 || errno == EPERM
            if alive, started == nil || Self.processStart(pid) == started { continue }
            Self.log.info("removing an agent container its runner left: \(parts[0], privacy: .public)")
            Self.remove(String(parts[0]), runtime: runtime, docker: docker)
        }
    }
}

/// So a refusal reads as its reason wherever it is shown as an error.
extension AgentSandboxError: LocalizedError {
    public var errorDescription: String? { description }
}

extension AgentID {
    /// The variable naming the CLI's home (`HeadlessCommand.environment` sets it for an account).
    var homeVariable: String {
        switch self {
        case .claude: ClaudeProfile.homeEnvironmentKey
        case .codex: CodexProfile.homeEnvironmentKey
        case .grok: GrokProfile.homeEnvironmentKey
        case .opencode: OpenCodeProfile.homeEnvironmentKey
        case .gemini: "GEMINI_HOME"
        }
    }
}
