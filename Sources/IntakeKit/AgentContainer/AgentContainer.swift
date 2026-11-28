import CryptoKit
import Darwin
import Foundation
import os

/// Where a planning agent's turn ran (planning v2 wave 2, streams F and H): recorded on a round
/// seat's `run.json` and a thread turn, and shown in the thread header.
public enum AgentConfinement: String, Codable, Sendable, Equatable {
    /// A Linux micro-VM (`AgentMicroVM`, stream H): no network interface, no Mac process, file,
    /// keychain or loopback; its one way out is the login proxy's socket.
    case vm
    /// A fresh Linux container (`AgentContainer`): no Mac process, file, keychain or loopback.
    case container
    /// Stream C's `sandbox-exec` profile: turns recorded before stream H, and tests.
    case sandbox

    public var label: String {
        switch self {
        case .vm: "in a VM"
        case .container: "in a container"
        case .sandbox: "sandboxed"
        }
    }
}

/// Which runtime a planning agent's turn runs in (stream H): the micro-VM when this Mac runs it
/// (macOS 26 and later, its supply published); else Docker or OrbStack when one answers; else, on
/// a Mac with neither installed, stream C's sandbox with the reason (F-R1). A runtime that is this
/// Mac's but not ready (the VM still downloading or failed, Docker installed but not answering or
/// still building) refuses the turn with the reason: never a fallback to another runtime or the
/// sandbox on that turn (re-review 3 N-2b).
public enum AgentRuntimeChoice: Equatable, Sendable {
    case vm(AgentMicroVM.Ready)
    case docker(docker: String, image: String)
    /// Neither runtime is installed: stream C's sandbox, with why (F-R1).
    case sandbox(String)
    case refused(String)

