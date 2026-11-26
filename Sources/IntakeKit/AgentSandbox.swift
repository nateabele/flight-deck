import Darwin
import Foundation
import os
import SQLite3

/// What a headless planning agent may touch (planning v2 wave 2, stream C). `readable` folders
/// are open to every process the agent starts; `writable` folders too, for reading and writing.
/// `network` stays on for every agent, which must reach its API; `false` exists for the
/// stand-in tests' control run.
public struct AgentSandboxPolicy: Sendable, Equatable {
    public var readable: [URL]
    /// Single files readable beside `readable`: granted by their exact path, not their folder.
    public var readableFiles: [URL]
    public var writable: [URL]
    public var network: Bool
    /// The session the turn resumes (final review W-2): the only one a container's fresh home is
    /// seeded with. Nil starts a new one.
    public var resumeSessionID: String?
    /// The folders among `readable` that a person named in a request (`Intake.namedPaths`), as
    /// against the folders Flight Deck grants a seat for its own work (the project, the intake's
    /// triage and round folders, which live in Flight Deck's own data). Only these are judged by
    /// the deny list (`NamedPaths.denial`): every `readableFiles` entry is named too.
    public var namedFolders: [URL]

    public init(readable: [URL], writable: [URL] = [], network: Bool = true, resumeSessionID: String? = nil,
                readableFiles: [URL] = [], namedFolders: [URL] = []) {
        self.readable = readable; self.readableFiles = readableFiles; self.writable = writable; self.network = network; self.resumeSessionID = resumeSessionID
        self.namedFolders = namedFolders
    }

    /// What a runtime may grant of `readable`: Flight Deck's own folders as given, and a named
    /// folder only when the deny list lets it through. The deny list covers Flight Deck's own
    /// data, so judging the seat's own intake folders by it would take away the files the seat
    /// was started to read (its `schema.json`, `graph.json`, the plan).
    public func grantedReadable(home: String = NSHomeDirectory()) -> [URL] {
        let named = Set(namedFolders.map { $0.standardizedFileURL.path })
        return readable.filter { !named.contains($0.standardizedFileURL.path) || NamedPaths.denial(of: $0.path, home: home) == nil }
    }

    /// What a runtime may grant of `readableFiles`, all of which a person named.
    public func grantedReadableFiles(home: String = NSHomeDirectory()) -> [URL] {
        NamedPaths.grantable(urls: readableFiles, home: home)
    }

    /// Every path a person named, as a runtime is handed it: the ones `AgentContainer.mounts`
    /// refuses outright when the deny list covers them.
    public var namedPaths: [URL] { namedFolders + readableFiles }

    /// A headless request's policy: its working directory and `readableDirs` readable; the
    /// integrator's work dir and the caller's `writable` folders writable.
    public init(_ request: HeadlessRequest) {
        var writable = request.writable
        if case .writeInWork(let dir) = request.access { writable.append(dir) }
        // A visual job's draft (spec §5): the one folder its thread turn writes.
        if case .threadWrite(let dir) = request.access { writable.append(dir) }
        // The folder of the seat's own `schema.json`: codex reads `--output-schema` from that path,
        // and a round seat's schema sits in its `runs/<name>/`, which no `readableDirs` lists. The
        // VM and Docker see only what is shared, so without it the file is missing inside
        // (intake 8FCFB300, 2026-11-25). Flight Deck's own folder, read-only, like the triage one.
        let schemaFolder = request.schemaFile.deletingLastPathComponent()
        var readable = [request.cwd] + request.readableDirs
        if !readable.contains(where: { $0.standardizedFileURL.path == schemaFolder.standardizedFileURL.path }) {
            readable.append(schemaFolder)
        }
        self.init(readable: readable, writable: writable, resumeSessionID: request.resumeSessionID,
                  readableFiles: request.readableFiles, namedFolders: request.namedFolders)
    }
}

public enum AgentSandboxError: Error, Equatable, Sendable, CustomStringConvertible {
    /// `sandbox-exec` is not at its path. The same rule as a provider generator (K-R3): the
    /// agent is refused, never run unconfined.
    case sandboxUnavailable(String)
    /// The CLI is not on the PATH the agent would run with.
    case executableNotFound(String)
    /// The private scratch folder could not be made.
    case scratchFailed(String)
    /// The agent's own file tools read its login, and its CLI has no setting that stops them
    /// (re-review C-2: agy). It is refused until it has one.
    case toolsReachLogin(AgentID)
    /// The agent runtime this Mac has can't run the agent (streams F and H): the micro-VM or an
    /// installed Docker is not ready. The sandbox is no fallback there (re-review 3 N-2b).
    case containerUnavailable(String)
    /// Stream I: an opencode turn's local model can't be reached through Flight Deck's proxy (no
    /// such provider, not on loopback, or not answering). Refused with why, never a fallback.
    case localModelUnavailable(String)

    public var description: String {
        switch self {
        case .sandboxUnavailable(let path): "\(path) is missing, and a planning agent never runs unconfined"
        case .executableNotFound(let name): "\(name) is not on the PATH"
        case .scratchFailed(let why): "could not make the agent's scratch folder: \(why)"
        case .toolsReachLogin(let agent):
            "\(agent.displayName) can't be a planning agent yet: its file tools can read the folder that holds its "
                + "login, so a turn steered by repo content could hand that login to its own shell. Its CLI has no "
                + "setting that stops this, so Flight Deck refuses it (it reads its own login)"
        case .containerUnavailable(let why): why
        case .localModelUnavailable(let why): "OpenCode's local model can't be used: \(why)"
        }
    }

    /// What the person should do about it, for a seat's or turn's diagnosis.
    public func action(for executable: String) -> String {
        switch self {
        case .toolsReachLogin: "Pick another agent for this slot."
        case .localModelUnavailable: "Start the local model (Ollama, and any proxy in front of it), or give its provider an http://localhost base URL in your opencode config, then retry."
        case .containerUnavailable: "Planning agents run only in Flight Deck's agent VM (macOS 26 and later) or a Docker or OrbStack container. Wait for the download or the image build, or start Docker or OrbStack, then retry."
        default: "Check that \(executable) is installed and /usr/bin/sandbox-exec exists, then retry."
        }
    }
}

/// Every path a profile names, by role. Each is a `-D` define (`AgentSandbox.parameters`), never
/// text in the profile.
public struct AgentSandboxPlan: Sendable, Equatable {
    public var homeDir: String
    public var userVarDir: String
    public var scratch: String
    /// Open to every process in the sandbox: the repo, the workspace, the CLI's install and the
    /// tools agents shell out to. Never the user's git config (`isolateGit`).
    public var readFolders: [String]
    public var readFiles: [String]
    public var writeFolders: [String]
    /// The folders above every granted path: `realpath` and `mkdir -p` stat each one. Metadata
    /// only, so their listings stay closed.
    public var ancestors: [String]
    /// The CLI's own executable first, then the helpers it runs to reach its login (claude's
    /// `/usr/bin/security`): only these may use the `agent…` paths below, and only the launch
    /// may start them (the CLI by `launcher`, each helper by the CLI).
    public var agentBinaries: [String]
    public var agentReadFolders: [String]
    public var agentReadFiles: [String]
    public var agentWriteFolders: [String]
    /// Single files the CLI alone may write (state databases and their sidecars, locks): its
    /// home's write set is an allow-list of folders and files (re-review N-4).
    public var agentWriteFiles: [String]
    /// Never writable, by anyone: files a later, unsandboxed run of the same CLI would execute
    /// (config that starts MCP servers, hooks, skills, its own install).
    public var protectedFolders: [String]
    public var protectedFiles: [String]
    public var network: Bool
    /// The `sandbox-exec` that starts the CLI: the one process allowed to exec it.
    public var launcher: String
    /// Stream I: the one loopback port the turn may reach, its own login proxy's (an opencode turn
    /// on a local model). Every other loopback port stays denied, the model's own included.
    public var loopbackPort: UInt16?
    /// The CLI edits files in-process, as itself (codex's patches), so it may write only its
    /// own folders: never the scratch or the writable folders, which its children read.
    public var cliWritesOwnFoldersOnly: Bool

