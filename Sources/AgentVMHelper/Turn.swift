import Containerization
import ContainerizationOCI
import Foundation
import IntakeKit
import os
import SystemPackage

/// One turn in one micro-VM: the in-process login proxy on a unix socket relayed into the guest,
/// a fresh clone of the base ext4 as its root, the shares, the guest's setup as root, the CLI as
/// the agent (uid 1000, no capabilities, no new privileges), its sessions out, then everything
/// gone.
enum Turn {
    static let log = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "AgentVM")
    static let agent = ContainerizationOCI.User(uid: 1000, gid: 1000, username: "agent")
    static let root = ContainerizationOCI.User(uid: 0, gid: 0, username: "root")
    static let path = "PATH=/opt/fd/bin:/usr/local/bin:/usr/bin:/bin"

    static func fail(_ why: String) -> Int32 {
        FileHandle.standardError.write(Data("flightdeck-agent-vm: \(why)\n".utf8))
        log.error("agent VM turn failed: \(why, privacy: .public)")
        return 125
    }

    static func run(specPath: String) async -> Int32 {
        guard let data = FileManager.default.contents(atPath: specPath),
              let spec = try? JSONDecoder().decode(AgentVMTurnSpec.self, from: data) else { return fail("no turn spec at \(specPath)") }
        // The token: read, then gone from the Mac's disk before anything boots.
        var token: String?
        if let file = spec.proxy?.tokenFile {
            guard let bytes = FileManager.default.contents(atPath: file) else { return fail("the login was not handed over") }
            token = String(decoding: bytes, as: UTF8.self)
            unlink(file)
        }
        let rootURL = URL(fileURLWithPath: spec.root, isDirectory: true)
        let temp = FileManager.default.temporaryDirectory
        AgentMicroVM.sweep(root: rootURL, tempRoot: temp)
        let id = AgentMicroVM.vmID()
        let life = Lifecycle(id: id, root: rootURL)
        life.watch()

        var setupEnvironment = [path]
        if let proxySpec = spec.proxy {
            let rules: AgentProxyRules
            do { rules = try AgentProxyRules(AgentProxyPlan(upstream: proxySpec.upstream, token: token, allowedPaths: proxySpec.allowedPaths,
                                                                   upgradePaths: proxySpec.upgradePaths ?? [], local: proxySpec.local)) }
            catch { return fail("the proxy's plan is malformed: \(error)") }
            token = nil
            let proxy = AgentLoginProxy(socketPath: temp.appendingPathComponent(id + ".sock").path, rules: rules)
            do { try proxy.start() } catch { return fail("the login proxy did not start: \(error)") }
            life.proxy = proxy
            if proxySpec.tls {
                do {
                    let minted = try TurnTLS.mint()
                    setupEnvironment += ["FD_TLS_CA=\(minted.ca)", "FD_TLS_CERT=\(minted.certificate)", "FD_TLS_KEY=\(minted.key)"]
                } catch { await life.end(); return fail("no per-turn certificate: \(error)") }
            }
        }

        do {
            let store = try ImageStore(path: rootURL.appendingPathComponent("store"))
            var manager = try ContainerManager(
                kernel: Kernel(path: URL(fileURLWithPath: spec.kernel), platform: .linuxArm),
                initfs: .block(format: "ext4", source: spec.initfs, destination: "/", options: ["ro"]),
                imageStore: store, network: nil)
            let image = try await store.get(reference: spec.imageReference)
            let turns = rootURL.appendingPathComponent("turns")
            try FileManager.default.createDirectory(at: turns, withIntermediateDirectories: true)
            // The rootfs overload of `create` doesn't make the container folder its boot log goes in.
            try FileManager.default.createDirectory(at: store.path.appendingPathComponent("containers/\(id)"), withIntermediateDirectories: true)
            let disk = turns.appendingPathComponent(id + ".ext4")
            life.disk = disk
            let rootfs = try Mount.block(format: "ext4", source: spec.base, destination: "/").clone(to: disk.path)
            let shares = spec.shares.map { Mount.share(source: $0.source, destination: $0.target, options: $0.readOnly ? ["ro"] : []) }
            let socket = life.proxy.map {
                UnixSocketConfiguration(source: URL(fileURLWithPath: $0.socketPath), destination: URL(fileURLWithPath: "/run/fd-proxy.sock"),
                                        permissions: FilePermissions(rawValue: 0o666))
            }
            let container = try await manager.create(id, image: image, rootfs: rootfs, networking: false,
                                                     vm: VMResources(cpus: spec.cpus, memoryInBytes: UInt64(spec.memoryMiB).mib() + VMResources.guestMemoryOverhead)) { config in
                config.cpus = spec.cpus
                config.memoryInBytes = UInt64(spec.memoryMiB).mib()
                config.hostname = "agent"
                config.process.arguments = ["/bin/sleep", "infinity"]
                config.process.environmentVariables = [path]
                config.process.user = root
                config.mounts.append(contentsOf: shares)
                config.sockets = socket.map { [$0] } ?? []
            }
            life.attach(container: container, manager: manager)
            try await container.create()
            try await container.start()

            // The guest's setup, as root: the forwarder, the links, the CA bundle, the seeded home.
            let setup = try await exec(container, "setup", ["/bin/bash", "-c", AgentMicroVM.guestSetup(spec)], user: root,
                                       environment: setupEnvironment, capabilities: Containerization.LinuxCapabilities.defaultOCICapabilities, cwd: "/",
                                       stdout: Relay.standardError, stderr: Relay.standardError)
            let setupStatus = try await setup.wait(timeoutInSeconds: 120)
            try? await setup.delete()
            guard setupStatus.exitCode == 0 else { await life.end(); return fail("the guest's setup exited \(setupStatus.exitCode)") }

            // The CLI, as the agent: its output is this process's.
            let environment = [path] + spec.environment.filter { $0.key != "PATH" }.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
            let cli = try await exec(container, "cli", spec.command, user: agent, environment: environment,
                                     capabilities: Containerization.LinuxCapabilities(capabilities: []), cwd: spec.cwd,
                                     stdout: Relay.standardOutput, stderr: Relay.standardError)
            life.cli = cli
            var probe: LinuxProcess?
            #if DEBUG
            if let script = spec.rootProbe {
                // Tests only: guest root with every capability, while the CLI runs.
                probe = try await exec(container, "probe", ["/bin/bash", "-c", script], user: root, environment: [path],
                                       capabilities: Containerization.LinuxCapabilities.allCapabilities, cwd: "/", stdout: Relay.standardError, stderr: Relay.standardError)
            }
            #endif
            let status = try await cli.wait()
            if let probe { _ = try? await probe.wait(timeoutInSeconds: 600); try? await probe.delete() }
            try? await cli.delete()
            life.cli = nil

            // The sessions out, as the agent; `SafeFiles` imports them on the Mac.
            if !spec.sessionPaths.isEmpty {
                let out = try await exec(container, "sessions", ["/bin/bash", "-c", AgentMicroVM.sessionsOut(spec)], user: agent,
                                         environment: [path, "HOME=/home/agent", "FD_SESSION_PATHS=" + spec.sessionPaths.joined(separator: ":")],
                                         capabilities: Containerization.LinuxCapabilities(capabilities: []), cwd: "/home/agent",
                                         stdout: Relay.standardError, stderr: Relay.standardError)
                _ = try? await out.wait(timeoutInSeconds: 120)
                try? await out.delete()
            }
            await life.end()
            return status.exitCode
        } catch {
            await life.end()
            return fail("\(error)")
        }
    }

    static func exec(_ container: LinuxContainer, _ name: String, _ arguments: [String], user: ContainerizationOCI.User,
                     environment: [String], capabilities: Containerization.LinuxCapabilities, cwd: String,
                     stdout: Relay, stderr: Relay) async throws -> LinuxProcess {
        let process = try await container.exec(name) { config in
            config.arguments = arguments
            config.user = user
            config.environmentVariables = environment
            config.workingDirectory = cwd
            config.capabilities = capabilities
            config.noNewPrivileges = user.uid != 0
            config.stdout = stdout
            config.stderr = stderr
        }
        try await process.start()
        return process
    }
}

