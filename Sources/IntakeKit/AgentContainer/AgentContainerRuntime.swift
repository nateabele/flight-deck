import Darwin
import Foundation
import os

/// The container runtime's CLI: `docker`, which OrbStack and Docker Desktop both provide. Every
/// call has a timeout and reads no stdin. Apple's `container` CLI is not supported yet (not
/// installed on the Mac this was measured on): with no `docker`, agents run in the sandbox.
public struct AgentContainerRuntime: Sendable {
    /// Where `docker` is looked for after the caller's PATH: OrbStack's link, its own folder,
    /// Homebrew's.
    static let fallbackFolders = ["/usr/local/bin", "/opt/homebrew/bin", AgentSandbox.accountHome.path + "/.orbstack/bin",
                                  "/Applications/Docker.app/Contents/Resources/bin"]
    /// The Dockerfile the image is built from; nil only if IntakeKit's bundle lacks it.
    public let dockerfile: Data?
    let explicitDocker: String?
    /// Where builds log their progress and the build lock lives.
    public let stateFolder: URL
    let builds: BuildState
    /// The sockets an installed runtime leaves even when its CLI is missing from every PATH.
    let sockets: [String]

    /// Where Docker Desktop, OrbStack and a plain docker engine put their socket.
    public static let knownSockets = ["/var/run/docker.sock", AgentSandbox.accountHome.path + "/.orbstack/run/docker.sock",
                                      AgentSandbox.accountHome.path + "/.docker/run/docker.sock"]

    public init(docker: String? = nil, dockerfile: Data? = AgentContainer.dockerfile,
                stateFolder: URL = AgentContainer.defaultHomesRoot.deletingLastPathComponent()
                    .appendingPathComponent("agent-image", isDirectory: true),
                sockets: [String] = AgentContainerRuntime.knownSockets) {
        self.explicitDocker = docker; self.dockerfile = dockerfile; self.stateFolder = stateFolder
        self.sockets = sockets
        self.builds = BuildState()
    }

    public static let system = AgentContainerRuntime()

    public var imageTag: String? { dockerfile.map(AgentContainer.imageTag) }

