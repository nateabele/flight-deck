import XCTest
import FleetKit
import IntakeKit
@testable import FlightDeck

/// The Debug-only fixture backend's routing and slots are what the UI test's swarm runs on, so
/// their rules are pinned here, headless.
@MainActor
final class FixtureBackendTests: XCTestCase {
    func testTheBackendReadsItsTableAndHandsOutLocalSlots() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fcfb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try #"{"pools":{"claude-local":2},"routing":{"harness":"claude","model":"opus","pool":"claude-local"}}"#
            .write(to: root.appendingPathComponent("swarm-deps.json"), atomically: true, encoding: .utf8)
        let backend = FlightControlFixtureBackend(root: root)
        XCTAssertEqual(backend.tools, FlywheelToolPaths(br: root.appendingPathComponent("bin/br").path))
        XCTAssertEqual(backend.swarmsRoot, root.appendingPathComponent("state", isDirectory: true))
        let deps = try XCTUnwrap(backend.dependencies())
        let a = try XCTUnwrap(deps.allocator.lease(pool: "claude-local"))
        let b = try XCTUnwrap(deps.allocator.lease(pool: "claude-local"))
        XCTAssertNil(deps.allocator.lease(pool: "claude-local"), "two slots")
        XCTAssertNil(a.account.id, "a local slot has no account")
        deps.allocator.release(b)
        XCTAssertNotNil(deps.allocator.lease(pool: "claude-local"))
        XCTAssertEqual(deps.capacity.headroom(pool: "claude-local").count, 2)
        let kind = try XCTUnwrap(KindResolution.resolve("tests", in: deps.kinds.kinds(project: root)))
        let routed = deps.makeRouter().assign(kind: kind, project: root, catalogs: AdapterCatalogs([]), now: Date()).block
        XCTAssertEqual(routed.model, "opus")
        XCTAssertEqual(routed.pool, "claude-local")
        XCTAssertNil(deps.makeRouter().spill(routed, kind: kind, project: root, exhausted: ["claude-local"],
                                       catalogs: AdapterCatalogs([]), now: Date()))
    }

    /// SwarmUITests' contested scenario without the window: the fixture as its generator makes it, the stub
    /// agent in it, and the app's own locks.
    func testTheStubAgentIsRefusedTheFileAnotherTabHasLocked() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fcfb-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../scripts/make-flight-control-fixture.py").standardizedFileURL
        _ = try await output(of: "/usr/bin/env", ["python3", script.path, root.path])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("bin").path), ["br"])

        let backend = FlightControlFixtureBackend(root: root), preferences = PreferencesStore(persistence: nil)
        preferences.setProjectSettings(backend.projectPath, ProjectSettings(flywheelEnabled: true))
        let store = SessionStore(provider: nil, persistence: nil, preferences: preferences,
                                 flywheelObserveReads: FlywheelReadCommands(runner: MultiRunner()),
                                 flywheelTools: backend.tools, swarmsRoot: backend.swarmsRoot)
        store.transcriptsRootOverride = root.appendingPathComponent("projects")
        store.codexIndexURLOverride = root.appendingPathComponent("session_index.jsonl")
        let project = URL(fileURLWithPath: backend.projectPath, isDirectory: true)
        let tab = store.newSession(in: project, flywheelIdentity: FlywheelIdentity(agentName: "BlueLake", project: backend.projectPath)).id
        let saved = SwarmStore(root: backend.swarmsRoot), tasks = FakeSwarmBackend(log: SwarmCallLog())
        saved.save([SwarmRecord(id: UUID(), project: backend.projectPath, cap: 2, poolCaps: [:], filter: .allReady, state: .running,
                                agents: [SwarmAgentRecord(session: tab, agentName: "BlueLake", block: SwarmFixtures.block(), lease: nil,
                                                          task: "fx-b", state: .working, stateSince: Date())], createdAt: Date())])
        tasks.statuses["fx-b"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        let swarm = SwarmService(store: saved, backend: tasks, launcher: FakeSwarmAgentLauncher(log: SwarmCallLog()), spawner: nil,
                                 host: store, registry: store.routingCapabilities, clock: nil)
        store.useSwarmService(swarm)
        store.restoreSwarmsIfPresent()
        await swarm.settle()
        await store.lockService.settle()
        store.swarmDependencies = backend.dependencies()
        await swarm.settle()

        // The lock is the plain tab's.
        let plain = try XCTUnwrap(SessionFixture(root: root).persistence().load()?.sessions.first)
        let locks = await store.lockService.handle(WireLockRequest(op: WireLockRequest.Op.list, all: true), caller: .human).locks
        XCTAssertEqual(locks.map(\.path), ["Sources/Foo.swift"])
        XCTAssertEqual(locks.map(\.session), [plain.id])
        XCTAssertEqual(locks.map(\.agent), [plain.title])

        func prompt() async throws -> String {
            try await output(of: root.appendingPathComponent("shell").path, [], in: project, agent: "BlueLake",
                             stdin: "claude --session-id \(tab.uuidString.lowercased())\nYour task is fx-b: Edit Sources/Foo.swift.\n")
        }
        let refused = try await prompt()
        XCTAssertTrue(refused.contains("edit refused: Flight Deck: Sources/Foo.swift is being edited by \(plain.title),"), refused)
        XCTAssertFalse(refused.contains("closed fx-b"), refused)
        let contest = swarm.contest(for: tab)
        XCTAssertEqual(contest?.file, "Sources/Foo.swift")
        XCTAssertEqual(contest?.holder, plain.title)

        // With the lock gone, the same agent gets the file and closes its task.
        store.lockService.releaseAll(session: plain.id, reason: "test")
        XCTAssertNil(swarm.contest(for: tab))
        let allowed = try await prompt()
        XCTAssertTrue(allowed.contains("closed fx-b"), allowed)
        XCTAssertEqual(store.lockService.paths(heldBy: tab), ["Sources/Foo.swift"])
        await store.lockService.settle()
    }

    /// What a program prints, with nothing of this run's environment but the path to its tools.
    private func output(of program: String, _ arguments: [String], in folder: URL? = nil, agent: String? = nil, stdin: String = "") async throws -> String {
        let process = Process(), out = Pipe(), input = Pipe()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.environment?["AGENT_NAME"] = agent
        process.standardInput = input
        process.standardOutput = out
        process.standardError = out
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: Data(stdin.utf8))
        try input.fileHandleForWriting.close()
        let text = await Task.detached { String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) }.value
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, text)
        return text
    }

    func testOnlyTheLaunchArgumentTurnsItOn() {
        let defaults = UserDefaults(suiteName: "fcfb-\(UUID().uuidString)")!
        XCTAssertNil(FlightControlFixtureBackend.fromDefaults(defaults))
        defaults.set("/tmp/x", forKey: "FlightControlFixtureBackend")
        XCTAssertEqual(FlightControlFixtureBackend.fromDefaults(defaults)?.root.path, "/tmp/x")
    }
}