    public init(homeDir: String = "/home", userVarDir: String = "/var/folders/x", scratch: String = "/scratch",
                readFolders: [String] = [], readFiles: [String] = [], writeFolders: [String] = [], ancestors: [String] = [],
                agentBinaries: [String] = [], agentReadFolders: [String] = [], agentReadFiles: [String] = [],
                agentWriteFolders: [String] = [], agentWriteFiles: [String] = [], protectedFolders: [String] = [], protectedFiles: [String] = [],
                network: Bool = true, launcher: String = AgentSandbox.defaultExecPath, cliWritesOwnFoldersOnly: Bool = false,
                loopbackPort: UInt16? = nil) {
        self.launcher = launcher; self.cliWritesOwnFoldersOnly = cliWritesOwnFoldersOnly; self.loopbackPort = loopbackPort
        self.homeDir = homeDir; self.userVarDir = userVarDir; self.scratch = scratch
        self.readFolders = readFolders; self.readFiles = readFiles; self.writeFolders = writeFolders
        self.ancestors = ancestors; self.agentBinaries = agentBinaries; self.agentReadFolders = agentReadFolders
        self.agentReadFiles = agentReadFiles; self.agentWriteFolders = agentWriteFolders; self.agentWriteFiles = agentWriteFiles
        self.protectedFolders = protectedFolders; self.protectedFiles = protectedFiles; self.network = network
    }
}

/// A command ready to spawn inside the sandbox. `cleanup` removes the scratch folder; call it
/// once the process has exited.
public struct AgentLaunch: Sendable {
    public let executable: String
    public let arguments: [String]
    public let environment: [String: String]
    /// The private temp folder (`TMPDIR` and friends); nil for a disabled sandbox.
    public let scratch: URL?
    /// The login families the environment allow-list withheld (re-review N-5), by variable
    /// name, never by value: what a failed sign-in's diagnosis names.
    public var withheldLogins: [String] = []
    /// Where it runs: a container when a runtime works, else the sandbox (stream F).
    public var confinement: AgentConfinement = .sandbox
    /// Why a turn that could have run in a container did not (no runtime, the image still
    /// building, a login that can't be handed over); nil otherwise.
    public var confinementNote: String?
    /// The container's own cleanup: removes it if it is still there, and its login folder.
    var teardown: (@Sendable () -> Void)?

    public func cleanup() {
        teardown?()
        guard let scratch else { return }
        AgentSandbox.remove(scratch)
    }
}

/// Runs every headless planning agent — round seats, thread turns and triage — inside a
/// `sandbox-exec` profile (planning v2 wave 2, stream C). The threat: a turn that reads hostile
/// repo content, run by an agent with network access, could otherwise read any file the user can
/// and send it anywhere. The profile:
/// - **reads:** denied in the home folder, every folder under `/Users`, shared scratch
///   (`/private/tmp`, the per-user `/var/folders` area, `/private/var/tmp`), `/private/var/run`
///   and `/Volumes`, then allowed back in the repo, the workspace, the writable folders, the
///   CLI's install and the reading tools agents run (git reads no user or system config:
///   `isolateGit`); the CLI's own config, credentials and sessions are readable by the CLI
///   binary ALONE (`process-path`), and only the launch may start that binary (review C-2: no
///   child re-runs it, through a link, a hardlink or a copy, to carry the rights);
/// - **writes:** only the private scratch folder, the caller's writable folders, the pty and
///   null devices, and the CLI's own session/state folders (again for the CLI binary alone),
///   never the files that would run code in a later unsandboxed run (`protected…`);
/// - **network:** allowed, but no local unix socket except DNS's;
/// - **environment:** an allow-list (`allowListed`): no inherited socket, agent or token;
/// - **refused besides:** `lsopen` and `appleevent-send` (both start work outside the sandbox),
///   the pasteboard, and signals to processes outside it.
/// Measured on this Mac on 2026-11-03 — see `AgentRuntime` for each adapter's paths.
public struct AgentSandbox: Sendable {
    enum Mode: Sendable { case confined, disabled }