    /// `docker`: the explicit path, else the first on `path`, else a known install folder.
    public func docker(path: String) -> String? {
        if let explicitDocker { return FileManager.default.isExecutableFile(atPath: explicitDocker) ? explicitDocker : nil }
        let folders = path.split(separator: ":").map(String.init) + Self.fallbackFolders
        return folders.lazy.map { ($0 as NSString).appendingPathComponent("docker") }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// What the `docker` client itself runs with: its config (the OrbStack context lives in
    /// `~/.docker`) and the daemon's address, nothing else of the runner's.
    func clientEnvironment(_ environment: [String: String]) -> [String: String] {
        var env = environment.filter { key, _ in key.hasPrefix("DOCKER_") }
        env["HOME"] = AgentSandbox.accountHome.path
        // Its own folder and the install folders: docker runs its credential helper
        // (`docker-credential-osxkeychain`) from the PATH even to pull a public base image
        // (measured: a build with only /usr/bin failed "executable file not found").
        env["PATH"] = Self.fallbackFolders.joined(separator: ":") + ":/usr/bin:/bin:/usr/sbin:/sbin"
        return env
    }

    /// Ready to run a container now, or why not. Re-review 3 (N-2b): the sandbox cannot keep an
    /// agent off a runtime's bridge network, so only a Mac with no runtime installed (`absent`)
    /// may fall back to it; an installed runtime that doesn't answer, an image still building
    /// or one that failed to build is `failing`, and the agent is refused. A missing image
    /// starts its build (one at a time, in the background).
    public func availability(path: String) -> Availability {
        let docker = docker(path: path)
        guard docker != nil || sockets.contains(where: { FileManager.default.fileExists(atPath: $0) }) else {
            return .absent("no container runtime (docker or OrbStack) is installed")
        }
        guard let docker else {
            return .failing("Docker or OrbStack is installed but its docker command isn't on the PATH: reinstall its command-line tools")
        }
        guard let tag = imageTag else { return .failing("Flight Deck's agent image recipe is missing from this build") }
        guard let version = exec(["version", "--format", "{{.Server.Version}}"], docker: docker, timeout: Self.answerTimeout), version.status == 0 else {
            return .failing("Docker or OrbStack is installed but not answering: start it, then try again")
        }
        if let image = exec(["image", "inspect", "--format", "{{.Id}}", tag], docker: docker, timeout: Self.answerTimeout), image.status == 0 {
            return .ready(docker: docker, image: tag)
        }
        return .failing(startBuild(tag: tag, docker: docker))
    }

    /// How long the daemon gets to answer before it counts as not answering. Generous: a busy
    /// Mac (load 200+, measured) took several seconds, and a slow answer refuses the agent.
    static let answerTimeout: TimeInterval = 30

    public enum Availability: Sendable, Equatable {
        case ready(docker: String, image: String)
        /// No runtime installed: the sandbox is the fallback.
        case absent(String)
        /// A runtime is installed but can't run this turn: the agent is refused.
        case failing(String)
    }

    // MARK: - The image build

    final class BuildState: @unchecked Sendable {
        let lock = NSLock()
        var running = false
        var lastFailure: (at: Date, why: String)?
        var step = ""
    }

    /// The build log, which `docker build --progress=plain` writes step by step.
    public var buildLog: URL { stateFolder.appendingPathComponent("build.log") }

    /// Starts a build of `tag` unless one is running (here, or in another Flight Deck process:
    /// the lock file) or the last one failed under ten minutes ago. Returns what a turn's
    /// record says about it.
    func startBuild(tag: String, docker: String) -> String {
        builds.lock.lock()
        defer { builds.lock.unlock() }
        if builds.running {
            return "Flight Deck is building its agent container image (\(builds.step.isEmpty ? "starting" : builds.step)): try again when it finishes"
        }
        if let failure = builds.lastFailure, Date().timeIntervalSince(failure.at) < 600 {
            return "Flight Deck's agent container image could not be built (\(failure.why)); it retries ten minutes after the failure"
        }
        guard let dockerfile else { return "Flight Deck's agent image recipe is missing" }
        builds.running = true
        builds.step = ""
        let state = builds, folder = stateFolder, log = buildLog
        Thread.detachNewThread {
            let why = Self.build(tag: tag, dockerfile: dockerfile, docker: docker, folder: folder, log: log, state: state,
                                 client: self)
            state.lock.lock()
            state.running = false
            state.lastFailure = why.map { (Date(), $0) }
            state.lock.unlock()
        }
        return "Flight Deck is building its agent container image (starting): try again when it finishes"
    }

    /// Where a build stands, for the app's thread panel (review F-7): written to `status.json` by
    /// whichever Flight Deck process builds, read by every other.
    public struct BuildStatus: Codable, Equatable, Sendable {
        public enum State: String, Codable, Sendable { case building, failed, ready }
        public var tag: String
        public var state: State
        /// Docker's `[N/M]` step, once it has printed one.
        public var step: Int?
        public var of: Int?
        public var updated: Date

        public init(tag: String, state: State, step: Int? = nil, of: Int? = nil, updated: Date) {
            self.tag = tag; self.state = state; self.step = step; self.of = of; self.updated = updated
        }

        /// "Preparing the agent image… 40%", or nil when there is nothing to show.
        public var label: String? {
            switch state {
            case .building:
                guard let step, let of, of > 0 else { return "Preparing the agent image…" }
                return "Preparing the agent image… \(Int((Double(step - 1) / Double(of) * 100).rounded()))%"
            case .failed: return "The agent image could not be built"
            case .ready: return nil
            }
        }
    }

    public var statusFile: URL { stateFolder.appendingPathComponent("status.json") }

    /// The build status another process wrote, if it is about this build's tag and fresh (a
    /// building status not updated for ten minutes is a build that died).
    public func buildStatus(now: Date = Date()) -> BuildStatus? {
        guard let data = try? Data(contentsOf: statusFile),
              let status = try? JSONDecoder.withISODates.decode(BuildStatus.self, from: data), status.tag == imageTag else { return nil }
        if status.state == .building, now.timeIntervalSince(status.updated) > 600 { return nil }
        return status
    }

    static func write(_ status: BuildStatus, to file: URL) {
        guard let data = try? JSONEncoder.withISODates.encode(status) else { return }
        try? data.write(to: file, options: .atomic)
    }

    /// `[3/7] RUN …` → (3, 7).
    static func step(in line: Substring) -> (Int, Int)? {
        guard let open = line.firstIndex(of: "["), let close = line.firstIndex(of: "]") else { return nil }
        let parts = line[line.index(after: open)..<close].split(separator: "/")
        guard parts.count == 2, let n = Int(parts[0].trimmingCharacters(in: .whitespaces)), let m = Int(parts[1]) else { return nil }
        return (n, m)
    }

    /// One build, under `build.lock` so two Flight Deck processes never build at once. On
    /// success, older `flightdeck-agent` images are removed (only ours; one in use stays).
    private static func build(tag: String, dockerfile: Data, docker: String, folder: URL, log: URL, state: BuildState,
                              client: AgentContainerRuntime) -> String? {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lockFD = open(folder.appendingPathComponent("build.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { return "could not open the build lock" }
        defer { close(lockFD) }
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { return nil }
        defer { flock(lockFD, LOCK_UN) }
        // Built from a context holding the Dockerfile alone.
        let context = folder.appendingPathComponent("context", isDirectory: true)
        try? FileManager.default.removeItem(at: context)
        try? FileManager.default.createDirectory(at: context, withIntermediateDirectories: true)
        let file = context.appendingPathComponent("Dockerfile")
        guard (try? dockerfile.write(to: file)) != nil else { return "could not write the Dockerfile" }
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let handle = try? FileHandle(forWritingTo: log)
        defer { try? handle?.close() }
        AgentContainer.log.info("building the agent image \(tag, privacy: .public)")
        let statusFile = folder.appendingPathComponent("status.json")
        write(BuildStatus(tag: tag, state: .building, updated: Date()), to: statusFile)
        let result = client.exec(["build", "--progress=plain", "--label", "\(AgentContainer.label)=1", "-t", tag, "-f", file.path,
                                  context.path], docker: docker, timeout: 1800, onOutput: { chunk in
            try? handle?.write(contentsOf: chunk)
            let text = String(decoding: chunk, as: UTF8.self)
            if let line = text.split(separator: "\n").last(where: { $0.contains("] RUN") || $0.contains("] COPY") || $0.contains("] FROM") }),
               let (n, m) = step(in: line) {
                state.lock.lock(); state.step = "step \(n)/\(m)"; state.lock.unlock()
                write(BuildStatus(tag: tag, state: .building, step: n, of: m, updated: Date()), to: statusFile)
            }
        })
        try? FileManager.default.removeItem(at: context)
        guard let result, result.status == 0 else {
            let why = result.map { "docker build exited \($0.status); see \(log.path)" } ?? "docker build timed out"
            AgentContainer.log.error("agent image build failed: \(why, privacy: .public)")
            write(BuildStatus(tag: tag, state: .failed, updated: Date()), to: statusFile)
            return why
        }
        if let images = client.exec(["image", "ls", "--filter", "reference=\(AgentContainer.imageName)", "--format",
                                     "{{.Repository}}:{{.Tag}}"], docker: docker, timeout: 10) {
            for old in images.stdout.split(separator: "\n").map(String.init) where old != tag && old.hasPrefix(AgentContainer.imageName + ":") {
                _ = client.exec(["image", "rm", old], docker: docker, timeout: 30)
            }
        }
        write(BuildStatus(tag: tag, state: .ready, updated: Date()), to: statusFile)
        return nil
    }

    // MARK: - Running docker

    public struct Output: Sendable {
        public var status: Int32
        public var stdout: String
    }

    /// `docker <arguments>` with stdin closed, killed after `timeout` seconds (nil then).
    /// stderr joins stdout when `onOutput` streams it (a build's progress), else it is dropped.
    func exec(_ arguments: [String], docker: String, timeout: TimeInterval,
              onOutput: (@Sendable (Data) -> Void)? = nil) -> Output? {
        Self.bounded(docker, arguments, environment: clientEnvironment(ProcessInfo.processInfo.environment), timeout: timeout,
                     onOutput: onOutput)
    }

    /// Runs `executable` with stdin closed and kills it after `timeout` seconds (nil then).
    static func bounded(_ executable: String, _ arguments: [String], environment: [String: String]?, timeout: TimeInterval,
                        onOutput: (@Sendable (Data) -> Void)? = nil) -> Output? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardInput = FileHandle.nullDevice
        let out = Pipe()
        process.standardOutput = out
        process.standardError = onOutput == nil ? FileHandle.nullDevice : out
        let collected = Collected()
        let drained = DispatchSemaphore(value: 0)
        let reader = out.fileHandleForReading
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch {
            AgentContainer.log.error("could not run \(executable, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
        try? out.fileHandleForWriting.close()
        Thread.detachNewThread {
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                if let onOutput { onOutput(chunk) } else { collected.append(chunk) }
            }
            drained.signal()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            _ = done.wait(timeout: .now() + 5)
            return nil
        }
        _ = drained.wait(timeout: .now() + 5)
        return Output(status: process.terminationStatus, stdout: String(decoding: collected.data, as: UTF8.self))
    }

    final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = Data()
        func append(_ chunk: Data) { lock.lock(); stored.append(chunk); lock.unlock() }
        var data: Data { lock.lock(); defer { lock.unlock() }; return stored }
    }
}

extension JSONEncoder {
    static var withISODates: JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }
}

extension JSONDecoder {
    static var withISODates: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
}
