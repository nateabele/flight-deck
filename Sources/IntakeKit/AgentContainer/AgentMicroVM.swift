import CryptoKit
import Darwin
import Foundation
import os
import Virtualization

/// One micro-VM turn, as the launch hands it to the VM's owner (`flightdeck-agent-vm run
/// <spec>`): everything the helper needs, and no secret. The token is in `proxy.tokenFile` (0600,
/// in a 0700 folder), which the helper reads and removes before the VM boots.
public struct AgentVMTurnSpec: Codable, Sendable, Equatable {
    public struct Share: Codable, Sendable, Equatable {
        public var source: String
        public var target: String
        public var readOnly: Bool
    }

    public struct Proxy: Codable, Sendable, Equatable {
        public var upstream: String
        public var allowedPaths: [String]
        /// Nil: the plan sends no auth header (opencode's free models).
        public var tokenFile: String?
        /// The guest's TLS listener (8443) with a per-turn CA, for CLIs that speak HTTPS to the proxy.
        public var tls: Bool
        /// Review H-1: where the CLI's WebSocket may be tunnelled (`AgentProxyPlan.upgradePaths`).
        public var upgradePaths: [String]? = nil
        /// Stream I: the user's local model on the Mac's loopback; the helper's proxy speaks to its
        /// port (plain HTTP unless its base URL is https) with no token.
        public var local: AgentLocalUpstream? = nil
    }

    /// The supply: the cache folder (its `store/` is Containerization's image store), the
    /// kernel, the init filesystem, the base ext4 each turn clones and the image it came from.
    public var root: String
    public var kernel: String
    public var initfs: String
    public var base: String
    public var imageReference: String
    public var cpus: Int
    public var memoryMiB: Int
    /// The Mac folders the guest sees, each at its Mac path, read-only enforced by the host.
    public var shares: [Share]
    /// Paths a caller named through a link (`/var/folders` for `/private/var/folders`), made as
    /// links in the guest so they resolve as on the Mac.
    public var links: [String: String]
    /// The fresh home's seed (read-only, `/run/fd-seed`) and the sessions' way out (`/run/fd-out`).
    public var seed: String
    public var out: String
    public var proxy: Proxy?
    public var cwd: String
    public var environment: [String: String]
    public var command: [String]
    /// Home-relative folders whose transcripts are copied out after the CLI exits (`AgentSessions`).
    public var sessionPaths: [String]
    /// Debug probes only: a script run as guest root, with every capability, while the CLI runs.
    public var rootProbe: String?
}