    /// `docker` is asked only when the VM is not this Mac's runtime. Nil for either: not configured.
    public static func choose(vm: AgentMicroVM.Availability?, docker: () -> AgentContainerRuntime.Availability?) -> AgentRuntimeChoice {
        var unsupported: String?
        switch vm {
        case .ready(let ready): return .vm(ready)
        case .failing(let why): return .refused(why)
        case .unsupported(let why): unsupported = why
        case nil: break
        }
        switch docker() {
        case .ready(let docker, let image): return .docker(docker: docker, image: image)
        case .failing(let why): return .refused(why)
        case .absent(let why):
            return .sandbox(why)
        case nil:
            return .sandbox(unsupported ?? "no agent runtime is configured")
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
    /// The CLI's login could not be handed to the turn's proxy: the agent is refused.
    case loginUnavailable(AgentID, String)
    /// No container runtime answers, or the image is not built yet.
    case unavailable(String)
    /// Stream I: the turn's local model can't be reached through the proxy (no such provider, not
    /// on loopback, or not answering). Never a fallback to running unconfined.
    case localModelUnavailable(String)

    public var description: String {
        switch self {
        case .refusedMount(let path): "\(path) would expose the Mac's disk or home folder to the agent"
        case .loginUnavailable(let agent, let why): "\(agent.displayName)'s login can't be handed to a container: \(why)"
        case .unavailable(let why): why
        case .localModelUnavailable(let why): "OpenCode's local model can't be used: \(why)"
        }
    }
}

/// Runs a headless planning agent in a fresh Linux container (planning v2 wave 2, stream F).
/// Measured on this Mac on 2026-11-04 (`docs/superpowers/research/2026-11-04-agent-containers.md`):
/// inside, no Mac process, environment, keychain, ssh-agent or home is visible. Each turn is two
/// containers on a network of their own, created with `--internal` so it has no route out:
/// - **the agent** (`fd-agent-init`): its firewall allows the proxy alone. It mounts the repo and
///   the workspace (read-only, a worktree's main `.git` too), the writable folders and the scratch
///   (read-write, the task copy is there), each at its Mac path, so citations, diffs and quotes
///   need no translation. Its home is a fresh tmpfs, seeded with a placeholder login and the
///   sessions `--resume` needs (`AgentSessions`); no login is ever inside it (review F-1, F-2);
/// - **the proxy** (`fd-proxy-init`): also on the default bridge, holds the real token, passes
///   requests to the CLI's one API host with the auth header set, and reaches nothing on the Mac
///   or the LAN.
/// Both are labelled Flight Deck's, removed with the network when the turn ends, and stop
/// themselves within 45 s of Flight Deck's heartbeat stopping (review F-5).
public struct AgentContainer: Sendable {
    public static let imageName = "flightdeck-agent"
    public static let label = "dev.flightdeck.agent"
    public static let runnerLabel = "dev.flightdeck.agent.runner"
    /// The container's own paths.
    public static let home = "/home/agent"
    public static let path = "/opt/fd/bin:/usr/local/bin:/usr/bin:/bin"
    /// No turn outlives this, even with its heartbeat still beating.
    public static let ceilingSeconds = 3 * 60 * 60
    static let log = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "AgentContainer")

    /// The runtime's CLI (`docker`, OrbStack's included) and the image tag it runs.
    public let runtime: AgentContainerRuntime
    /// Flight Deck's session store, one folder per agent, account and project.
    public let homesRoot: URL
    public let login: AgentLogin
    /// Agents refused in a container. None since agy goes through the proxy by name (2026-11-26):
    /// the login its file tools can read in here is the placeholder, which F-R6 lacked.
    public let refusedAgents: Set<AgentID>

    public init(runtime: AgentContainerRuntime, homesRoot: URL = AgentContainer.defaultHomesRoot, login: AgentLogin = .system,
                refusedAgents: Set<AgentID> = []) {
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

    /// The Mac folders the agent sees, sorted by target so a folder's parent mounts first. A
    /// folder inside a mount with the same or stronger access is left to it; a folder both
    /// readable and writable is writable; a writable folder inside a read-only one is its own
    /// mount. Each Mac path keeps its path. The disk, `/Users` and the home folder or any parent
    /// of it are refused, and so is any path in `named` (the ones a person named in the request,
    /// `AgentSandboxPolicy.namedPaths`) that the deny list covers.
    public static func mounts(readable: [String], writable: [String], scratch: String, userHome: String,
                              named: [String] = []) throws(AgentContainerError) -> [AgentMount] {
        func clean(_ path: String) -> String {
            let lexical = AgentSandbox.lexical(path)
            return lexical.count > 1 && lexical.hasSuffix("/") ? String(lexical.dropLast()) : lexical
        }
        let home = clean(userHome)
        // Credentials and Flight Deck's own data are never mounted for a path a person named. Not
        // for the folders Flight Deck grants a seat itself: the intake's own folders are in its data.
        if let denied = named.first(where: { NamedPaths.denial(of: $0, home: userHome) != nil }) { throw .refusedMount(denied) }
        for path in (readable + writable).map(clean) where path == "/" || path == "/Users" || path == "/Volumes"
            || path == home || home.hasPrefix(path + "/") {
            throw .refusedMount(path)
        }
        func inside(_ path: String, _ folder: String) -> Bool { path == folder || path.hasPrefix(folder + "/") }
        let rw = AgentSandbox.unique(writable.map(clean) + [clean(scratch)])
        let ro = AgentSandbox.unique(readable.map(clean))
        var mounts: [AgentMount] = []
        for path in rw where !rw.contains(where: { $0 != path && inside(path, $0) }) {
            mounts.append(AgentMount(source: path, target: path, readOnly: false))
        }
        for path in ro where !rw.contains(where: { inside(path, $0) }) && !ro.contains(where: { $0 != path && inside(path, $0) }) {
            mounts.append(AgentMount(source: path, target: path, readOnly: true))
        }
        return mounts.sorted { $0.target < $1.target }
    }

    // MARK: - Environment

    /// The sandbox's allow-list (`AgentSandbox.allowListed`), with every home a CLI reads moved
    /// to the container's fresh one: no Mac path to a home survives.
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

    /// The flags both containers share: removed after, Flight Deck's labels, every capability
    /// dropped but the ones the init scripts need before they drop them all, read-only root,
    /// IPv6 off, no image pull, never a tty or stdin.
    static func commonArguments(name: String, runnerPID: Int32, runnerStart: Int, caps: [String]) -> [String] {
        var args = ["--rm", "--init", "--name", name, "--pull", "never",
                    "--label", "\(label)=1", "--label", "\(runnerLabel)=\(runnerPID)" + (runnerStart > 0 ? ":\(runnerStart)" : ""),
                    "--cap-drop", "ALL"]
        for cap in caps { args += ["--cap-add", cap] }
        return args + ["--security-opt", "no-new-privileges", "--read-only", "--tmpfs", "/tmp:rw,exec,size=2g",
                       "--tmpfs", "/run:rw,size=16m", "--sysctl", "net.ipv6.conf.all.disable_ipv6=1", "--pids-limit", "2048"]
    }

    static let initCaps = ["NET_ADMIN", "SETUID", "SETGID", "SETPCAP", "KILL"]

    /// The agent's `docker run`: on the turn's internal network alone, a fresh tmpfs home.
    public static func runArguments(name: String, image: String, network: String, cwd: String, mounts: [AgentMount],
                                    environment: [String: String], runnerPID: Int32, runnerStart: Int = 0,
                                    command: [String]) -> [String] {
        var args = ["run"] + commonArguments(name: name, runnerPID: runnerPID, runnerStart: runnerStart, caps: initCaps)
        args += ["--network", network, "--tmpfs", "\(home):rw,uid=1000,gid=1000,mode=0700,size=1g", "-w", cwd]
        for mount in mounts { args += ["--mount", mount.argument] }
        for key in environment.keys.sorted() { args += ["-e", "\(key)=\(environment[key]!)"] }
        return args + [image] + command
    }

    /// The proxy's `docker run -d` (re-review NEW-1): started on the turn's own egress network,
    /// never Docker's shared default bridge, and joined to the turn's internal network as
    /// `fd-proxy` afterwards. Its firewall accepts connections from `agentSubnet` alone. Its log
    /// holds only nginx's refusals, by method and path, read at teardown.
    static func proxyArguments(name: String, image: String, egress: String, agentSubnet: String, agentGateway: String, login: String,
                               tls: String, heartbeat: String, runnerPID: Int32, runnerStart: Int) -> [String] {
        ["run", "-d"] + commonArguments(name: name, runnerPID: runnerPID, runnerStart: runnerStart, caps: initCaps + ["CHOWN"])
            + ["--network", egress, "--log-driver", "json-file", "--log-opt", "max-size=1m", "-e", "FD_AGENT_SUBNET=\(agentSubnet)",
               "-e", "FD_AGENT_GATEWAY=\(agentGateway)",
               "--entrypoint", "/opt/fd/bin/fd-proxy-init",
               "--mount", AgentMount(source: login, target: "/run/fd-login", readOnly: false).argument,
               "--mount", AgentMount(source: tls, target: "/run/fd-tls", readOnly: false).argument,
               "--mount", AgentMount(source: heartbeat, target: "/run/fd-heartbeat", readOnly: true).argument,
               image]
    }

    /// Stream I: the local model's relay sidecar, `docker run -i` (its stdio is the relay's only
    /// way out): `fd-proxy` on the turn's internal network alone, as uid 1001 with no capability,
    /// the agent image's Perl running `AgentStdioRelay.script`. No mount, no log.
    static func relayArguments(name: String, image: String, network: String, runnerPID: Int32, runnerStart: Int) -> [String] {
        ["run", "-i"] + commonArguments(name: name, runnerPID: runnerPID, runnerStart: runnerStart, caps: [])
            + ["--network", network, "--network-alias", "fd-proxy", "--user", "1001:1001", "--log-driver", "none",
               "--memory", "256m", "--entrypoint", "/usr/bin/perl", image, "-e", AgentStdioRelay.script]
    }

    /// The command inside: the CLI under a hard ceiling (`ceilingSeconds`), its proxy settings
    /// first, and the nested sandboxes it would start given way, as in the Mac sandbox (codex's
    /// Linux sandbox needs namespaces the container does not grant; the container is the boundary).
    static func command(_ executable: String, _ arguments: [String], agent: AgentID?, proxy: [String] = []) -> [String] {
        ["timeout", "-k", "10", "\(ceilingSeconds)", (executable as NSString).lastPathComponent]
            + proxy + AgentSandbox.yieldingNestedSandboxes(agent, arguments)
    }

    // MARK: - The launch

    /// The turn's folders on the Mac, each beside the scratch (never inside it: the scratch is
    /// mounted where the agent writes): the proxy's login, the agent's seed and session output,
    /// the proxy's CA, and the heartbeat. `owner` is a file, not a folder (final review W-1): the
    /// runner's `pid:start`, written before the folders and removed after them, so a sweep can
    /// tell a live turn from a dead one at any age.
    public struct TurnFolders: Sendable {
        public let login, seed, out, tls, heartbeat, owner: URL
        public init(scratch: URL) {
            func beside(_ suffix: String) -> URL {
                scratch.deletingLastPathComponent().appendingPathComponent(scratch.lastPathComponent + "-" + suffix, isDirectory: true)
            }
            login = beside("login"); seed = beside("seed"); out = beside("out"); tls = beside("tls"); heartbeat = beside("hb")
            owner = scratch.deletingLastPathComponent().appendingPathComponent(scratch.lastPathComponent + "-owner", isDirectory: false)
        }
        /// The owner marker last: removed in this order, a turn's folders are never left unowned.
        var all: [URL] { [login, seed, out, tls, heartbeat, owner] }
    }

    /// `command` in a container, or why it can't run in one (the caller refuses the agent).
    /// `scratch` is made by the caller's sandbox, with the task copy in it.
    func launch(_ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
                environment: [String: String], cwd: URL, policy: AgentSandboxPolicy, image: String,
                docker: String, scratch: URL, userHome: URL) throws(AgentContainerError) -> AgentLaunch {
        let agent = AgentID.allCases.first { AgentProfiles.profile(for: $0).binaryName == command.executable }
        if let agent, refusedAgents.contains(agent) { throw .unavailable("\(agent.displayName) can't go through Flight Deck's login proxy") }
        let real = { (url: URL) in AgentSandbox.real(url.path) }
        let granted = policy.grantedReadable()
        var readable = granted.map(real)
        readable += readable.compactMap(AgentSandbox.commonGitFolder)
        // A named file is bound read-only as itself: Docker can bind one file.
        readable += policy.grantedReadableFiles().map(real)
        // A path the caller named through a link (`/var/folders` for `/private/var/folders`) is
        // mounted at that name too, so a path in a prompt resolves inside as it does on the Mac.
        let named = granted.map { AgentSandbox.lexical($0.path) }.filter { !readable.contains($0) }
        let writable = policy.writable.map(real)
        let namedWritable = policy.writable.map { AgentSandbox.lexical($0.path) }.filter { !writable.contains($0) }
        var mounts = try Self.mounts(readable: readable, writable: writable, scratch: scratch.path, userHome: userHome.path,
                                     named: policy.namedPaths.map(real))
        for alias in named + namedWritable {
            guard let source = mounts.first(where: { $0.target == AgentSandbox.real(alias) }) else { continue }
            mounts.append(AgentMount(source: source.source, target: alias, readOnly: source.readOnly))
        }

        let plan = try agent.map { a throws(AgentContainerError) in try login.stage(a, environment: environment, arguments: command.arguments) }
        let folders = TurnFolders(scratch: scratch)
        let turn = String(UUID().uuidString.prefix(12).lowercased())
        let name = "\(Self.imageName)-\(turn)", proxyName = name + "-proxy", network = name + "-net", egress = name + "-egress"
        let runtime = self.runtime
        let store = agent.map { homesRoot.appendingPathComponent(agentHomeKey(agent: $0, environment: environment, project: real(cwd)), isDirectory: true) }
        let roots = agent.map { AgentSessions.roots($0, cwd: real(cwd)) } ?? []
        var heartbeat: AgentHeartbeat?
        // Stream I: a local model's turn has the Mac's proxy and a stdio relay for its sidecar.
        var relay: AgentStdioRelay?, localProxy: AgentLoginProxy?
        var renewal: AgentTokenRenewal?
        func undo() {
            AgentTurnLog.note("turn \(turn): launch undone, removing its containers and folders (\(folders.heartbeat.lastPathComponent))")
            renewal?.stop(); relay?.stop(); localProxy?.stop()
            for container in [name, proxyName] { Self.remove(container, runtime: runtime, docker: docker) }
            for net in [network, egress] { _ = runtime.exec(["network", "rm", net], docker: docker, timeout: 20) }
            heartbeat?.stop()
            for folder in folders.all { SafeFiles.removeTree(folder) }
        }
        let start = Self.processStart(getpid()) ?? 0
        do {
            guard SafeFiles.write(Data("\(getpid()):\(start)".utf8), to: folders.owner.path) else {
                throw AgentContainerError.unavailable("could not mark the turn's folders as this runner's: errno \(errno)")
            }
            for folder in [folders.seed, folders.out, folders.tls] where mkdir(folder.path, 0o700) != 0 {
                throw AgentContainerError.unavailable("could not make the turn's folders: errno \(errno)")
            }
            heartbeat = try AgentHeartbeat(folder: folders.heartbeat)
            // The fresh home's seed: the placeholder login, then the sessions to resume.
            for (relative, data) in plan?.placeholders ?? [:] where !SafeFiles.write(data, under: folders.seed, at: relative) {
                throw AgentContainerError.unavailable("could not write the placeholder login")
            }
            if let store { AgentSessions.seed(roots, session: policy.resumeSessionID, from: store, to: folders.seed) }
            let labels = ["--label", "\(Self.label)=1", "--label", "\(Self.runnerLabel)=\(getpid()):\(start)"]
            guard let made = runtime.exec(["network", "create", "--internal"] + labels + [network], docker: docker, timeout: 30),
                  made.status == 0 else { throw AgentContainerError.unavailable("could not make the turn's network") }
            if let plan, plan.local != nil {
                // Stream I: no egress network and no nginx. The sidecar is `fd-proxy` on the turn's
                // internal network alone, relaying each connection over its stdio to the Mac's proxy
                // (`AgentStdioRelay`), which alone speaks to the model on the Mac's loopback.
                let rules: AgentProxyRules
                do { rules = try AgentProxyRules(plan) } catch { throw AgentContainerError.localModelUnavailable("its proxy plan is malformed (\(error))") }
                let proxy = AgentLoginProxy(loopbackRules: rules)
                localProxy = proxy
                let started = AgentStdioRelay(proxy: proxy)
                relay = started
                try started.start(docker: docker, arguments: Self.relayArguments(name: proxyName, image: image, network: network,
                                                                                  runnerPID: getpid(), runnerStart: start),
                                  environment: runtime.clientEnvironment(environment))
            } else if let plan {
                // Re-review NEW-1: the proxy's way out is a bridge of its own with traffic between
                // its containers off, and it accepts connections from the agent's subnet alone.
                guard let out = runtime.exec(["network", "create", "-o", "com.docker.network.bridge.enable_icc=false"] + labels + [egress],
                                             docker: docker, timeout: 30), out.status == 0,
                      let inspected = runtime.exec(["network", "inspect", "-f", "{{range .IPAM.Config}}{{.Subnet}} {{.Gateway}} {{end}}", network],
                                                   docker: docker, timeout: 15),
                      case let fields = inspected.stdout.split(whereSeparator: \.isWhitespace).map(String.init),
                      let at = fields.firstIndex(where: { $0.contains(".") && $0.contains("/") }), fields.indices.contains(at + 1)
                else { throw AgentContainerError.unavailable("could not make the turn's network") }
                try plan.write(into: folders.login)
                let subnet = fields[at], gateway = fields[at + 1]
                guard let proxy = runtime.exec(Self.proxyArguments(name: proxyName, image: image, egress: egress, agentSubnet: subnet,
                                                                   agentGateway: gateway,
                                                                   login: folders.login.path, tls: folders.tls.path,
                                                                   heartbeat: folders.heartbeat.path,
                                                                   runnerPID: getpid(), runnerStart: start), docker: docker, timeout: 60),
                      proxy.status == 0 else { throw AgentContainerError.unavailable("the turn's login proxy didn't start") }
                // Ready once it has published its CA (after its firewall and configuration, before
                // nginx). Only then is it joined to the agent's network under its aliases: a proxy
                // that answers to its hosts' own names (`byName`) resolved them first, while the
                // runtime's DNS still gave their real addresses.
                let ca = folders.tls.appendingPathComponent("ca.pem").path
                var waited = 0.0
                while !FileManager.default.fileExists(atPath: ca), waited < 30 { Thread.sleep(forTimeInterval: 0.2); waited += 0.2 }
                guard FileManager.default.fileExists(atPath: ca),
                      let joined = runtime.exec(["network", "connect"] + plan.networkAliases.flatMap { ["--alias", $0] } + [network, proxyName],
                                                docker: docker, timeout: 30),
                      joined.status == 0 else { throw AgentContainerError.unavailable("the turn's login proxy didn't start") }
                // agy's hour-long token: each newer one goes to the proxy before the last expires.
                if let agent, let expiry = plan.renewsBefore, plan.token != nil {
                    let login = self.login
                    renewal = AgentTokenRenewal(folder: folders.login, expiry: expiry, lead: AgentLogin.geminiRefreshWindow / 2,
                                                tick: min(15, AgentLogin.geminiRefreshWindow / 8)) {
                        login.renewedToken(agent, environment: environment)
                    }
                }
            }
        } catch let error as AgentContainerError {
            undo()
            throw error
        } catch {
            undo()
            throw .unavailable("\(error)")
        }
        mounts += [AgentMount(source: folders.seed.path, target: "/run/fd-seed", readOnly: true),
                   AgentMount(source: folders.out.path, target: "/run/fd-out", readOnly: false),
                   AgentMount(source: folders.tls.path, target: "/run/fd-tls", readOnly: true),
                   AgentMount(source: folders.heartbeat.path, target: "/run/fd-heartbeat", readOnly: true)]

        var env = Self.environment(environment)
        Self.isolateGit(&env)
        if let beads = environment["BEADS_DIR"] { env["BEADS_DIR"] = beads; env["BEADS_DB"] = beads + "/beads.db" }
        env.merge(plan?.environment ?? [:]) { _, new in new }
        if !roots.isEmpty { env["FD_SESSION_PATHS"] = roots.map(\.path).joined(separator: ":") }
        if plan == nil { env["FD_NO_PROXY"] = "1" }
        let arguments = Self.runArguments(name: name, image: image, network: network, cwd: real(cwd), mounts: mounts, environment: env,
                                          runnerPID: getpid(), runnerStart: start,
                                          command: Self.command(command.executable, command.arguments, agent: agent,
                                                                proxy: plan?.arguments ?? []))
        var launch = AgentLaunch(executable: docker, arguments: arguments, environment: runtime.clientEnvironment(environment),
                                 scratch: scratch)
        launch.confinement = .container
        let beat = heartbeat, turnRelay = relay, turnProxy = localProxy, turnRenewal = renewal
        AgentTurnLog.note("turn \(turn): launched \(agent?.rawValue ?? command.executable) for runner \(getpid()):\(start), "
                          + "folders \(folders.heartbeat.deletingLastPathComponent().path)/\(scratch.lastPathComponent)-*")
        launch.teardown = {
            AgentTurnLog.note("turn \(turn): teardown started")
            turnRenewal?.stop(); turnRelay?.stop(); turnProxy?.stop()
            // `--rm` removes a container whose CLI exited; one whose `docker run` was killed (a
            // stopped turn) is removed here, then the proxy and the network. Never anything but
            // this turn's. Then the session files the turn changed or made go to the store (final review W-2). The
            // proxy's refusals (method and path only, NEW-2) are logged first.
            let logs = AgentContainerRuntime.Collected()
            _ = runtime.exec(["logs", "--tail", "200", proxyName], docker: docker, timeout: 15, onOutput: { logs.append($0) })
            for line in String(decoding: logs.data, as: UTF8.self).split(separator: "\n") where line.hasPrefix("fd-proxy refused ") {
                Self.log.notice("\(line, privacy: .public)")
            }
            for container in [name, proxyName] { Self.remove(container, runtime: runtime, docker: docker) }
            for net in [network, egress] { _ = runtime.exec(["network", "rm", net], docker: docker, timeout: 20) }
            beat?.stop()
            if let store { AgentSessions.merge(roots, from: folders.out, seed: folders.seed, to: store) }
            for folder in folders.all { SafeFiles.removeTree(folder) }
            AgentTurnLog.note("turn \(turn): torn down, containers and folders removed")
        }
        return launch
    }

    /// Removes a turn folder the agent could write into, following none of its links (F-3).
    public static func removeTurnFolder(_ folder: URL) { SafeFiles.removeTree(folder) }

    /// One session store per agent, account and project: nothing one project's turn leaves
    /// there reaches another project's.
    func agentHomeKey(agent: AgentID?, environment: [String: String], project: String) -> String {
        Self.homeKey(agent: agent, environment: environment, project: project)
    }

    static func homeKey(agent: AgentID?, environment: [String: String], project: String) -> String {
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
        AgentTurnLog.note("container \(name) outlived its turn: still listed after 20 removals")
    }

    /// `pid`'s start time in seconds, so a reused pid is not taken for the runner.
    static func processStart(_ pid: Int32) -> Int? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return Int(info.kp_proc.p_starttime.tv_sec)
    }

    static func runnerGone(_ owner: Substring) -> Bool { whyRunnerGone(owner) != nil }

    /// Why `owner`'s runner counts as gone, for the turn log; nil while it runs.
    static func whyRunnerGone(_ owner: Substring) -> String? {
        let parts = owner.split(separator: ":")
        guard let pid = parts.first.flatMap({ Int32($0) }) else { return nil }
        let started = parts.count > 1 ? Int(parts[1]) : nil
        let alive = kill(pid, 0) == 0 || errno == EPERM
        guard alive else { return "runner \(owner) is not running" }
        guard let started else { return nil }
        let now = processStart(pid)
        return now == started ? nil : "pid \(pid) now started at \(now.map(String.init) ?? "unknown"), the marker says \(started)"
    }

    /// Removes every Flight Deck agent container and network whose runner (`runnerLabel`: pid
    /// and start time) is no longer running, and the turn folders of every turn that is over
    /// (`removeStaleTurnFolders`), a staged login a crash left among them (review F-5). Only
    /// objects carrying Flight Deck's label are listed.
    public func reapOrphans(docker: String, tempRoot: URL = FileManager.default.temporaryDirectory) {
        let containers = runtime.exec(["ps", "-a", "--filter", "label=\(Self.label)=1", "--format",
                                       "{{.Names}} {{.Label \"\(Self.runnerLabel)\"}}"], docker: docker, timeout: 10)
        if containers?.status != 0 {
            AgentTurnLog.note("sweep: could not list agent containers (\(containers.map { "status \($0.status)" } ?? "no answer")), checking folders anyway")
        }
        if let listing = containers, listing.status == 0 {
            for line in listing.stdout.split(separator: "\n") {
                let parts = line.split(separator: " ")
                guard parts.count == 2, parts[0].hasPrefix(Self.imageName + "-"), let why = Self.whyRunnerGone(parts[1]) else { continue }
                Self.log.info("removing an agent container its runner left: \(parts[0], privacy: .public)")
                AgentTurnLog.note("sweep: removing container \(parts[0]): \(why)")
                Self.remove(String(parts[0]), runtime: runtime, docker: docker)
            }
        }
        if let listing = runtime.exec(["network", "ls", "--filter", "label=\(Self.label)=1", "--format",
                                       "{{.Name}} {{.Label \"\(Self.runnerLabel)\"}}"], docker: docker, timeout: 10), listing.status == 0 {
            for line in listing.stdout.split(separator: "\n") {
                let parts = line.split(separator: " ")
                guard parts.count == 2, parts[0].hasPrefix(Self.imageName + "-"), let why = Self.whyRunnerGone(parts[1]) else { continue }
                AgentTurnLog.note("sweep: removing network \(parts[0]): \(why)")
                _ = runtime.exec(["network", "rm", String(parts[0])], docker: docker, timeout: 20)
            }
        }
        Self.removeStaleTurnFolders(in: tempRoot)
    }

    /// `reapOrphans` once, in the background, when Flight Deck starts (re-review F-5). Nothing
    /// happens on a Mac with no container runtime, or one that doesn't answer.
    public static func reapAtStartup(_ container: AgentContainer = .system) {
        DispatchQueue.global(qos: .utility).async {
            container.pruneSessions()
            guard let docker = container.runtime.docker(path: ProcessInfo.processInfo.environment["PATH"] ?? ""),
                  container.runtime.exec(["version", "--format", "{{.Server.Version}}"], docker: docker, timeout: 30)?.status == 0
            else { removeStaleTurnFolders(in: FileManager.default.temporaryDirectory); return }
            container.reapOrphans(docker: docker)
        }
    }

    /// The folders (`fd-agent-*-login`, `-seed`, `-out`, `-tls`, `-hb`) of every turn that is
    /// provably over (final review W-1). A turn's `-owner` marker names its runner's pid and start
    /// time; its folders go only once that runner is gone, never because of their age: a turn may
    /// run for hours, and its `-out` keeps its launch time until the CLI exits. A turn with no
    /// marker (left by a build before it) goes once every folder is older than `age` and its
    /// heartbeat has not beaten for as long. An unreadable marker keeps the turn.
    public static func removeStaleTurnFolders(in tempRoot: URL, olderThan age: TimeInterval = 600, now: Date = Date()) {
        let root = AgentSandbox.real(tempRoot.path)
        let fd = open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let suffixes = ["-login", "-seed", "-out", "-tls", "-hb"]
        func info(_ name: String) -> stat? {
            var info = stat()
            return fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 ? info : nil
        }
        var turns: [String: [String]] = [:]
        for name in SafeFiles.entries(fd) where name.hasPrefix("fd-agent-") {
            if let suffix = suffixes.first(where: name.hasSuffix), let found = info(name), (found.st_mode & S_IFMT) == S_IFDIR {
                turns[String(name.dropLast(suffix.count)), default: []].append(name)
            } else if name.hasSuffix("-owner") {
                // A marker whose folders were never made (a crash between the two) goes with its runner.
                turns[String(name.dropLast("-owner".count)), default: []] += []
            }
        }
        for (turn, folders) in turns {
            let why: String?
            if let owner = info(turn + "-owner") {
                guard (owner.st_mode & S_IFMT) == S_IFREG, let text = readOwner(fd, turn + "-owner") else { continue }
                why = whyRunnerGone(Substring(text))
            } else {
                let old = { (name: String) in info(name).map { now.timeIntervalSince1970 - Double($0.st_mtimespec.tv_sec) > age } ?? true }
                why = folders.allSatisfy(old) && old(turn + "-hb") ? "no owner marker, and every folder unchanged for \(Int(age)) s" : nil
            }
            guard let why else { continue }
            Self.log.info("removing the folders of a turn that is over: \(turn, privacy: .public)")
            AgentTurnLog.note("sweep: removing the folders of \(turn) (\(folders.sorted().joined(separator: ", "))): \(why)")
            for name in folders { SafeFiles.removeTree(URL(fileURLWithPath: root).appendingPathComponent(name)) }
            unlinkat(fd, turn + "-owner", 0)
        }
    }

    /// A turn's owner marker (`pid:start`), read without following a link; nil when it is not one.
    private static func readOwner(_ folder: Int32, _ name: String) -> String? {
        let file = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { return nil }
        defer { close(file) }
        var buffer = [UInt8](repeating: 0, count: 64)
        let n = read(file, &buffer, buffer.count)
        guard n > 0 else { return nil }
        let text = String(decoding: buffer.prefix(n), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.allSatisfy { $0.isNumber || $0 == ":" } && !text.isEmpty ? text : nil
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
