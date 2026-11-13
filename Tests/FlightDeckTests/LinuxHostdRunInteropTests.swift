import FleetKit
import Foundation
import HostKit
import XCTest
@testable import FlightDeck

/// `flightdeck run` against the real Linux hostd: the app's `DelegationService`, built by the
/// factory, over a TLS `HostLink` to `flightdeck-hostd serve` in `swift:6.3-noble`. The
/// loopback suite proves the same flow against the macOS hostd; this proves the NIO transport,
/// the Linux router, and a Linux git agree with a Mac controller on the wire.
///
/// Skipped unless `scripts/test-hostd-linux-interop.sh run` started the container; that
/// script fails a run in which this test was skipped.
@MainActor
final class LinuxHostdRunInteropTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("fd-run-interop-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        root = root.resolvingSymlinksInPath()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func git(_ args: [String], in dir: URL) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"] + args
        p.currentDirectoryURL = dir
        p.environment = ["PATH": "/usr/bin:/bin", "HOME": dir.path, "GIT_CONFIG_NOSYSTEM": "1"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
        return String(decoding: data, as: UTF8.self)
    }

    private final class Frames { var all: [ServerFrame] = [] }

    private func run(_ command: String, in repo: URL, on service: DelegationService, includeRepos: [String] = []) async throws
        -> (output: String, exit: Int32?, runID: String?, frames: [ServerFrame]) {
        let frames = Frames()
        service.handle(.run(WireDelegateRun(cwd: repo.path, host: "linux", command: [command], includeRepos: includeRepos)),
                       caller: .human, cid: 1) { frames.all.append($0) }
        try await waitUntil(timeout: 120) {
            frames.all.contains { if case .delegateExit = $0 { return true }; if case .err = $0 { return true }; return false }
        }
        var output = "", exit: Int32?, runID: String?
        for frame in frames.all {
            switch frame {
            case .delegateOutput(_, _, _, let data): output += String(decoding: data, as: UTF8.self)
            case .delegateExit(_, let status): exit = status
            case .delegateStarted(_, let started): runID = started.runID
            default: break
            }
        }
        return (output, exit, runID, frames.all)
    }

    /// A controller paired with the container's hostd, as `testDelegatedRunAgainstLinuxHostd`
    /// has always built it. Skips unless the script started the container in run mode.
    private func controller() async throws -> (service: DelegationService, hosts: HostService, slot: UUID) {
        let env = ProcessInfo.processInfo.environment
        guard let endpoint = env["FD_LINUX_HOSTD_ENDPOINT"], env["FD_LINUX_HOSTD_MODE"] == "run" else {
            throw XCTSkip("Linux hostd not running in run mode")
        }
        let state = root.appendingPathComponent("controller", isDirectory: true)
        let registry = HostRegistry(fileURL: state.appendingPathComponent("hosts.json"), secrets: InMemoryHostSecretStore())
        let key = FleetDeviceKey(slot: LinuxHostdInteropTests.slot, secret: LinuxHostdInteropTests.secret)
        _ = try registry.add(key: key, name: "linux", serviceName: "fd-interop-none", endpoints: [endpoint])
        let hosts = HostService(registry: registry, controllerName: "interop")
        hosts.start()
        try await waitUntil(timeout: 60) { if case .online = hosts.statuses[key.slot] { true } else { false } }
        return (DelegationServiceFactory.live(hostService: hosts, stateDirectory: state), hosts, key.slot)
    }

    /// A committed repo with one file, `a.txt`.
    private func makeRepo(_ name: String, file: String = "a.txt", text: String = "alpha\n") throws -> URL {
        let repo = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: repo)
        try Data(text.utf8).write(to: repo.appendingPathComponent(file))
        try git(["add", "-A"], in: repo)
        try git(["commit", "-q", "-m", "init"], in: repo)
        return repo
    }

    /// `--include-repo ../jsengine` against the real Linux hostd: the sibling repo is synced
    /// through the same sync.tips/sync.push into a store of its own, placed beside the checkout
    /// by a Linux git, read by the command at `../jsengine`, and a change the run makes to its
    /// tracked files is named in the output rather than lost.
    func testDelegatedRunWithACompanionRepoAgainstLinuxHostd() async throws {
        let (service, hosts, slot) = try await controller()
        defer { hosts.forget(slot: slot) }
        let repo = try makeRepo("proj")
        let companion = try makeRepo("jsengine", file: "lib.txt", text: "v1\n")
        // Uncommitted in the companion, so the sync carries its working tree too.
        try Data("edited on the Mac\n".utf8).write(to: companion.appendingPathComponent("lib.txt"))

        let read = try await run("cat ../jsengine/lib.txt && git -C ../jsengine status --porcelain && git -C ../jsengine rev-parse HEAD",
                                 in: repo, on: service, includeRepos: ["../jsengine"])
        XCTAssertEqual(read.exit, 0, "\(read.frames)")
        let snapshot = try XCTUnwrap(read.runID.flatMap { service.registry.run($0)?.snapshot })
        let pin = try XCTUnwrap(snapshot.companions.first)
        XCTAssertEqual(pin.dest, "../jsengine")
        XCTAssertNotEqual(pin.ref.repoRoot, snapshot.repoRoot, "its own store")
        XCTAssertEqual(read.output, "edited on the Mac\n\(pin.ref.commit)\n", "clean at the companion's snapshot, edit included")

        // A second run: the companion is already there (a delta, nothing to resend), and a run
        // that edits a tracked file of it is told so, since that change stays on the host.
        let edit = try await run("echo changed > ../jsengine/lib.txt", in: repo, on: service, includeRepos: ["../jsengine"])
        XCTAssertEqual(edit.exit, 0, "\(edit.frames)")
        XCTAssertTrue(edit.output.contains("flightdeck: warning: the run changed the include-repo at ../jsengine"), edit.output)
    }

    func testDelegatedRunAgainstLinuxHostd() async throws {
        let (service, hosts, slot) = try await controller()
        defer { hosts.forget(slot: slot) }

        let repo = root.appendingPathComponent("proj", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: repo)
        try Data("alpha\n".utf8).write(to: repo.appendingPathComponent("a.txt"))
        try git(["add", "-A"], in: repo)
        try git(["commit", "-q", "-m", "init"], in: repo)
        // Uncommitted, so the sync has to carry the working tree, not just the commit.
        try Data("edited on the Mac\n".utf8).write(to: repo.appendingPathComponent("a.txt"))

        let echo = try await run("echo hello from $(uname -s)", in: repo, on: service)
        XCTAssertEqual(echo.output, "hello from Linux\n", "\(echo.frames)")
        XCTAssertEqual(echo.exit, 0)

        // A real git in the synced checkout on the host: clean, at the snapshot's commit, with
        // the Mac's uncommitted edit in it.
        let status = try await run("git status --porcelain && git rev-parse HEAD && cat a.txt", in: repo, on: service)
        XCTAssertEqual(status.exit, 0, "\(status.frames)")
        let snapshot = try XCTUnwrap(status.runID.flatMap { service.registry.run($0)?.snapshot })
        XCTAssertEqual(status.output, "\(snapshot.commit)\nedited on the Mac\n")
    }
}