    public static let defaultExecPath = "/usr/bin/sandbox-exec"
    static let log = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "AgentSandbox")
    /// What every production launch uses.
    public static let system = AgentSandbox(container: .system, microVM: .system)
    /// Tests only: passes the command through unchanged, for a scripted `CommandRunner` that
    /// matches on the CLI's own argv. No production caller may use it.
    public static let disabled = AgentSandbox(mode: .disabled)

    let mode: Mode
    public let sandboxExecPath: String
    /// The account's home from the user database (`getpwuid`), never `$HOME`: grok's
    /// environment points `HOME` at the grok home, which would leave the real one readable.
    public let userHome: URL
    /// Where each run's scratch folder is made (`$TMPDIR` by default).
    public let tempRoot: URL
    /// Agents refused outright (`toolsReachLogin`): agy, whose own file tools read its login
    /// in `~/.gemini` (measured 2026-11-04) with no setting to confine them. Only a probe or a
    /// test that checks the profile itself passes `[]`; no production caller may.
    public let refusedAgents: Set<AgentID>
    public static let unconfinableAgents: Set<AgentID> = [.gemini]
    /// Stream F: runs each agent in a container when Docker works (`confine`). Only `.system`
    /// and a test that runs real containers set it.
    public let container: AgentContainer?
    /// Stream H: runs each agent in a micro-VM on macOS 26 and later (`confine`). With neither
    /// runtime set, every agent runs in the sandbox (tests and probes only).
    public let microVM: AgentMicroVM?

    public init(sandboxExecPath: String = AgentSandbox.defaultExecPath, userHome: URL = AgentSandbox.accountHome,
                tempRoot: URL = FileManager.default.temporaryDirectory, refusedAgents: Set<AgentID> = AgentSandbox.unconfinableAgents,
                container: AgentContainer? = nil, microVM: AgentMicroVM? = nil) {
        self.init(mode: .confined, sandboxExecPath: sandboxExecPath, userHome: userHome, tempRoot: tempRoot, refusedAgents: refusedAgents,
                  container: container, microVM: microVM)
    }

    init(mode: Mode, sandboxExecPath: String = AgentSandbox.defaultExecPath, userHome: URL = AgentSandbox.accountHome,
         tempRoot: URL = FileManager.default.temporaryDirectory, refusedAgents: Set<AgentID> = AgentSandbox.unconfinableAgents,
         container: AgentContainer? = nil, microVM: AgentMicroVM? = nil) {
        self.mode = mode; self.sandboxExecPath = sandboxExecPath; self.userHome = userHome; self.tempRoot = tempRoot
        self.refusedAgents = refusedAgents; self.container = container; self.microVM = microVM
    }

    public static var accountHome: URL {
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// Streams F and H: `command` in the runtime `AgentRuntimeChoice` picks (the micro-VM on
    /// macOS 26 and later, else Docker or OrbStack), or refused with the reason when the runtime
    /// that is this Mac's fails. Only a Mac with neither installed runs the sandbox (F-R1). Each runtime gets the same scratch and task copy the sandbox makes. An agent the
    /// sandbox refuses (`refusedAgents`) runs only in a runtime, where its login is gone before
    /// its tools run.
    public func confine(_ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
                        environment: [String: String], cwd: URL,
                        policy: AgentSandboxPolicy) async throws(AgentSandboxError) -> AgentLaunch {
        guard mode == .confined, container != nil || microVM != nil else {
            return try wrap(command, environment: environment, cwd: cwd, policy: policy)
        }
        let container = self.container, microVM = self.microVM
        let choice = await withCheckedContinuation { (done: CheckedContinuation<AgentRuntimeChoice, Never>) in
            DispatchQueue.global().async {
                done.resume(returning: AgentRuntimeChoice.choose(vm: microVM?.availability(),
                                                                 docker: { container?.runtime.availability(path: environment["PATH"] ?? "") }))
            }
        }
        switch choice {
        case .refused(let why):
            throw .containerUnavailable(why)
        case .sandbox(let why):
            // Neither runtime is installed (F-R1): the sandbox, with why.
            Self.log.info("agent runs sandboxed: \(why, privacy: .public)")
            var launch = try wrap(command, environment: environment, cwd: cwd, policy: policy)
            launch.confinementNote = why
            return launch
        case .vm, .docker:
            break
        }
        let scratch = try makeScratch()
        var env = environment
        if case .copied(let beads) = Self.copyTaskDatabase(from: policy.readable.map { Self.real($0.path) }, into: scratch) {
            env["BEADS_DIR"] = beads
        } else {
            env["BEADS_DIR"] = nil
        }
        // A container turn's network and proxy are made here, seconds of blocking work: off the
        // cooperative pool.
        let home = userHome, temp = tempRoot, made = env
        let result = await withCheckedContinuation { (done: CheckedContinuation<Result<AgentLaunch, AgentContainerError>, Never>) in
            DispatchQueue.global().async {
                done.resume(returning: Result { () throws(AgentContainerError) in
                    switch choice {
                    case .vm(let ready):
                        AgentMicroVM.sweep(root: microVM!.root, tempRoot: temp)
                        return try microVM!.launch(command, environment: made, cwd: cwd, policy: policy, ready: ready,
                                                   scratch: scratch, userHome: home)
                    case .docker(let docker, let image):
                        container!.reapOrphans(docker: docker, tempRoot: temp)
                        return try container!.launch(command, environment: made, cwd: cwd, policy: policy, image: image, docker: docker,
                                                     scratch: scratch, userHome: home)
                    case .refused(let why), .sandbox(let why):
                        throw .unavailable(why)
                    }
                })
            }
        }
        switch result {
        case .success(var launch):
            launch.withheldLogins = Self.withheldLogins(environment)
            return launch
        case .failure(let error):
            Self.remove(scratch)
            if case .localModelUnavailable(let why) = error { throw .localModelUnavailable(why) }
            throw .containerUnavailable(error.description)
        }
    }

    /// `command` as `HeadlessCommand.build` made it, `environment` as `HeadlessCommand.environment`
    /// made it (so `CLAUDE_CONFIG_DIR`, `CODEX_HOME` and the rest name the account's home).
    public func wrap(_ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
                     environment: [String: String], cwd: URL,
                     policy: AgentSandboxPolicy) throws(AgentSandboxError) -> AgentLaunch {
        guard mode == .confined else {
            return AgentLaunch(executable: command.executable, arguments: command.arguments, environment: environment,
                               scratch: nil)
        }
        guard FileManager.default.isExecutableFile(atPath: sandboxExecPath) else {
            throw .sandboxUnavailable(sandboxExecPath)
        }
        guard let invoked = Self.which(command.executable, path: environment["PATH"] ?? "") else {
            throw .executableNotFound(command.executable)
        }
        let agent = AgentID.allCases.first { AgentProfiles.profile(for: $0).binaryName == command.executable }
        if let agent, refusedAgents.contains(agent) { throw .toolsReachLogin(agent) }
        let home = Self.real(userHome.path)
        // Stream I: an opencode turn on a local model reaches it through its own proxy, on one port.
        let local = agent == .opencode && policy.network ? try Self.localModelProxy(command.arguments, environment: environment, home: home) : nil
        var launched = false
        defer { if !launched { local?.proxy.stop() } } // a refusal below leaves no proxy listening
        let scratch = try makeScratch()
        let runtime = AgentRuntime.paths(agent: agent, invoked: invoked, environment: environment, home: home,
                                         pathDirectories: Self.pathDirectories(environment["PATH"] ?? ""),
                                         cwd: Self.real(cwd.path))
        for folder in runtime.prepare { try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true) }

        var readFolders = policy.grantedReadable().map { Self.real($0.path) } + runtime.readFolders
        readFolders += readFolders.compactMap(Self.commonGitFolder)
        let writeFolders = policy.writable.map { Self.real($0.path) }
        let readFiles = runtime.readFiles + policy.grantedReadableFiles().map { Self.real($0.path) }
        let granted = [scratch.path] + readFolders + readFiles + writeFolders + runtime.agentReadFolders
            + runtime.agentReadFiles + runtime.agentWriteFolders + runtime.agentWriteFiles
        let plan = AgentSandboxPlan(homeDir: home, userVarDir: Self.userVarFolder(), scratch: scratch.path,
                                    readFolders: Self.unique(readFolders), readFiles: Self.unique(readFiles),
                                    writeFolders: Self.unique(writeFolders), ancestors: Self.ancestors(of: granted),
                                    agentBinaries: runtime.binaries, agentReadFolders: runtime.agentReadFolders,
                                    agentReadFiles: runtime.agentReadFiles, agentWriteFolders: runtime.agentWriteFolders,
                                    agentWriteFiles: runtime.agentWriteFiles,
                                    protectedFolders: runtime.protectedFolders, protectedFiles: runtime.protectedFiles,
                                    network: policy.network, launcher: Self.real(sandboxExecPath),
                                    cliWritesOwnFoldersOnly: runtime.cliWritesOwnFoldersOnly, loopbackPort: local?.port)

        var env = Self.allowListed(environment)
        if let local { env["OPENCODE_CONFIG_CONTENT"] = local.config }
        // Every temp variable a CLI or its tools honour: claude puts its own under
        // `CLAUDE_CODE_TMPDIR` (else a hard-coded `/tmp/claude-<uid>`, which the profile denies),
        // and xcrun's shims (`/usr/bin/git`) cache their lookups in `xcrun_db`, defaulting to the
        // per-user temp folder rather than `$TMPDIR` — measured: every `git` call printed "couldn't
        // create cache file" and took 1.1 s, against 0.01 s warm in the scratch.
        for key in ["TMPDIR", "TMP", "TEMP", "CLAUDE_CODE_TMPDIR"] { env[key] = scratch.path }
        env["xcrun_db"] = scratch.appendingPathComponent("xcrun_db").path
        try Self.isolateGit(&env, scratch: scratch, folders: Self.unique((policy.readable + policy.writable).map { Self.real($0.path) }))
        switch Self.copyTaskDatabase(from: policy.readable.map { Self.real($0.path) }, into: scratch) {
        case .copied(let beads):
            env["BEADS_DIR"] = beads
            env["BEADS_DB"] = beads + "/beads.db"
        case .refused(let why):
            Self.log.error("no task copy for this agent: \(why, privacy: .public)")
        case .none:
            break
        }
        let arguments = Self.parameters(plan).flatMap { ["-D", $0] } + ["-p", Self.profile(plan), invoked]
            + Self.yieldingNestedSandboxes(agent, command.arguments)
        var launch = AgentLaunch(executable: sandboxExecPath, arguments: arguments, environment: env, scratch: scratch)
        launch.withheldLogins = Self.withheldLogins(environment)
        if let proxy = local?.proxy { launch.teardown = { proxy.stop() } }
        launched = true
        return launch
    }

    /// Stream I, sandboxed: when the turn's model belongs to a provider whose base URL is on this
    /// Mac's loopback, Flight Deck's login proxy for it (chat and models paths, no credential) on
    /// one ephemeral loopback port, and the opencode config that points the provider there. Nil
    /// for OpenCode's own models; a turn that names none, with no default in the config, is refused. Any other model whose provider
    /// can't be used locally is refused with the reason, never run direct (review I, L-1, the
    /// coordinator's ruling), as is a local model that is down, naming its URL.
    static func localModelProxy(_ arguments: [String], environment: [String: String], home: String) throws(AgentSandboxError)
        -> (proxy: AgentLoginProxy, port: UInt16, config: String)? {
        let named = AgentLogin.model(arguments)
        let chosen = named ?? AgentLocalModel.userConfig(environment: environment, userHome: home).merged["model"] as? String
        // Re-review I, the L-1 gap: no model at all is refused below too, with why.
        if let chosen, chosen.hasPrefix("opencode/") { return nil }
        let found: AgentLocalModel.Provider?
        do { found = try AgentLocalModel.provider(model: named, environment: environment, userHome: home) } catch {
            if case .localModelUnavailable(let why) = error { throw .localModelUnavailable(why) }
            throw .localModelUnavailable(error.description)
        }
        guard let provider = found else { return nil }
        let upstream = provider.upstream
        guard upstream.answers() else {
            throw .localModelUnavailable("the local model at \(upstream.url) (opencode's \"\(provider.name)\" provider) is not answering: start it, then try again")
        }
        let proxy: AgentLoginProxy
        let port: UInt16
        do {
            proxy = AgentLoginProxy(loopbackRules: try AgentProxyRules(AgentProxyPlan(upstream: upstream.host, token: nil,
                                                                                      allowedPaths: upstream.allowedPaths, local: upstream)))
            port = try proxy.startLoopback()
        } catch {
            throw .localModelUnavailable("Flight Deck's proxy for the local model at \(upstream.url) did not start: \(error)")
        }
        var config = environment["OPENCODE_CONFIG_CONTENT"].flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [String: Any] ?? [:]
        var providers = config["provider"] as? [String: Any] ?? [:]
        var block = providers[provider.name] as? [String: Any] ?? [:]
        var options = block["options"] as? [String: Any] ?? [:]
        options["baseURL"] = "http://127.0.0.1:\(port)" + upstream.basePath
        block["options"] = options; providers[provider.name] = block; config["provider"] = providers
        let json = (try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return (proxy, port, String(decoding: json, as: UTF8.self))
    }

    // MARK: - The profile

    /// The SBPL text for `plan`. Paths are `-D` parameters, never spliced in. In SBPL the later
    /// matching rule wins, so every deny is followed by the allows that narrow it, and the
    /// protecting denies come last. `/dev/dtracehelper` is writable because every Bun and Node
    /// CLI opens it at start; `/dev/ptmx` and the `ttys` devices because agy runs its shell
    /// commands in a pty (measured: "failed to create PTY: operation not permitted").
    public static func profile(_ plan: AgentSandboxPlan) -> String {
        func params(_ name: String, _ count: Int, _ kind: String) -> String {
            (0..<count).map { " (\(kind) (param \"\(name)_\($0)\"))" }.joined()
        }
        let binaries = "(require-any" + params("AGENT_BIN", plan.agentBinaries.count, "process-path") + ")"
        var lines = ["(version 1)", "(allow default)"]
        if plan.network {
            // Review C-3: no local unix socket (the user's ssh-agent, docker, Flight Deck's
            // control socket) but the one DNS resolves through (measured: without it `curl`
            // cannot resolve a host).
            lines += ["(deny network-outbound (remote unix-socket))",
                      "(allow network-outbound (remote unix-socket (path-literal \"/private/var/run/mDNSResponder\")))",
                      // Re-review N-2: no local server either (an unauthenticated `opencode
                      // serve`, a forwarded debugger). `ip4 localhost` covers 127.0.0.1 and the
                      // Mac's own IPv4 addresses (measured). Round 3: an IPv4-mapped IPv6
                      // address (`[::ffff:127.0.0.1]`, `[::ffff:<LAN>]`) passed the old
                      // `(remote ip "localhost:*")`, and adding any `ip6` rule beside an `ip`
                      // one reopened 127.0.0.1, so loopback is denied as `ip4` and IPv6 egress
                      // is denied outright (measured: every CLI still answers over IPv4).
                      // Not covered (re-review 3, N-2b): a container runtime's bridge (OrbStack's
                      // 192.168.215.0/24, a published mongo on 192.168.215.2:27017) is a
                      // private subnet SBPL cannot name. So this profile runs only on a Mac with
                      // no container runtime installed, where no such bridge exists; a Mac with
                      // one runs agents in a container or refuses them (`confine`).
                      "(deny network-outbound (remote ip4 \"localhost:*\"))",
                      "(deny network-outbound (remote ip6 \"*:*\"))"]
            // Stream I: the turn's own login proxy, on the one port it listens on (a number, never text).
            if let port = plan.loopbackPort { lines.append("(allow network-outbound (remote ip4 \"localhost:\(port)\"))") }
        } else {
            lines.append("(deny network*)")
        }
        lines += [
            "(deny file-write*)",
            "(allow file-write* (literal \"/dev/null\") (literal \"/dev/tty\") (literal \"/dev/ptmx\")"
                + " (literal \"/dev/dtracehelper\") (regex #\"^/dev/ttys[0-9]+$\") (subpath (param \"SCRATCH\"))"
                + params("WRITE", plan.writeFolders.count, "subpath") + ")",
            "(deny file-read* (subpath (param \"HOME_DIR\")))",
            // Shared scratch, every home folder (other users' and `/Users/Shared`), the run
            // folder (the ssh-agent's launchd folder, `docker.sock`) and mounted volumes (C-6).
            "(deny file-read* (subpath (param \"USER_VAR_DIR\")) (subpath \"/private/tmp\") (subpath \"/private/var/tmp\")"
                + " (subpath \"/Users\") (subpath \"/private/var/run\") (subpath \"/Volumes\"))",
            "(allow file-read* (subpath (param \"SCRATCH\"))" + params("READ", plan.readFolders.count, "subpath")
                + params("FILE", plan.readFiles.count, "literal") + params("WRITE", plan.writeFolders.count, "subpath") + ")",
        ]
        if !plan.ancestors.isEmpty {
            lines.append("(allow file-read-metadata" + params("ANCESTOR", plan.ancestors.count, "literal") + ")")
        }
        if !plan.agentBinaries.isEmpty {
            let reads = params("AGENT_READ", plan.agentReadFolders.count, "subpath")
                + params("AGENT_FILE", plan.agentReadFiles.count, "literal")
                + params("AGENT_WRITE", plan.agentWriteFolders.count, "subpath")
                + params("AGENT_WRITE_FILE", plan.agentWriteFiles.count, "literal")
            if !reads.isEmpty { lines.append("(allow file-read* (require-all (require-any\(reads)) \(binaries)))") }
            if !plan.agentWriteFolders.isEmpty || !plan.agentWriteFiles.isEmpty {
                lines.append("(allow file-write* (require-all (require-any"
                             + params("AGENT_WRITE", plan.agentWriteFolders.count, "subpath")
                             + params("AGENT_WRITE_FILE", plan.agentWriteFiles.count, "literal") + ") \(binaries)))")
            }
            // Review C-2: the rights above follow the binary's path, so no process the agent
            // starts may run that path again (a re-exec, a link to it, or a CLI mode that moves
            // files would otherwise carry the rights). The CLI is started by the launcher alone
            // and each helper by the CLI alone. A copy runs under its own path, with no rights,
            // and the sandbox refuses a hardlink to a guarded binary (both measured).
            lines.append("(deny process-exec" + params("AGENT_BIN", plan.agentBinaries.count, "literal") + ")")
            lines.append("(allow process-exec (require-all (literal (param \"AGENT_BIN_0\")) (process-path (param \"LAUNCHER\"))))")
            for i in plan.agentBinaries.indices.dropFirst() {
                lines.append("(allow process-exec (require-all (literal (param \"AGENT_BIN_\(i)\")) (process-path (param \"AGENT_BIN_0\"))))")
            }
            if plan.cliWritesOwnFoldersOnly { lines.append(cliKeepsToItsOwnFoldersRule(writeFolders: plan.writeFolders.count)) }
        }
        if !plan.protectedFolders.isEmpty || !plan.protectedFiles.isEmpty {
            lines.append("(deny file-write*" + params("PROTECTED", plan.protectedFolders.count, "subpath")
                         + params("PROTECTED_FILE", plan.protectedFiles.count, "literal") + ")")
        }
        lines += ["(deny lsopen)", "(deny appleevent-send)",
                  "(deny mach-lookup (global-name \"com.apple.pasteboard.1\"))",
                  "(deny signal)", "(allow signal (target same-sandbox))"]
        return lines.joined(separator: "\n") + "\n"
    }

    /// `cliWritesOwnFoldersOnly`'s rule: the CLI itself may not write the folders its children
    /// read (the scratch and the writable folders). Its children still may, so a file the
    /// agent must produce is written by a process with no rights to the CLI's login.
    public static func cliKeepsToItsOwnFoldersRule(writeFolders: Int) -> String {
        "(deny file-write* (require-all (process-path (param \"AGENT_BIN_0\")) (require-any (subpath (param \"SCRATCH\"))"
            + (0..<writeFolders).map { " (subpath (param \"WRITE_\($0)\"))" }.joined() + ")))"
    }

    /// The `KEY=value` defines `profile(plan)` reads, in the order `sandbox-exec -D` takes them.
    public static func parameters(_ plan: AgentSandboxPlan) -> [String] {
        func numbered(_ name: String, _ values: [String]) -> [String] {
            values.enumerated().map { "\(name)_\($0.offset)=\($0.element)" }
        }
        return ["HOME_DIR=\(plan.homeDir)", "USER_VAR_DIR=\(plan.userVarDir)", "SCRATCH=\(plan.scratch)", "LAUNCHER=\(plan.launcher)"]
            + numbered("READ", plan.readFolders) + numbered("FILE", plan.readFiles) + numbered("WRITE", plan.writeFolders)
            + numbered("ANCESTOR", plan.ancestors) + numbered("AGENT_BIN", plan.agentBinaries)
            + numbered("AGENT_READ", plan.agentReadFolders) + numbered("AGENT_FILE", plan.agentReadFiles)
            + numbered("AGENT_WRITE", plan.agentWriteFolders) + numbered("AGENT_WRITE_FILE", plan.agentWriteFiles)
            + numbered("PROTECTED", plan.protectedFolders)
            + numbered("PROTECTED_FILE", plan.protectedFiles)
    }

    /// A seatbelt cannot be applied inside another (`forbidden-sandbox-reinit`, measured: every
    /// shell command a `-s read-only` codex ran inside this profile failed with
    /// `sandbox_apply: Operation not permitted`). So the CLI's own sandbox gives way to this one,
    /// which already denies every write outside the writable folders: codex's sandbox mode
    /// becomes `danger-full-access` (its read-only and work-dir-only write limits are this
    /// profile's), and agy's write mode loses `--sandbox`.
    static func yieldingNestedSandboxes(_ agent: AgentID?, _ arguments: [String]) -> [String] {
        switch agent {
        case .codex:
            return arguments.enumerated().map { i, arg in
                if i > 0, arguments[i - 1] == "-s", arg == "read-only" || arg == "workspace-write" { return "danger-full-access" }
                if arg == "sandbox_mode=\"read-only\"" { return "sandbox_mode=\"danger-full-access\"" }
                return arg
            }
        case .gemini:
            return arguments.filter { $0 != "--sandbox" }
        default:
            return arguments
        }
    }

    // MARK: - Paths

    static func which(_ name: String, path: String) -> String? {
        if name.contains("/") { return FileManager.default.isExecutableFile(atPath: name) ? name : nil }
        for dir in path.split(separator: ":") where !dir.isEmpty {
            let candidate = (String(dir) as NSString).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    static func pathDirectories(_ path: String) -> Set<String> {
        Set(path.split(separator: ":").filter { !$0.isEmpty }.map { real(String($0)) })
    }

    /// `realpath(3)`, not `resolvingSymlinksInPath`, which strips `/private` back off; the
    /// sandbox matches resolved paths. A path that does not exist yet stays as given.
    static func real(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return (path as NSString).standardizingPath }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Every link met on the way from `path` to its target, in order, each as a path whose
    /// parent is already resolved — `execvp` reads each one, so each must be readable. codex
    /// installs as two (`~/.local/bin/codex` → `…/standalone/current/bin/codex`, `current` →
    /// `releases/<v>`); with only the first allowed, `execvp` was refused (measured).
    static func links(on path: String) -> [String] {
        var found: [String] = []
        var pending = lexical(path)
        for _ in 0..<32 {
            var current = ""
            var hop: (link: String, rest: [String])?
            let parts = pending.split(separator: "/").map(String.init)
            for (i, part) in parts.enumerated() {
                current += "/" + part
                var info = stat()
                guard lstat(current, &info) == 0 else { return found }
                if (info.st_mode & S_IFMT) == S_IFLNK { hop = (current, Array(parts[(i + 1)...])); break }
            }
            guard let hop, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: hop.link) else { return found }
            // The link's own parent, resolved, so the path matches what the sandbox checks.
            let parent = real((hop.link as NSString).deletingLastPathComponent)
            found.append((parent as NSString).appendingPathComponent((hop.link as NSString).lastPathComponent))
            let base = target.hasPrefix("/") ? target : (parent as NSString).appendingPathComponent(target)
            pending = lexical(([base] + hop.rest).joined(separator: "/"))
        }
        return found
    }

    /// `.` and `..` folded away, nothing else: `standardizingPath` also strips `/private`,
    /// which turns `/private/tmp` back into the `/tmp` link and loops.
    static func lexical(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/") where part != "." {
            if part == ".." { _ = parts.popLast() } else { parts.append(part) }
        }
        return "/" + parts.joined(separator: "/")
    }

    /// Review C-3: the variables an agent keeps. Everything else the runner inherited (the
    /// ssh and gpg agents' sockets, Flight Deck's control socket, the human's tokens) is
    /// dropped. The prefixes are the CLIs' own settings (`ANTHROPIC_`/`CLAUDE_` include the
    /// claude settings `env` block `ClaudeUserEnv` re-applies; `CODEX_`, `GROK_`, `OPENCODE_`
    /// the profiles' homes and isolation). Inherited `GIT_` variables go too: `isolateGit` sets
    /// the ones git gets.
    static let allowedVariables: Set<String> = [
        "PATH", "HOME", "USER", "LOGNAME", "SHELL", "TERM", "COLORTERM", "NO_COLOR", "FORCE_COLOR", "LANG", "TZ",
        "TMPDIR", "TMP", "TEMP", "__CF_USER_TEXT_ENCODING", "DEVELOPER_DIR",
        "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "no_proxy", "all_proxy",
        "SSL_CERT_FILE", "SSL_CERT_DIR", "NODE_EXTRA_CA_CERTS", "DISABLE_AUTOUPDATER",
        ThreadTurnExecutor.callerVariable,
    ]
    static let allowedPrefixes = ["LC_", "XDG_", "ANTHROPIC_", "CLAUDE_", "CODEX_", "GROK_", "OPENCODE_", "GEMINI_"]
    /// Dropped even under an allowed prefix: sockets, and secrets the CLI does not log in with
    /// (each measured CLI logs in from a file or the keychain).
    static let deniedPatterns = ["_SOCK", "_SOCKET", "TOKEN", "API_KEY", "SECRET", "PASSWORD"]

    /// The login families `environment` holds that `allowListed` drops, by name: an API key or
    /// auth token a CLI could log in with, Bedrock (`AWS_`), Vertex (`GOOGLE_APPLICATION_CREDENTIALS`,
    /// `CLOUD_ML_`, `CLAUDE_CODE_USE_VERTEX`). Values never appear.
    static func withheldLogins(_ environment: [String: String]) -> [String] {
        let kept = allowListed(environment)
        let dropped = environment.keys.filter { kept[$0] == nil }.sorted()
        let loginPrefixes = ["ANTHROPIC_", "CLAUDE_", "OPENAI_", "CODEX_", "XAI_", "GROK_", "GEMINI_", "GOOGLE_", "OPENCODE_"]
        var families = dropped.filter { key in
            (key.contains("API_KEY") || key.contains("AUTH_TOKEN")) && loginPrefixes.contains { key.hasPrefix($0) }
        }.map { "an API key (\($0))" }
        if dropped.contains(where: { $0.hasPrefix("AWS_") }) || environment["CLAUDE_CODE_USE_BEDROCK"] != nil {
            families.append("Bedrock (AWS_ variables)")
        }
        if dropped.contains(where: { $0 == "GOOGLE_APPLICATION_CREDENTIALS" || $0.hasPrefix("CLOUD_ML_") })
            || environment["CLAUDE_CODE_USE_VERTEX"] != nil {
            families.append("Vertex (GOOGLE_APPLICATION_CREDENTIALS, CLOUD_ML_ variables)")
        }
        return families
    }

    static func allowListed(_ environment: [String: String]) -> [String: String] {
        environment.filter { key, _ in
            (allowedVariables.contains(key) || allowedPrefixes.contains { key.hasPrefix($0) })
                && !deniedPatterns.contains { key.uppercased().contains($0) }
        }
    }

    /// Review C-4: `br` takes lock files in `.beads` even for its read verbs, and the profile
    /// refuses writes in the repo, so the first readable folder that has a `.beads` is copied
    /// into the scratch as `.beads` (`br` refuses a `BEADS_DIR` with any other name, measured):
    /// the database snapshotted with `VACUUM INTO` from a read-only open, which takes no lock on
    /// the real one, and every other file copied. Flight Deck stays the only writer of the real
    /// `.beads`.
    ///
    /// Re-review N-1: this runs outside the sandbox on repo content, so it follows no link. The
    /// folder is opened component by component with `O_NOFOLLOW`; `.beads` must be a real
    /// folder holding only regular files, `taskCopyLimit` bytes at most; each file is opened
    /// `O_NOFOLLOW` and checked to be the inode it was listed as; the database is opened with
    /// `SQLITE_OPEN_NOFOLLOW`, and its and `.beads`' device and inode are checked before and
    /// after the snapshot. Anything else refuses the copy, with the reason, and leaves nothing.
    public static func copyTaskDatabase(from folders: [String], into scratch: URL) -> TaskDatabaseCopy {
        for folder in folders {
            guard let dirFD = openFolderNoFollow(folder) else { continue }
            defer { close(dirFD) }
            var beadsInfo = stat()
            guard fstatat(dirFD, ".beads", &beadsInfo, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            guard (beadsInfo.st_mode & S_IFMT) == S_IFDIR else { return .refused("\(folder)/.beads is a link or not a folder") }
            let beadsFD = openat(dirFD, ".beads", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard beadsFD >= 0 else { return .refused("\(folder)/.beads could not be opened without following a link") }
            defer { close(beadsFD) }
            let copy = scratch.appendingPathComponent(".beads").path
            let result = copyBeads(beadsFD, source: folder + "/.beads", to: copy)
            if case .refused = result { AgentSandbox.remove(URL(fileURLWithPath: copy, isDirectory: true)) }
            return result
        }
        return .none
    }

    /// `br`'s backup folder inside `.beads`, the one folder the task copy leaves behind.
    static let historyFolder = ".br_history"

    /// The most the task copy takes, every file in `.beads` together.
    public static let taskCopyLimit = 64 * 1024 * 1024
    /// The most files the task copy takes (re-review round 3, N-1a): a repo committing thousands
    /// of empty files in `.beads` would otherwise cost seconds and inodes on every launch.
    public static let taskCopyFileLimit = 2_000

    public enum TaskDatabaseCopy: Equatable, Sendable {
        /// No readable folder has a `.beads`.
        case none
        /// The copy's path.
        case copied(String)
        /// Why the agent gets no copy.
        case refused(String)
    }

    /// `path`, opened one component at a time, never through a link. Nil if any component is
    /// missing or a link.
    static func openFolderNoFollow(_ path: String) -> Int32? {
        var fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        for part in path.split(separator: "/") {
            let next = openat(fd, String(part), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(fd)
            guard next >= 0 else { return nil }
            fd = next
        }
        return fd
    }

    private static func copyBeads(_ beadsFD: Int32, source: String, to copy: String) -> TaskDatabaseCopy {
        // List, then check every entry before copying any.
        guard let listing = fdopendir(dup(beadsFD)) else { return .refused("\(source) could not be listed") }
        var entries: [(name: String, info: stat)] = []
        while let entry = readdir(listing) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self) }
            if name == "." || name == ".." { continue }
            var info = stat()
            guard fstatat(beadsFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { closedir(listing); return .refused("\(source)/\(name) vanished") }
            entries.append((name, info))
        }
        closedir(listing)
        // `br` keeps backups in `.br_history/`, a real folder in every workspace; reads never
        // need it, so it is left behind, unopened. As a link it is refused like any other.
        entries.removeAll { $0.name == historyFolder && ($0.info.st_mode & S_IFMT) == S_IFDIR }
        if let odd = entries.first(where: { ($0.info.st_mode & S_IFMT) != S_IFREG }) {
            return .refused("\(source)/\(odd.name) is a link or not a regular file")
        }
        let files = entries.filter { !$0.name.hasSuffix(".lock") }
        // Every entry counts, `.lock` files too: they are listed and checked even though not copied.
        guard entries.count <= taskCopyFileLimit else {
            return .refused("\(source) holds \(entries.count) files, more than \(taskCopyFileLimit)")
        }
        guard files.reduce(0, { $0 + Int($1.info.st_size) }) <= taskCopyLimit else {
            return .refused("\(source) holds more than \(taskCopyLimit / 1024 / 1024) MB")
        }
        guard mkdir(copy, 0o700) == 0 else { return .refused("the copy folder could not be made: errno \(errno)") }
        for file in files where !file.name.hasPrefix("beads.db") {
            guard copyRegularFile(beadsFD, file.name, expected: file.info, to: copy + "/" + file.name) else {
                return .refused("\(source)/\(file.name) changed or could not be copied")
            }
        }
        guard let database = files.first(where: { $0.name == "beads.db" }) else { return .copied(copy) }
        // SQLite opens by path, so the path must still name the inodes just checked, before and after.
        let dbPath = source + "/beads.db"
        func same() -> Bool {
            var folderNow = stat(), beadsNow = stat(), dbNow = stat()
            return fstat(beadsFD, &beadsNow) == 0 && lstat(source, &folderNow) == 0 && lstat(dbPath, &dbNow) == 0
                && folderNow.st_ino == beadsNow.st_ino && folderNow.st_dev == beadsNow.st_dev
                && dbNow.st_ino == database.info.st_ino && dbNow.st_dev == database.info.st_dev
                && (dbNow.st_mode & S_IFMT) == S_IFREG
        }
        guard same() else { return .refused("\(dbPath) changed before the snapshot") }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else {
            return .refused("\(dbPath) could not be opened read-only without following a link")
        }
        sqlite3_busy_timeout(db, 5000)
        let target = (copy + "/beads.db").replacingOccurrences(of: "'", with: "''")
        guard sqlite3_exec(db, "VACUUM INTO '\(target)'", nil, nil, nil) == SQLITE_OK else { return .refused("\(dbPath) could not be snapshotted") }
        guard same() else { return .refused("\(dbPath) changed during the snapshot") }
        return .copied(copy)
    }

    /// One regular file, opened `O_NOFOLLOW` relative to its folder and checked to be the inode
    /// it was listed as, written to a new file that must not exist.
    private static func copyRegularFile(_ folderFD: Int32, _ name: String, expected: stat, to target: String) -> Bool {
        let input = openat(folderFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { return false }
        defer { close(input) }
        var info = stat()
        guard fstat(input, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_ino == expected.st_ino,
              info.st_dev == expected.st_dev, info.st_size <= taskCopyLimit else { return false }
        let output = open(target, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { return false }
        defer { close(output) }
        var buffer = [UInt8](repeating: 0, count: 65536)
        var total = 0
        while true {
            let n = read(input, &buffer, buffer.count)
            if n == 0 { return true }
            guard n > 0 else { return false }
            total += n
            guard total <= taskCopyLimit, write(output, buffer, n) == n else { return false }
        }
    }

    /// Review C-1: the user's global and system git config define diff drivers, textconv,
    /// filters, credential helpers and `insteadOf` rewrites, and a repo's committed
    /// `.gitattributes` can name any of them, so an allowed `git show` would run a configured
    /// command on repo bytes. The agent's git reads neither: its global config is a file
    /// written here holding `safe.directory` alone (git otherwise stops on the home deny,
    /// "unable to access '~/.gitconfig'", measured), and these command-line-level overrides,
    /// which beat repo config too (measured on git 2.50.1), turn off the other settings that
    /// start a command.
    static let gitOverrides: [(String, String)] = [
        ("core.fsmonitor", "false"), ("core.hooksPath", "/dev/null"), ("core.attributesFile", "/dev/null"),
        ("core.excludesFile", "/dev/null"), ("core.pager", "cat"), ("diff.external", ""),
        // Re-review C-1: a repo can commit a bare repository (plain files), whose own config
        // git would honour when an agent runs it there; `explicit` refuses to open one by
        // discovery (measured: "cannot use bare repository", and the real repo still works).
        ("safe.bareRepository", "explicit"),
    ]

    static func isolateGit(_ env: inout [String: String], scratch: URL, folders: [String]) throws(AgentSandboxError) {
        func quoted(_ value: String) -> String {
            "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let config = scratch.appendingPathComponent("gitconfig")
        let text = "[safe]\n" + folders.map { "\tdirectory = \(quoted($0))\n" }.joined()
        do { try Data(text.utf8).write(to: config) } catch { throw .scratchFailed(error.localizedDescription) }
        for key in env.keys where key.hasPrefix("GIT_CONFIG_") { env.removeValue(forKey: key) }
        for key in ["GIT_EXTERNAL_DIFF", "GIT_PAGER", "GIT_ASKPASS", "GIT_SSH", "GIT_SSH_COMMAND", "GIT_EDITOR",
                    "GIT_ATTR_SOURCE"] {
            env.removeValue(forKey: key)
        }
        env["GIT_CONFIG_GLOBAL"] = config.path
        env["GIT_CONFIG_NOSYSTEM"] = "1"
        env["GIT_ATTR_NOSYSTEM"] = "1"
        env["GIT_CONFIG_COUNT"] = "\(gitOverrides.count)"
        for (i, (key, value)) in gitOverrides.enumerated() {
            env["GIT_CONFIG_KEY_\(i)"] = key
            env["GIT_CONFIG_VALUE_\(i)"] = value
        }
    }

    /// A linked worktree's `.git` is a file naming its folder inside the main checkout's
    /// `.git`; the objects live in that checkout's common folder, which must be readable for
    /// `git log` in the worktree to work.
    static func commonGitFolder(_ folder: String) -> String? {
        let dotGit = (folder as NSString).appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDirectory), !isDirectory.boolValue,
              let text = try? String(contentsOfFile: dotGit, encoding: .utf8),
              let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) else { return nil }
        var gitDir = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        if !gitDir.hasPrefix("/") { gitDir = (folder as NSString).appendingPathComponent(gitDir) }
        let commondir = (gitDir as NSString).appendingPathComponent("commondir")
        guard let relative = try? String(contentsOfFile: commondir, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !relative.isEmpty else { return real(gitDir) }
        return real(relative.hasPrefix("/") ? relative : (gitDir as NSString).appendingPathComponent(relative))
    }

    /// The per-user `/private/var/folders/<xx>/<yy>`: other runs' temp files (`T/`) and the
    /// user's caches (`C/`). From `confstr`, not `$TMPDIR`, which the caller's environment
    /// could have moved.
    static func userVarFolder() -> String {
        var temp = FileManager.default.temporaryDirectory.path
        let size = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        if size > 0 {
            var buffer = [CChar](repeating: 0, count: size)
            if confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, size) > 0 { temp = String(cString: buffer) }
        }
        return (real(temp) as NSString).deletingLastPathComponent
    }

    /// Every proper ancestor of `paths`, "/" included, once, in a stable order.
    static func ancestors(of paths: [String]) -> [String] {
        var seen = Set<String>(), result: [String] = []
        for path in paths {
            var current = (path as NSString).deletingLastPathComponent
            while true {
                if seen.insert(current).inserted { result.append(current) }
                if current == "/" || current.isEmpty { break }
                current = (current as NSString).deletingLastPathComponent
            }
        }
        return result
    }

    static func unique(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }

    /// `mkdtemp`: an unpredictable name made 0700 in one step, inside the resolved temp root.
    func makeScratch() throws(AgentSandboxError) -> URL {
        do { try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true) } catch {
            throw .scratchFailed(error.localizedDescription)
        }
        var template = Array((Self.real(tempRoot.path) as NSString).appendingPathComponent("fd-agent-XXXXXXXX").utf8CString)
        guard let made = template.withUnsafeMutableBufferPointer({ mkdtemp($0.baseAddress!) }) else {
            throw .scratchFailed("mkdtemp failed: errno \(errno)")
        }
        return URL(fileURLWithPath: String(cString: made), isDirectory: true)
    }

    /// An agent may leave a read-only folder behind, which `removeItem` cannot empty, so every
    /// folder is made writable first. The enumerator does not follow links.
    static func remove(_ folder: URL) {
        let fm = FileManager.default
        if let walker = fm.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) {
            for case let url as URL in walker {
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if values?.isDirectory == true, values?.isSymbolicLink != true { chmod(url.path, 0o700) }
            }
        }
        try? fm.removeItem(at: folder)
    }
}

/// Where each adapter's CLI keeps what it needs, measured on this Mac on 2026-11-03 with
/// `sandbox-exec` probes and the kernel's sandbox log (`log stream --predicate
/// 'sender=="Sandbox"'`) on claude 2.1.318, codex-cli 0.166.0, agy (gemini-3.8-flash-high),
/// grok 1.0.30 and opencode 1.18.34. `ARCHITECTURE.md` ("Agent confinement") has the table.
struct AgentRuntime: Equatable {
    var readFolders: [String] = []
    var readFiles: [String] = []
    var binaries: [String] = []
    var agentReadFolders: [String] = []
    var agentReadFiles: [String] = []
    var agentWriteFolders: [String] = []
    var agentWriteFiles: [String] = []
    var protectedFolders: [String] = []
    var protectedFiles: [String] = []
    /// Folders made before launch: the sandbox would refuse to create them.
    var prepare: [String] = []
    var cliWritesOwnFoldersOnly = false

    /// The reading tools agents shell out to (`HeadlessCommand.threadReadCommands`' programs)
    /// plus `br`/`bv`, which triage and the graph read with: when one lives under the home
    /// folder (`~/.local/bin/br`, a cargo `rg`) its file is readable, never its whole folder.
    static let toolNames = ["rg", "git", "br", "bv"]

    /// Every state database `folder` already holds (`*.sqlite`, `*.db`, regular files only), each
    /// with the sidecars SQLite writes beside it. Taken at launch, so a CLI update that renames
    /// one (`state_5` → `state_6`) is followed once an unconfined run has made it.
    static func stateDatabases(in folder: String) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return names.sorted().filter { name in
            guard name.hasSuffix(".sqlite") || name.hasSuffix(".db") else { return false }
            var info = stat()
            return lstat(folder + "/" + name, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
        }.flatMap { name in ["", "-wal", "-shm", "-journal"].map { folder + "/" + name + $0 } }
    }

    /// Claude's transcript folder for `cwd`: every character but a letter or digit becomes `-`
    /// (measured: `…/flight-deck/.claude/worktrees/w2-confine` →
    /// `-Users-…-flight-deck--claude-worktrees-w2-confine`).
    static func claudeProjectFolder(_ cwd: String) -> String {
        cwd.map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
    }

    static func paths(agent: AgentID?, invoked: String, environment: [String: String], home: String,
                      pathDirectories: Set<String>, cwd: String = "/") -> AgentRuntime {
        var r = AgentRuntime()
        // The CLI as invoked (a link, `~/.local/bin/claude`) and as resolved, and the folder it
        // resolves into when that is its own install (claude's `versions/`, codex's release
        // `bin/`), never a shared PATH folder like `~/.local/bin`, which holds every other tool.
        let resolved = AgentSandbox.real(invoked)
        r.readFiles = AgentSandbox.unique([invoked] + AgentSandbox.links(on: invoked) + [resolved])
        let installFolder = (resolved as NSString).deletingLastPathComponent
        if installFolder.hasPrefix(home + "/"), !pathDirectories.contains(installFolder) { r.readFolders.append(installFolder) }
        for tool in toolNames {
            guard let found = AgentSandbox.which(tool, path: environment["PATH"] ?? ""), found.hasPrefix(home + "/")
                    || AgentSandbox.real(found).hasPrefix(home + "/") else { continue }
            r.readFiles += [found] + AgentSandbox.links(on: found) + [AgentSandbox.real(found)]
        }
        r.readFiles = AgentSandbox.unique(r.readFiles)
        guard let agent else { return r }
        r.binaries = [resolved]
        func under(_ variable: String, else fallback: String) -> String {
            AgentSandbox.real(environment[variable].flatMap { $0.isEmpty ? nil : $0 } ?? fallback)
        }
        switch agent {
        case .claude:
            // Login is in the keychain, fetched by running `/usr/bin/security` (measured: with
            // the keychain unreadable, "Not logged in"). Claude's own Bash only runs the
            // read-command allow-list, which has no `security`. Its transcripts must be writable
            // or `--resume` has nothing to resume; nothing else it writes is needed (measured:
            // with `.claude.json`, plugins and caches unwritable it still answered and resumed).
            let config = under(ClaudeProfile.homeEnvironmentKey, else: home + "/.claude")
            r.binaries.append("/usr/bin/security")
            r.agentReadFolders = [config]
            r.agentReadFiles = [home + "/Library/Keychains/login.keychain-db"]
            if environment[ClaudeProfile.homeEnvironmentKey]?.isEmpty ?? true { r.agentReadFiles.append(home + "/.claude.json") }
            // Re-review N-4: only this repo's transcript folder, never its `memory/` (instructions
            // a later, unconfined session reads); every other write is refused and it still
            // answers and resumes (measured on claude 2.1.318).
            let transcripts = config + "/projects/" + claudeProjectFolder(cwd)
            r.agentWriteFolders = [transcripts]
            r.protectedFolders = [transcripts + "/memory"]
            r.prepare = r.agentWriteFolders
        case .codex:
            // Re-review N-4: an allow-list of what a turn was measured to write (codex 0.166,
            // kernel sandbox log, writes denied until it answered): `tmp/`, `sessions/`,
            // `thread-writer-locks/`, the session index, history, `installation_id` and its sqlite
            // state ("failed to initialize in-process app-server client" without them), and
            // `shell_snapshots/`: codex runs no shell without making its own snapshot there, and
            // with `--disable shell_snapshot` it mostly offers no shell at all (measured, round 3).
            // Every snapshot already in that folder belongs to another session, which the user's
            // own unconfined codex sources before its commands, so each is protected by name; this
            // run may only add its own. Its caches are refused and it still answers. Never
            // `auth.json`, `AGENTS*.md`, config, hooks, rules, skills, plugins or its install.
            let codexHome = under(CodexProfile.homeEnvironmentKey, else: home + "/.codex")
            r.agentReadFolders = [codexHome]
            r.agentWriteFolders = ["tmp", "sessions", "thread-writer-locks", "shell_snapshots"].map { codexHome + "/" + $0 }
            r.agentWriteFiles = ["installation_id", "session_index.jsonl", "session_index.jsonl.lock", "history.jsonl"]
                .map { codexHome + "/" + $0 } + stateDatabases(in: codexHome)
            r.protectedFiles = ["config.toml", "hooks.json", "AGENTS.md"].map { codexHome + "/" + $0 }
                + ((try? FileManager.default.contentsOfDirectory(atPath: codexHome + "/shell_snapshots")) ?? []).sorted()
                    .map { codexHome + "/shell_snapshots/" + $0 }
            r.protectedFolders = ["rules", "skills", "plugins", "packages"].map { codexHome + "/" + $0 }
            // Review C-2: codex 0.166 applies patches in-process, as codex (measured: an
            // integrator turn wrote its file with no re-exec in the sandbox log), and a patch
            // names any path, so codex itself writes only CODEX_HOME; its shell writes the rest.
            r.cliWritesOwnFoldersOnly = true
        case .gemini:
            // agy has no home variable (`GeminiProfile.environment`). Its login is a file
            // (`antigravity-cli/antigravity-oauth-token`), and it answered with the keychain
            // unreadable (measured), so it gets none. It rewrites `antigravity-cli/bin/agentapi`
            // on every run, so that folder stays writable; its rules, skills and settings do not.
            let gemini = home + "/.gemini"
            r.agentReadFolders = [gemini]
            r.agentWriteFolders = [gemini]
            r.protectedFiles = ["settings.json", "GEMINI.md", "antigravity-cli/settings.json"].map { gemini + "/" + $0 }
            r.protectedFolders = ["commands", "policies", "config", "antigravity-cli/builtin"].map { gemini + "/" + $0 }
        case .grok:
            // `GrokProfile.environment` always sets `GROK_HOME` (and points `HOME` at it).
            // Re-review N-4: an allow-list of what a turn was measured to write (grok 1.0.30):
            // `logs/`, `sessions/`, its locks, agent id and state databases. Its docs (rewritten
            // on every start), completions, settings cache, memory and plugins are refused and
            // it still answers.
            let grokHome = under(GrokProfile.homeEnvironmentKey, else: home + "/.grok")
            r.agentReadFolders = [grokHome]
            r.agentWriteFolders = ["logs", "sessions"].map { grokHome + "/" + $0 }
            r.agentWriteFiles = ["active_sessions.lock", "agent_id", "managed_config.lock"].map { grokHome + "/" + $0 }
                + stateDatabases(in: grokHome)
            r.protectedFiles = [grokHome + "/config.toml"]
            r.protectedFolders = ["skills", "installed-plugins", "bin", "downloads", "bundled", "vendor", "memory",
                                  "memory-v2"].map { grokHome + "/" + $0 }
        case .opencode:
            // Data (sessions, `auth.json`) under `XDG_DATA_HOME` (the account); config read-only;
            // state and cache its own. Its grep tool runs the ripgrep it keeps in its cache, as a
            // child process, so that one folder is readable by anyone.
            let data = under(OpenCodeProfile.homeEnvironmentKey, else: home + "/.local/share") + "/opencode"
            let config = under("XDG_CONFIG_HOME", else: home + "/.config") + "/opencode"
            let state = under("XDG_STATE_HOME", else: home + "/.local/state") + "/opencode"
            let cache = under("XDG_CACHE_HOME", else: home + "/.cache") + "/opencode"
            // Re-review N-4: writes are an allow-list of what a turn was measured to need
            // (opencode 1.18.34): its database, `log/`, `snapshot/` (its own snapshot repo,
            // written by opencode's snapshot logic; its file tools cannot reach it, measured) and
            // `tool-output/`, its state `locks/`, and its cache, never the ripgrep in `cache/bin`.
            r.agentReadFolders = [config, data, state, cache]
            // Stream I: the file `OPENCODE_CONFIG` names is its config too, merged after the folder.
            if let custom = environment["OPENCODE_CONFIG"], !custom.isEmpty { r.agentReadFiles.append(AgentSandbox.real(custom)) }
            r.agentWriteFolders = ["log", "snapshot", "tool-output"].map { data + "/" + $0 } + [state + "/locks", cache]
            r.agentWriteFiles = ["", "-wal", "-shm", "-journal"].map { data + "/opencode.db" + $0 }
            r.protectedFolders = [cache + "/bin"]
            r.readFolders.append(cache + "/bin")
        }
        return r
    }
}
