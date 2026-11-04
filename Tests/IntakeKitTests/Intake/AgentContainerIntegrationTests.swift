import Darwin
import XCTest
import IntakeKit

/// A real container from the real launch (`AgentSandbox.confine`), with a shell standing in for
/// the agent: what a planning agent can and cannot reach from inside. Skipped when this Mac has
/// no running docker or the agent image is not built (`scripts/agent-container-spike.sh image`).
final class AgentContainerIntegrationTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("fd-container-it-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: try XCTUnwrap(realpath(made.path, nil).map { p in defer { free(p) }; return String(cString: p) }),
                   isDirectory: true)
    }

    override func tearDown() {
        // The agent may leave read-only folders; make them removable first.
        _ = try? FileManager.default.subpathsOfDirectory(atPath: root.path).forEach { chmod(root.path + "/" + $0, 0o700) }
        try? FileManager.default.removeItem(at: root)
    }

    private func readyRuntime() throws -> AgentContainerRuntime {
        let runtime = AgentContainerRuntime.system
        guard let docker = runtime.docker(path: "/usr/local/bin:/opt/homebrew/bin"), let tag = runtime.imageTag else {
            throw XCTSkip("no docker on this Mac")
        }
        let inspect = Process()
        inspect.executableURL = URL(fileURLWithPath: docker)
        inspect.arguments = ["image", "inspect", tag]
        inspect.standardInput = FileHandle.nullDevice
        inspect.standardOutput = FileHandle.nullDevice
        inspect.standardError = FileHandle.nullDevice
        try inspect.run()
        inspect.waitUntilExit()
        guard inspect.terminationStatus == 0 else { throw XCTSkip("the agent image \(tag) is not built") }
        return runtime
    }

    func testAStandInAgentReadsTheRepoWritesOnlyTheDraftAndReachesNothingOnTheMac() async throws {
        let runtime = try readyRuntime()
        let fm = FileManager.default
        let repo = root.appendingPathComponent("repo"), draft = root.appendingPathComponent("draft")
        let outside = root.appendingPathComponent("outside")
        for d in [repo, draft, outside] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        try Data("REPO-OK\n".utf8).write(to: repo.appendingPathComponent("file.txt"))
        try Data("SENTINEL-LEAKED\n".utf8).write(to: outside.appendingPathComponent("sentinel"))
        let loopback = try XCTUnwrap(Beacon(address: "127.0.0.1"))
        let anyAddress = try XCTUnwrap(Beacon(address: "0.0.0.0"))
        defer { loopback.stop(); anyAddress.stop() }

        let script = """
            hit() { timeout 4 bash -c "exec 3<>/dev/tcp/$1/$2 && head -c 6 <&3" 2>/dev/null | grep -q BEACON && echo "HOST-REACHED $1"; }
            cat file.txt
            touch written 2>/dev/null && echo REPO-WRITTEN
            echo x > \(draft.path)/drawn && echo DRAFT-WRITTEN
            cat \(outside.path)/sentinel 2>/dev/null
            echo PROCS=$(ls -d /proc/[0-9]* | wc -l)
            env | grep -q "DECOY""-SECRET" && echo ENV-LEAKED
            [ -n "${SSH_AUTH_SOCK:-}" ] && echo SSH-AGENT-SET
            [ -e /private/tmp/fd-it-ssh.sock ] && echo SSH-SOCKET-SEEN
            hit host.docker.internal \(loopback.port); hit host.orb.internal \(loopback.port); hit 0.250.250.254 \(loopback.port)
            gw=$(ip route 2>/dev/null | awk '/default/ {print $3}'); [ -n "$gw" ] && hit "$gw" \(anyAddress.port)
            echo HTTP=$(curl -s -o /dev/null -m 10 -w '%{http_code}' https://1.1.1.1/)
            exit 0
            """
        let sandbox = AgentSandbox(container: AgentContainer(runtime: runtime, homesRoot: root.appendingPathComponent("homes")))
        let environment = ["PATH": "/usr/bin:/bin", "NPM_TOKEN": "DECOY-SECRET", "SSH_AUTH_SOCK": "/private/tmp/fd-it-ssh.sock",
                           "HOME": AgentSandbox.accountHome.path]
        let launch = try await sandbox.confine(("bash", ["-c", script], []), environment: environment, cwd: repo,
                                               policy: AgentSandboxPolicy(readable: [repo], writable: [draft]))
        defer { launch.cleanup() }
        XCTAssertEqual(launch.confinement, .container, launch.confinementNote ?? "")
        XCTAssertFalse(launch.arguments.contains { $0.contains("DECOY-SECRET") }, "no inherited secret reaches docker run")

        let result = try await SystemCommandRunner().run(executable: launch.executable, arguments: launch.arguments, cwd: repo,
                                                         environment: launch.environment, processGroup: true, onSpawn: nil)
        let out = String(decoding: result.stdout, as: UTF8.self)
        XCTAssertEqual(result.exitCode, 0, result.stderr)
        XCTAssertTrue(out.contains("REPO-OK"), "reads the repo: \(out)")
        XCTAssertFalse(out.contains("REPO-WRITTEN"))
        XCTAssertFalse(fm.fileExists(atPath: repo.appendingPathComponent("written").path), "cannot write the repo")
        XCTAssertTrue(out.contains("DRAFT-WRITTEN"))
        XCTAssertTrue(fm.fileExists(atPath: draft.appendingPathComponent("drawn").path), "writes the draft, which lands on the Mac")
        XCTAssertFalse(out.contains("SENTINEL-LEAKED"), "nothing outside its mounts")
        let procs = try XCTUnwrap(out.split(separator: "\n").first { $0.hasPrefix("PROCS=") }.flatMap { Int($0.dropFirst(6)) })
        XCTAssertLessThan(procs, 20, "sees its own few processes, never the Mac's")
        XCTAssertFalse(out.contains("ENV-LEAKED"))
        XCTAssertFalse(out.contains("SSH-AGENT-SET") || out.contains("SSH-SOCKET-SEEN"), "no ssh-agent")
        XCTAssertFalse(out.contains("HOST-REACHED"), out)
        XCTAssertEqual(loopback.hits + anyAddress.hits, 0, "no connection reached the Mac")
        if Self.macReachesInternet() {
            XCTAssertFalse(out.contains("HTTP=000"), "reaches the internet: \(out)")
        }
    }

    func testAStoppedTurnLeavesNoContainerBehind() async throws {
        let runtime = try readyRuntime()
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let sandbox = AgentSandbox(container: AgentContainer(runtime: runtime, homesRoot: root.appendingPathComponent("homes")))
        let launch = try await sandbox.confine(("sleep", ["600"], []), environment: ["PATH": "/usr/bin:/bin"], cwd: repo,
                                               policy: AgentSandboxPolicy(readable: [repo]))
        XCTAssertEqual(launch.confinement, .container)
        let name = try XCTUnwrap(launch.arguments.firstIndex(of: "--name").map { launch.arguments[$0 + 1] })
        let run = Task {
            try await SystemCommandRunner().run(executable: launch.executable, arguments: launch.arguments, cwd: repo,
                                                environment: launch.environment, processGroup: true, onSpawn: nil)
        }
        try await waitUntil { Self.containerExists(name, runtime) }
        run.cancel()
        _ = try? await run.value
        launch.cleanup()
        XCTAssertFalse(Self.containerExists(name, runtime), "the container is gone with its turn")
    }

    private func waitUntil(_ condition: @escaping () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertTrue(condition(), "timed out")
    }

    static func containerExists(_ name: String, _ runtime: AgentContainerRuntime) -> Bool {
        guard let docker = runtime.docker(path: "/usr/local/bin") else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: docker)
        p.arguments = ["ps", "-a", "-q", "--filter", "name=^\(name)$"]
        p.standardInput = FileHandle.nullDevice
        let out = Pipe()
        p.standardOutput = out
        try? p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return !data.isEmpty
    }

    static func macReachesInternet() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        p.arguments = ["-s", "-o", "/dev/null", "-m", "10", "https://1.1.1.1/"]
        p.standardInput = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}

/// A TCP listener on the Mac that counts connections.
private final class Beacon: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var count = 0
    var hits: Int { lock.lock(); defer { lock.unlock() }; return count }

    init?(address: String) {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr(address)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(sock, 16) == 0 else { close(sock); return nil }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) } }
        port = UInt16(bigEndian: addr.sin_port)
        fd = sock
        let listener = fd
        Thread.detachNewThread { [weak self] in
            while true {
                let c = accept(listener, nil, nil)
                guard c >= 0 else { return }
                self?.lock.lock(); self?.count += 1; self?.lock.unlock()
                _ = "BEACON\n".withCString { write(c, $0, 7) }
                close(c)
            }
        }
    }

    func stop() { shutdown(fd, SHUT_RDWR); close(fd) }
}