/// Runs a headless planning agent in a Linux micro-VM, Apple's Containerization on
/// Virtualization.framework (planning v2 wave 2, stream H). Measured by stream G
/// (`docs/superpowers/research/2026-11-04-agent-microvms.md`): the VM has no network interface;
/// its only way out is one unix socket, relayed over vsock, served by the in-process login proxy
/// (`AgentLoginProxy`, F's nginx rules in Swift). The repo is shared read-only at its Mac path
/// (enforced by the host), the writable folders read-write, nothing else. Its root is a fresh
/// APFS clone of one base ext4 each turn, seeded with a placeholder login and the sessions to
/// resume; only transcripts come out, through `SafeFiles`. The VM dies with the process that
/// owns it (measured, kill -9), so there is no watchdog and no heartbeat.
///
/// The VM's owner is `flightdeck-agent-vm` (Contents/MacOS), the one Flight Deck executable that
/// holds `com.apple.security.virtualization`: the launch runs it as the turn's process, so a
/// stopped turn stops its VM. The runner (`flightdeck`) never links the framework.
public struct AgentMicroVM: Sendable {
    public static let helperName = "flightdeck-agent-vm"
    /// G measured a first `rg` over this repo at 1.3 s with 8 vCPUs, 4 s with 2.
    public static let cpus = 8
    public static let memoryMiB = 2048
    static let log = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "AgentMicroVM")

    /// The supply cache: kernel, image store, init filesystem, base ext4, turn disks.
    public let root: URL
    /// The helper, or nil when this build has none.
    public let helper: String?
    public let homesRoot: URL
    public let login: AgentLogin
    public let refusedAgents: Set<AgentID>
    public let local: AgentVMPins.Local?
    /// macOS 26 or later, and this Mac can run a VM.
    let supported: @Sendable () -> Bool

    public init(root: URL = AgentMicroVM.defaultRoot, helper: String? = AgentMicroVM.findHelper(),
                homesRoot: URL = AgentContainer.defaultHomesRoot, login: AgentLogin = .system,
                refusedAgents: Set<AgentID> = AgentSandbox.unconfinableAgents,
                local: AgentVMPins.Local? = AgentVMPins.Local.from(ProcessInfo.processInfo.environment),
                supported: @escaping @Sendable () -> Bool = AgentMicroVM.hostSupportsVMs) {
        self.root = root; self.helper = helper; self.homesRoot = homesRoot; self.login = login
        self.refusedAgents = refusedAgents; self.local = local; self.supported = supported
    }

    public static let system = AgentMicroVM()

    public static var defaultRoot: URL {
        AgentSandbox.accountHome.appendingPathComponent("Library/Application Support/Flight Deck/agent-vm", isDirectory: true)
    }

    @Sendable public static func hostSupportsVMs() -> Bool {
        guard #available(macOS 26, *) else { return false }
        return VZVirtualMachine.isSupported
    }

    /// `flightdeck-agent-vm` beside this process's executable (the app's and the CLI's
    /// Contents/MacOS), else beside IntakeKit's framework (a build's products folder, for tests).
    public static func findHelper() -> String? {
        final class Anchor {}
        var folders = [Bundle.main.executableURL?.deletingLastPathComponent(),
                       Bundle(for: Anchor.self).bundleURL.deletingLastPathComponent()]
        #if DEBUG
        if let explicit = ProcessInfo.processInfo.environment["FD_AGENT_VM_HELPER"] { folders.insert(URL(fileURLWithPath: explicit).deletingLastPathComponent(), at: 0) }
        #endif
        return folders.compactMap { $0?.appendingPathComponent(helperName).path }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    // MARK: - The supply

    /// `ready.json`, written by the helper's `prepare` once every piece is verified and in place.
    public struct Manifest: Codable, Sendable, Equatable {
        public var expected: AgentVMPins.Expected
        /// File names in the supply folder (`initfs` in its `store/`), each named after the pin it
        /// was made from (review H-3), so a changed pin never boots an artefact of the old one.
        public var kernel: String
        public var initfs: String
        public var base: String
        public var imageReference: String

        public init(expected: AgentVMPins.Expected, kernel: String, initfs: String, base: String, imageReference: String) {
            self.expected = expected; self.kernel = kernel; self.initfs = initfs; self.base = base; self.imageReference = imageReference
        }
    }

    /// The init filesystem built from the vminit image `vminitDigest` (review H-3).
    public static func initfsName(vminitDigest: String) -> String {
        "initfs-" + vminitDigest.replacingOccurrences(of: "sha256:", with: "").prefix(16) + ".ext4"
    }

    public struct Ready: Sendable, Equatable {
        public var kernel: String
        public var initfs: String
        public var base: String
        public var imageReference: String
    }

    /// Where a `prepare` stands, written by the helper, read by every Flight Deck process.
    public struct Status: Codable, Sendable, Equatable {
        public enum State: String, Codable, Sendable { case preparing, failed, ready }
        public var state: State
        /// What it is doing: "downloading the Linux kernel", "unpacking the agent image"…
        public var step: String
        public var fraction: Double?
        public var why: String?
        public var updated: Date

        public init(state: State, step: String = "", fraction: Double? = nil, why: String? = nil, updated: Date = Date()) {
            self.state = state; self.step = step; self.fraction = fraction; self.why = why; self.updated = updated
        }

        /// The thread header's words: "Preparing the agent VM: downloading the Linux kernel… 40%".
        public var label: String? {
            switch state {
            case .preparing:
                let what = step.isEmpty ? "Preparing the agent VM…" : "Preparing the agent VM: \(step)…"
                return fraction.map { "\(what) \(Int(($0 * 100).rounded()))%" } ?? what
            case .failed: return "The agent VM could not be prepared" + (why.map { ": \($0)" } ?? "")
            case .ready: return nil
            }
        }
    }

    public var manifestFile: URL { root.appendingPathComponent("ready.json") }
    public var statusFile: URL { root.appendingPathComponent("status.json") }

    /// The status, unless it is a `prepare` that stopped reporting ten minutes ago (it died).
    public func status(now: Date = Date()) -> Status? {
        guard let data = try? Data(contentsOf: statusFile), let status = try? JSONDecoder.withISODates.decode(Status.self, from: data) else { return nil }
        if status.state == .preparing, now.timeIntervalSince(status.updated) > 600 { return nil }
        return status
    }

    public enum Availability: Sendable, Equatable {
        /// Not this Mac's runtime (before macOS 26, no VM support, no helper, nothing
        /// published): the choice moves on to Docker.
        case unsupported(String)
        case ready(Ready)
        /// This Mac's runtime, not ready for this turn (still downloading, a failed or bad
        /// download): the agent is refused, never run elsewhere.
        case failing(String)
    }

    /// Ready when `ready.json` holds what is expected now and every file is there; else a
    /// `prepare` starts (one at a time) and the agent waits.
    public func availability() -> Availability {
        guard supported() else { return .unsupported("this Mac can't run Flight Deck's agent VM (macOS 26 or later)") }
        guard let helper else { return .unsupported("this build has no agent VM helper") }
        guard let expected = AgentVMPins.expected(local: local) else {
            return .unsupported("Flight Deck's agent VM image isn't published yet")
        }
        if let ready = ready(expected) { return .ready(ready) }
        return .failing(startPrepare(helper: helper, expected: expected))
    }

    func ready(_ expected: AgentVMPins.Expected) -> Ready? {
        guard let data = try? Data(contentsOf: manifestFile), let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              manifest.expected == expected, manifest.initfs == Self.initfsName(vminitDigest: expected.vminitDigest) else { return nil }
        let ready = Ready(kernel: root.appendingPathComponent(manifest.kernel).path,
                          initfs: root.appendingPathComponent("store/" + manifest.initfs).path,
                          base: root.appendingPathComponent(manifest.base).path, imageReference: manifest.imageReference)
        return [ready.kernel, ready.initfs, ready.base].allSatisfy(FileManager.default.fileExists) ? ready : nil
    }

    /// Starts `flightdeck-agent-vm prepare` unless one is running (its status is fresh) or the
    /// last failed under ten minutes ago. Returns what the turn's refusal says.
    func startPrepare(helper: String, expected: AgentVMPins.Expected, now: Date = Date()) -> String {
        if let status = status(now: now) {
            if status.state == .preparing { return (status.label ?? "Preparing the agent VM…") + " Try again when it finishes." }
            if status.state == .failed, now.timeIntervalSince(status.updated) < 600 {
                return (status.label ?? "The agent VM could not be prepared") + ". Flight Deck retries ten minutes after the failure."
            }
        }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let data = try? JSONEncoder.withISODates.encode(Status(state: .preparing, step: "starting")) {
            try? data.write(to: statusFile, options: .atomic)
        }
        var arguments = ["prepare", root.path]
        if let image = expected.local?.imageLayout { arguments += ["--image-local", image] }
        if let kernel = expected.local?.kernel { arguments += ["--kernel-local", kernel] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: helper)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let log = root.appendingPathComponent("prepare.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let handle = try? FileHandle(forWritingTo: log)
        process.standardOutput = handle ?? FileHandle.nullDevice
        process.standardError = handle ?? FileHandle.nullDevice
        process.terminationHandler = { _ in try? handle?.close() }
        do { try process.run() } catch {
            return "Flight Deck could not start preparing its agent VM: \(error.localizedDescription)"
        }
        Self.log.info("preparing the agent VM (pid \(process.processIdentifier, privacy: .public))")
        return "Preparing the agent VM (Linux kernel, init and agent image, downloaded once). Try again when it finishes."
    }

    // MARK: - Named files

    /// Where the staged copies of named files appear in the VM.
    public static let namedTarget = "/run/fd-named"

    /// Copies each of `files` into `folder` (made empty first, so a seat never sees an earlier one's
    /// copies) as a numbered read-only file; returns the path each is given inside the VM.
    public static func stageNamedFiles(_ files: [String], into folder: URL) throws -> [String: String] {
        let fm = FileManager.default
        try? fm.removeItem(at: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var staged: [String: String] = [:]
        for (i, file) in files.enumerated() where staged[file] == nil {
            let name = String(format: "%02d-", i) + URL(fileURLWithPath: file).lastPathComponent
            let copy = folder.appendingPathComponent(name)
            try fm.copyItem(atPath: file, toPath: copy.path)
            try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: copy.path)
            staged[file] = namedTarget + "/" + name
        }
        return staged
    }

    /// `arguments` with each named file's Mac path replaced by its staged path, so the prompt names
    /// what the VM can read. Longer paths first: one file's path can start another's.
    public static func restage(_ arguments: [String], _ staged: [String: String]) -> [String] {
        guard !staged.isEmpty else { return arguments }
        let ordered = staged.sorted { $0.key.count > $1.key.count }
        return arguments.map { argument in ordered.reduce(argument) { $0.replacingOccurrences(of: $1.key, with: $1.value) } }
    }

    // MARK: - The launch

    /// `command` in a micro-VM, or why it can't run in one (the caller refuses the agent).
    func launch(_ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
                environment: [String: String], cwd: URL, policy: AgentSandboxPolicy, ready: Ready,
                scratch: URL, userHome: URL) throws(AgentContainerError) -> AgentLaunch {
        guard let helper else { throw .unavailable("this build has no agent VM helper") }
        let agent = AgentID.allCases.first { AgentProfiles.profile(for: $0).binaryName == command.executable }
        // agy reaches its hosts only by name (`AgentProxyPlan.byName`), which the VM's in-process
        // proxy does not serve yet; a container does.
        if let agent, refusedAgents.contains(agent) {
            throw .unavailable("\(agent.displayName) can't go through the micro-VM's login proxy yet; it runs in a Docker container")
        }
        let real = { (url: URL) in AgentSandbox.real(url.path) }
        let granted = policy.grantedReadable()
        var readable = granted.map(real)
        readable += readable.compactMap(AgentSandbox.commonGitFolder)
        // A share is a folder (virtiofs cannot share one file), and a named file's parent holds
        // everything else beside it, so the VM is given read-only COPIES of the named files in a
        // folder of their own (`stageNamedFiles`), shared as `/run/fd-named`.
        let namedFiles = policy.grantedReadableFiles().map(real)
        let named = (granted + policy.writable).map { AgentSandbox.lexical($0.path) }
        let writable = policy.writable.map(real)
        let mounts = try AgentContainer.mounts(readable: readable, writable: writable, scratch: scratch.path, userHome: userHome.path,
                                               named: policy.namedFolders.map(real))
        var links: [String: String] = [:]
        for alias in named where !mounts.contains(where: { $0.target == alias }) {
            let target = AgentSandbox.real(alias)
            if mounts.contains(where: { target == $0.target || target.hasPrefix($0.target + "/") }) { links[alias] = target }
        }

        let plan = try agent.map { a throws(AgentContainerError) in try login.stage(a, environment: environment, arguments: command.arguments) }
        if let plan {
            do { _ = try AgentProxyRules(plan) } catch { throw .loginUnavailable(agent!, "its proxy plan is malformed (\(error))") }
        }
        let folders = AgentContainer.TurnFolders(scratch: scratch)
        let stagedFolder = scratch.appendingPathComponent("named-files", isDirectory: true)
        let store = agent.map { homesRoot.appendingPathComponent(AgentContainer.homeKey(agent: $0, environment: environment, project: real(cwd)), isDirectory: true) }
        let roots = agent.map { AgentSessions.roots($0, cwd: real(cwd)) } ?? []
        // The owner marker last (final review W-1): a turn's folders are never left unowned.
        @Sendable func undo() { for folder in [folders.login, folders.seed, folders.out, folders.owner] { SafeFiles.removeTree(folder) } }

        var env = AgentContainer.environment(environment)
        AgentContainer.isolateGit(&env)
        if let beads = environment["BEADS_DIR"] { env["BEADS_DIR"] = beads; env["BEADS_DB"] = beads + "/beads.db" }
        env.merge(plan?.environment ?? [:]) { _, new in new }
        let spec: AgentVMTurnSpec
        do {
            // Final review W-1: the runner's `pid:start`, before any folder, so the sweep
            // (`AgentContainer.removeStaleTurnFolders`) removes them only once this runner is gone.
            guard SafeFiles.write(Data("\(getpid()):\(AgentContainer.processStart(getpid()) ?? 0)".utf8), to: folders.owner.path) else {
                throw AgentContainerError.unavailable("could not mark the turn's folders as this runner's: errno \(errno)")
            }
            for folder in [folders.login, folders.seed, folders.out] where mkdir(folder.path, 0o700) != 0 {
                throw AgentContainerError.unavailable("could not make the turn's folders: errno \(errno)")
            }
            for (relative, data) in plan?.placeholders ?? [:] where !SafeFiles.write(data, under: folders.seed, at: relative) {
                throw AgentContainerError.unavailable("could not write the placeholder login")
            }
            // The named files, as read-only copies in a folder of their own, made fresh for this seat.
            var staged: [String: String] = [:]
            if !namedFiles.isEmpty {
                do { staged = try Self.stageNamedFiles(namedFiles, into: stagedFolder) }
                catch { throw AgentContainerError.unavailable("could not stage the named files: \(error.localizedDescription)") }
            }
            // Final review W-2: the one session the turn resumes, and the files every session shares.
            if let store { AgentSessions.seed(roots, session: policy.resumeSessionID, from: store, to: folders.seed) }
            var proxy: AgentVMTurnSpec.Proxy?
            if let plan {
                var tokenFile: String?
                if let token = plan.token {
                    let file = folders.login.appendingPathComponent("token").path
                    guard SafeFiles.write(Data(token.utf8), to: file) else { throw AgentContainerError.unavailable("could not hand the login to the proxy") }
                    tokenFile = file
                }
                proxy = .init(upstream: plan.upstream, allowedPaths: plan.allowedPaths, tokenFile: tokenFile,
                              tls: plan.environment["SSL_CERT_FILE"] != nil || plan.arguments.contains { $0.contains("https://fd-proxy") },
                              upgradePaths: plan.upgradePaths.isEmpty ? nil : plan.upgradePaths, local: plan.local)
            }
            spec = AgentVMTurnSpec(
                root: root.path, kernel: ready.kernel, initfs: ready.initfs, base: ready.base, imageReference: ready.imageReference,
                cpus: Self.cpus, memoryMiB: Self.memoryMiB,
                shares: mounts.map { .init(source: $0.source, target: $0.target, readOnly: $0.readOnly) }
                    + [.init(source: folders.seed.path, target: "/run/fd-seed", readOnly: true),
                       .init(source: folders.out.path, target: "/run/fd-out", readOnly: false)]
                    + (staged.isEmpty ? [] : [.init(source: stagedFolder.path, target: Self.namedTarget, readOnly: true)]),
                links: links, seed: "/run/fd-seed", out: "/run/fd-out", proxy: proxy, cwd: real(cwd), environment: env,
                command: AgentContainer.command(command.executable, Self.restage(command.arguments, staged), agent: agent, proxy: plan?.arguments ?? []),
                sessionPaths: roots.map(\.path), rootProbe: nil)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard SafeFiles.write(try encoder.encode(spec), to: folders.login.appendingPathComponent("spec.json").path) else {
                throw AgentContainerError.unavailable("could not write the turn's spec")
            }
        } catch let error as AgentContainerError {
            undo(); throw error
        } catch {
            undo(); throw .unavailable("\(error)")
        }

        var launch = AgentLaunch(executable: helper, arguments: ["run", folders.login.appendingPathComponent("spec.json").path],
                                 environment: ["PATH": "/usr/bin:/bin", "HOME": AgentSandbox.accountHome.path], scratch: scratch)
        launch.confinement = .vm
        launch.teardown = {
            // The helper has stopped its VM and removed its disk. The session files the turn
            // changed or made go to the store under its lock (final review W-2), following no
            // link (F-3).
            if let store { AgentSessions.merge(roots, from: folders.out, seed: folders.seed, to: store) }
            undo()
        }
        return launch
    }

    // MARK: - In the guest

    /// The guest's setup, run as root before the agent: `fd-proxy` resolves to the guest's own
    /// loopback, where nginx forwards 8080 (and 8443 with the per-turn certificate, from this
    /// process's environment, never a file on the Mac) to the relayed proxy socket; the links a
    /// path was named through; the CA bundle; the fresh home seeded as the agent.
    public static func guestSetup(_ spec: AgentVMTurnSpec) -> String {
        func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        var lines = ["set -eu", "fail() { echo \"fd-vm-setup: $*\" >&2; exit 125; }",
                     "echo '127.0.0.1 fd-proxy' >> /etc/hosts || fail 'no hosts entry'"]
        for alias in spec.links.keys.sorted() {
            lines.append("mkdir -p \"$(dirname \(quoted(alias)))\" && ln -sfn \(quoted(spec.links[alias]!)) \(quoted(alias)) || fail 'could not link a path'")
        }
        if let proxy = spec.proxy {
            lines += ["mkdir -p /run/fd-tls /tmp/fd-nginx && chmod 0700 /run/fd-tls /tmp/fd-nginx"]
            var listen = "listen 127.0.0.1:8080;"
            if proxy.tls {
                lines += ["printf '%s' \"$FD_TLS_CERT\" > /run/fd-tls/tls.pem && printf '%s' \"$FD_TLS_KEY\" > /run/fd-tls/tls.key && chmod 0600 /run/fd-tls/tls.key || fail 'no certificate'",
                          "{ cat /etc/ssl/certs/ca-certificates.crt; printf '%s' \"$FD_TLS_CA\"; } > /tmp/fd-ca-bundle.pem && chmod 0644 /tmp/fd-ca-bundle.pem || fail 'no CA bundle'"]
                listen += " listen 127.0.0.1:8443 ssl; ssl_certificate /run/fd-tls/tls.pem; ssl_certificate_key /run/fd-tls/tls.key;"
            }
            lines += ["cat > /tmp/fd-nginx/nginx.conf <<'CONF'",
                      "worker_processes 1; pid /tmp/fd-nginx/nginx.pid; error_log stderr crit;",
                      "events {}",
                      "http {",
                      "  access_log off; server_tokens off; client_max_body_size 64m;",
                      "  client_body_temp_path /tmp/fd-nginx/cb; proxy_temp_path /tmp/fd-nginx/pt; fastcgi_temp_path /tmp/fd-nginx/f; uwsgi_temp_path /tmp/fd-nginx/u; scgi_temp_path /tmp/fd-nginx/s;",
                      "  map $http_upgrade $fd_connection { default upgrade; \"\" close; }",
                      "  server {",
                      "    \(listen)",
                      "    location / {",
                      "      proxy_pass http://unix:/run/fd-proxy.sock;",
                      "      proxy_http_version 1.1; proxy_set_header Upgrade $http_upgrade; proxy_set_header Connection $fd_connection;",
                      "      proxy_buffering off; proxy_request_buffering off; proxy_read_timeout 3600s; proxy_send_timeout 3600s;",
                      "    }",
                      "  }",
                      "}",
                      "CONF",
                      "/usr/sbin/nginx -c /tmp/fd-nginx/nginx.conf || fail 'the forwarder did not start'"]
        }
        lines.append("as_agent() { setpriv --reuid=agent --regid=agent --init-groups --inh-caps=-all --bounding-set=-all --no-new-privs -- \"$@\"; }")
        lines.append("as_agent cp -R --no-dereference --no-preserve=ownership \(quoted(spec.seed))/. /home/agent/ || fail 'could not seed the home'")
        return lines.joined(separator: "\n") + "\n"
    }

    /// After the CLI: its sessions out to `/run/fd-out`, as the agent (F's `fd-agent-init`).
    public static func sessionsOut(_ spec: AgentVMTurnSpec) -> String {
        """
        IFS=: read -ra roots <<< "$FD_SESSION_PATHS"
        for root in "${roots[@]}"; do
          [[ -n "$root" && "$root" != *..* && -e "$HOME/$root" && ! -L "$HOME/$root" ]] || continue
          mkdir -p "\(spec.out)/$(dirname "$root")" && cp -R --no-dereference "$HOME/$root" "\(spec.out)/$(dirname "$root")/" || true
        done
        """
    }

    // MARK: - The sweep

    /// A VM's id and every file named after it: `fdvm-<owner pid>-<8 hex>`.
    public static func vmID(pid: Int32 = getpid()) -> String {
        "fdvm-\(pid)-" + UUID().uuidString.prefix(8).lowercased()
    }

    /// The pid in an `fdvm-<pid>-…` name.
    static func owner(_ name: String) -> Int32? {
        let parts = name.split(separator: "-")
        guard parts.count >= 3, parts[0] == "fdvm" else { return nil }
        return Int32(parts[1])
    }

    @Sendable public static func processAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    /// Removes what a VM whose owner is gone left behind: its turn disk (`turns/fdvm-…ext4`),
    /// its container folder (`store/containers/fdvm-…`) and its proxy socket
    /// (`<temp>/fdvm-….sock`); then F's stale turn folders. Nothing that isn't named `fdvm-`.
    public static func sweep(root: URL, tempRoot: URL, alive: (Int32) -> Bool = processAlive) {
        let places: [(URL, String)] = [(root.appendingPathComponent("turns"), ".ext4"),
                                        (root.appendingPathComponent("store/containers"), ""),
                                        (URL(fileURLWithPath: AgentSandbox.real(tempRoot.path)), ".sock")]
        for (folder, suffix) in places {
            let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            for name in SafeFiles.entries(fd) where name.hasSuffix(suffix) {
                guard let pid = owner(suffix.isEmpty ? name : String(name.dropLast(suffix.count))), !alive(pid) else { continue }
                log.info("removing what a stopped agent VM left: \(name, privacy: .public)")
                AgentTurnLog.note("sweep: removing \(name), left by agent VM owner \(pid), which is not running")
                SafeFiles.removeTree(folder.appendingPathComponent(name))
            }
        }
        AgentContainer.removeStaleTurnFolders(in: tempRoot)
    }

    /// `sweep` once, in the background, when Flight Deck starts.
    public static func sweepAtStartup(_ vm: AgentMicroVM = .system) {
        DispatchQueue.global(qos: .utility).async { sweep(root: vm.root, tempRoot: FileManager.default.temporaryDirectory) }
    }
}