/// Bytes from a guest process to one of this process's own descriptors.
final class Relay: Writer, @unchecked Sendable {
    static let standardOutput = Relay(fd: STDOUT_FILENO)
    static let standardError = Relay(fd: STDERR_FILENO)
    private let fd: Int32
    private let lock = NSLock()
    init(fd: Int32) { self.fd = fd }

    func write(_ data: Data) throws {
        lock.lock(); defer { lock.unlock() }
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { return }
                offset += n
            }
        }
    }

    func close() throws {}
}

/// Ends the turn once: stops the VM (everything in it with it), deletes its container folder
/// and disk, stops the proxy and removes its socket. Signals and the parent's death end it too:
/// the runner that started this turn is gone, so the turn is.
final class Lifecycle: @unchecked Sendable {
    let id: String
    let root: URL
    var proxy: AgentLoginProxy?
    var disk: URL?
    var cli: LinuxProcess?
    private var container: LinuxContainer?
    private var manager: ContainerManager?
    private let lock = NSLock()
    private var ended = false
    private var sources: [DispatchSourceProtocol] = []

    init(id: String, root: URL) { self.id = id; self.root = root }

    func attach(container: LinuxContainer, manager: ContainerManager) {
        lock.lock(); self.container = container; self.manager = manager; lock.unlock()
    }

    func watch() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            source.setEventHandler { [self] in Task { await end(); exit(128 + sig) } }
            source.resume()
            sources.append(source)
        }
        let parent = getppid()
        if parent <= 1 { Task { await end(); exit(129) } }
        let source = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .global())
        source.setEventHandler { [self] in Task { await end(); exit(129) } }
        source.resume()
        sources.append(source)
    }

    func end() async {
        lock.lock()
        if ended { lock.unlock(); return }
        ended = true
        let container = self.container, cli = self.cli
        var manager = self.manager
        lock.unlock()
        // The fast, synchronous part first: a stopped turn is SIGKILLed half a second after its
        // SIGTERM (`SystemCommandRunner`), and the VM dies with this process anyway. What a kill
        // still leaves is the launch sweep's.
        proxy?.stop()
        if let disk { try? FileManager.default.removeItem(at: disk) }
        if let cli { try? await cli.kill(Signal(rawValue: SIGTERM)) }
        if let container { try? await container.stop() }
        try? manager?.delete(id)
        try? FileManager.default.removeItem(at: root.appendingPathComponent("store/containers/\(id)"))
    }
}
